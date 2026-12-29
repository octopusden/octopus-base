"""Plan review requests across the rollout repositories. Writes require --apply."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

REPOS = Path(__file__).resolve().parents[1] / "dependabot-reviewers.txt"
SERVICE_USERS = {"octopusden", "gh-octopusden"}


def pages(path):
    result = subprocess.run(
        ["gh", "api", "--paginate", "--slurp", path + "?per_page=100"],
        check=True, stdout=subprocess.PIPE,
    )
    return [item for page in json.loads(result.stdout) for item in page]


def candidates(users, pr, reviews):
    skip = SERVICE_USERS | {pr["user"]["login"].lower()}
    skip.update(u["login"].lower() for u in pr["requested_reviewers"])
    skip.update(r["user"]["login"].lower() for r in reviews if r["user"])
    return sorted({
        u["login"] for u in users
        if u["type"] == "User" and u["permissions"]["push"]
        and u["login"].lower() not in skip
    }, key=str.lower)


def process(repo, apply):
    base = f"repos/octopusden/{repo}"
    users = None
    for pr in pages(f"{base}/pulls"):
        if pr["user"]["login"] != "dependabot[bot]" or pr["draft"]:
            continue
        if users is None:
            users = pages(f"{base}/collaborators")
        path = f"{base}/pulls/{pr['number']}"
        label = f"{repo}#{pr['number']}"
        link = f"- [{label}]({pr['html_url']})"
        try:
            names = candidates(users, pr, pages(f"{path}/reviews"))
            if apply and names:
                subprocess.run(
                    ["gh", "api", "--method", "POST", "--silent",
                     f"{path}/requested_reviewers", "--input", "-"],
                    input=json.dumps({"reviewers": names}).encode(), check=True,
                )
        except (subprocess.CalledProcessError, KeyError, ValueError) as error:
            print(f"{label}: {error}", file=sys.stderr)
            yield f"{link} — failed", label
            continue
        yield f"{link} — {', '.join(names) or 'no new reviewers'}", None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    repos = REPOS.read_text().splitlines()
    report = []
    failed = []
    for repo in repos:
        try:
            for line, failure in process(repo, args.apply):
                report.append(line)
                if failure:
                    failed.append(failure)
        except (subprocess.CalledProcessError, KeyError, ValueError) as error:
            print(f"{repo}: {error}", file=sys.stderr)
            failed.append(repo)
    mode = "Requested" if args.apply else "Dry run"
    lines = [f"### {mode} — {len(repos)} repositories, {len(report)} Dependabot PRs", *report]
    if failed:
        lines.append("Failed: " + ", ".join(failed))
    summary = "\n".join(lines)
    print(summary)
    if os.getenv("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as out:
            print(summary, file=out)
    return int(bool(failed))


if __name__ == "__main__":
    sys.exit(main())
