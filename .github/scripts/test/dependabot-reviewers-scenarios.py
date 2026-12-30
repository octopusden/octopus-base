"""Exercise the CLI with a fake gh command. No network or token required."""
from contextlib import redirect_stderr, redirect_stdout
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch

script = Path(__file__).resolve().parents[1] / "dependabot-reviewers.py"
spec = importlib.util.spec_from_file_location("reviewers", script)
app = importlib.util.module_from_spec(spec)
spec.loader.exec_module(app)


def pull(number, author="dependabot[bot]", draft=False):
    return {"number": number, "user": {"login": author}, "draft": draft,
            "requested_reviewers": [], "html_url": f"https://example.org/{number}"}


def user(login, push=True, kind="User"):
    return {"login": login, "permissions": {"push": push}, "type": kind}


class ReviewerScenarios(unittest.TestCase):
    def setUp(self):
        self.pulls = [pull(1)]
        self.users = [user("alice")]
        self.reviews = []
        self.posts = []
        self.failed_path = None

    def gh(self, args, **kwargs):
        self.assertEqual(args[:2], ["gh", "api"])
        if "POST" in args:
            path = args[args.index("--input") - 1]
            self.posts.append((path, json.loads(kwargs["input"])))
            data = []
        else:
            path = args[-1].split("?")[0]
            data = {"pulls": self.pulls, "collaborators": self.users,
                    "reviews": self.reviews}[path.split("/")[-1]]
        if path == self.failed_path:
            raise subprocess.CalledProcessError(1, args)
        return subprocess.CompletedProcess(args, 0, stdout=json.dumps([data]).encode())

    def invoke(self, *args):
        output = io.StringIO()
        with patch.object(app, "REPOS") as repos, patch.object(app.subprocess, "run", self.gh), \
                patch("sys.argv", [str(script), *args]), patch.dict(app.os.environ, clear=True), \
                redirect_stdout(output), redirect_stderr(io.StringIO()):
            repos.read_text.return_value = "demo\n"
            status = app.main()
        return status, output.getvalue()

    def test_default_preview_skips_drafts_and_human_prs(self):
        self.pulls.extend([pull(2, draft=True), pull(3, author="bob")])
        status, summary = self.invoke()
        self.assertEqual(status, 0)
        self.assertEqual(self.posts, [])
        self.assertIn("alice", summary)
        self.assertNotIn("demo#2", summary)
        self.assertNotIn("demo#3", summary)

    def test_apply_only_requests_missing_eligible_users(self):
        self.users.extend([user("reader", False), user("bot", kind="Bot"),
                           user("octopusden"), user("gh-octopusden"),
                           user("bob"), user("carol"), user("dependabot[bot]")])
        self.pulls[0]["requested_reviewers"] = [user("Bob")]
        self.reviews = [{"user": user("Carol")}, {"user": None}]
        self.assertEqual(self.invoke("--apply")[0], 0)
        self.assertEqual(self.posts, [("repos/octopusden/demo/pulls/1/requested_reviewers",
                                      {"reviewers": ["alice"]})])
        self.pulls[0]["requested_reviewers"].append(user("alice"))
        self.posts.clear()
        self.assertEqual(self.invoke("--apply")[0], 0)
        self.assertEqual(self.posts, [])

    def test_failed_pr_does_not_skip_next_pr(self):
        self.pulls = [pull(n) for n in (1, 2, 3)]
        for endpoint in ("requested_reviewers", "reviews"):
            with self.subTest(endpoint=endpoint):
                self.posts.clear()
                self.failed_path = f"repos/octopusden/demo/pulls/2/{endpoint}"
                status, summary = self.invoke("--apply")
                self.assertEqual(status, 1)
                self.assertIn("demo#2", summary)
                self.assertIn("demo#3", summary)
                self.assertEqual(self.posts[-1][0], "repos/octopusden/demo/pulls/3/requested_reviewers")


if __name__ == "__main__":
    unittest.main()
