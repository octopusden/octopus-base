"""Exercise the actual poller with a loopback GitHub stub and no real credentials."""
import base64
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread

sha = "a" * 40
repo = "/repos/octopusden/example/"
release = {"body": "<!-- octopus-release-run: 42/1 -->", "tag_name": "v1.2.3", "draft": False, "target_commitish": "main"}


class Stub(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, value, code=200):
        self.send_response(code)
        self.end_headers()
        if value is not None:
            self.wfile.write(json.dumps(value).encode())

    def do_POST(self):
        assert self.path == repo + "dispatches"
        server.posts += 1
        self.send(None, 204)

    def do_GET(self):
        case = server.case
        route = self.path[len(repo):]
        if self.path == "/repos/octopusden/octopus-release-log/contents/example.txt":
            server.reads += 1
            if case == "unreadable":
                return self.send({}, 403)
            text = "1.2.30\n"
            if case not in ("missing", "never", "disabled", "unrelated") and (case != "late" or server.reads >= 3):
                text += "1.2.3\n"
            return self.send({"encoding": "base64", "content": base64.b64encode(text.encode()).decode()})
        if route == "releases/tags/v1.2.3":
            if case == "outage" and not server.posts:
                return self.send({}, 503)
            if not server.posts and case not in ("matched", "wrong", "missing", "unreadable", "annotated"):
                return self.send({}, 404)
            return self.send(release)
        if route == "git/ref/tags/v1.2.3":
            if case == "annotated":
                return self.send({"object": {"type": "tag", "sha": "c" * 40}})
            return self.send({"object": {"type": "commit", "sha": "b" * 40 if case in ("wrong", "wrong-after") else sha}})
        if route == "git/tags/" + "c" * 40:
            return self.send({"object": {"type": "commit", "sha": sha}})
        if route.startswith("actions/runs?"):
            return self.send({"workflow_runs": [{"id": 7, "html_url": "https://example/run"}] if server.posts else []})
        if route == "actions/runs/7":
            failed = case in ("before", "after", "unknown", "again", "finish", "tagging", "preflight")
            return self.send({"name": "Gradle Release", "status": "completed", "run_attempt": 2 if case == "again" else 1,
                              "conclusion": "failure" if failed else "success"})
        if route == "actions/runs/7/jobs?per_page=100":
            if case == "unknown":
                return self.send({}, 503)
            jobs = [{"name": "release / prepare", "steps": [{"name": "Publish to Sonatype Nexus",
                     "status": "completed", "conclusion": "failure" if case == "after" else "skipped"}]}]
            steps = jobs[0]["steps"]
            if case in ("before", "again", "finish"):
                name = "Check Central serves every file before finishing" if case == "finish" else "Gradle build"
                steps.insert(0, {"name": name, "status": "completed", "conclusion": "failure"})
            if case == "preflight":
                steps[:0] = [
                    {"name": "Preflight — is this version already on Maven Central?",
                     "status": "completed", "conclusion": "failure"},
                    {"name": "Check Central serves every file before finishing",
                     "status": "completed", "conclusion": "skipped"},
                ]
            if case == "tagging":
                steps.append({"name": "Create release", "status": "completed", "conclusion": "failure"})
            if case not in ("legacy", "disabled", "unrelated"):
                jobs.append({"name": "release / Register release / build", "conclusion": "success", "steps": []})
            return self.send({"jobs": jobs, "total_count": len(jobs)})
        if route == "actions/workflows/check-and-register.yml":
            return self.send({"state": "disabled_manually" if case == "disabled" else "active"})
        if route == "contents/.github/workflows/check-and-register.yml":
            name = "Other" if case == "unrelated" else "Gradle Release"
            yaml = f'on:\n  workflow_run:\n    workflows: ["{name}"]\n    types: [completed]\n\n'
            yaml += "    uses: octopusden/octopus-base/.github/workflows/common-check-and-register-release.yml@v3"
            return self.send({"content": base64.b64encode(yaml.encode()).decode()})
        self.send({}, 404)


with HTTPServer(("127.0.0.1", 0), Stub) as server, TemporaryDirectory() as tmp:
    Thread(target=server.serve_forever, daemon=True).start()
    # Rewrite a private copy. Production has no endpoint or delay override.
    script = Path(tmp) / "probe.main.kts"
    source = Path("teamcity/scripts/CallGitHubRelease.main.kts").read_text()
    source = source.replace("https://api.github.com", "http://127.0.0.1:" + str(server.server_port))
    script.write_text(re.sub(r"TimeUnit\.\w+\.sleep\(\d+L\)", "Unit", source))
    for case, posts, code, message in [
        ("preflight", 1, 3, "Do not simply re-run"),
        ("matched", 0, 0, "No dispatch sent"), ("annotated", 0, 0, "No dispatch sent"),
        ("wrong", 0, 3, "b" * 40), ("missing", 0, 3, "released but not registered"),
        ("unreadable", 0, 3, "registration unknown"), ("outage", 1, 0, "is registered"),
        ("late", 1, 0, "is registered"), ("never", 1, 3, "released but not registered"),
        ("legacy", 1, 0, "still to come"), ("wrong-after", 1, 3, "b" * 40),
        ("finish", 1, 3, "Do not simply re-run"), ("tagging", 1, 3, "Do not simply re-run"),
        ("disabled", 1, 3, "released but not registered"), ("unrelated", 1, 3, "released but not registered"),
        ("before", 1, 3, "wait until the run succeeds"), ("after", 1, 3, "Do not simply re-run"),
        ("unknown", 1, 3, "Do not simply re-run"), ("again", 1, 3, "Do not simply re-run"),
    ]:
        server.case, server.posts, server.reads = case, 0, 0
        result = subprocess.run([os.environ.get("KOTLINC", str(Path.home() / "kotlinc/bin/kotlinc")),
            "-cp", os.environ.get("MAIN_KTS_JAR", str(Path.home() / "kotlinc/lib/kotlin-main-kts.jar")),
            "-script", str(script), "--", "example", "dummy", sha, "1.2.3", "3", "release"],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=120)
        assert result.returncode == code and message in result.stdout and server.posts == posts, (case, result.stdout)
        if case == "missing":
            assert "example/actions/runs/42" in result.stdout
        if case == "never":
            assert server.reads == 11
        print("PASS", case, flush=True)
    server.shutdown()
