"""Exercise release identity checks without contacting a repository."""
import importlib.util
from pathlib import Path
from subprocess import CompletedProcess
from tempfile import TemporaryDirectory
from unittest.mock import patch

scripts = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("verify", scripts / "verify-release-commit.py")
verify = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify)
sha = "a" * 40


def pom(commit):
    return CompletedProcess([], 0, f'<project xmlns="http://maven.apache.org/POM/4.0.0"><scm><tag>{commit}</tag></scm></project>'.encode())


with TemporaryDirectory() as tmp:
    coords = Path(tmp) / "coords"
    coords.write_text("org.sample:one\norg.sample:two\n")
    for result, error in [(pom(sha), None), (pom("b"*40), "b"*40),
                          (pom(""), "recover-release.sh"), (CompletedProcess([], 22), "Retry later")]:
        with patch.object(verify.subprocess, "run", side_effect=[pom(sha), result]) as call:
            try:
                verify.central(coords, "1.0", sha)
                assert not error
            except ValueError as exc:
                assert error and error in str(exc)
            assert call.call_count == 2

workflow = (scripts.parent / "workflows/common-java-gradle-release.yml").read_text()
assert workflow.count("scripts/release-commit.init.gradle") == 2
assert workflow.index("Verify the original commit") < workflow.index("- name: Push to docker registry")
assert workflow.index("- name: Publish deployment") < workflow.index("Record the published commit") < workflow.index("- name: Publish to GitHub Packages")
for step in ("Gradle build docker image", "Push to docker registry"):
    assert "inputs.resume-deployment-id == ''" in workflow.split("- name: " + step + "\n")[1].splitlines()[0]
print("PASS Central commit checks and publication order")

portal = workflow.split("- name: Publish deployment via Central Portal", 1)[1].split("      - name:", 1)[0]
assert "REPO1_VERIFY_SHA: ${{ steps.built-commit.outputs.sha }}" in portal
assert "inputs.resume-deployment-id" not in portal.split("if:", 1)[1].splitlines()[0]
for target in ("sonatype", "GitHubPackages"):
    assert f"OCTOPUS_UPLOAD_TARGET={target} ./gradlew --no-configuration-cache" in workflow
