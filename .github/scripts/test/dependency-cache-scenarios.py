"""Offline regression checks for GitHub dependency caching."""
from pathlib import Path
import os
import subprocess
from textwrap import dedent
import sys
from tempfile import TemporaryDirectory
from zipfile import ZipFile

scripts = Path(__file__).resolve().parents[1]
workflows = scripts.parent / "workflows"
for kind in ("gradle-build", "gradle-quality-gates", "gradle-security-reports",
             "gradle-sonar", "maven-build", "maven-sonar"):
    text = (workflows / f"common-java-{kind}.yml").read_text()
    assert "uses: actions/cache@" not in text and "cache: 'gradle'" not in text
    assert text.count("uses: gradle/actions/setup-gradle@") == text.count("cache-read-only:")
    restores = text.count("actions/cache/restore@")
    if kind == "maven-sonar":
        assert "runner.environment == 'github-hosted' && steps.maven.outputs.cache-matched-key == ''" in text
        assert text.index("id: legacy-maven") < text.index("filter-maven-cache.py") < text.index("mvn --batch-mode")
        assert "steps.legacy-maven.outputs.cache-hit" in text
        restores -= 1  # Read-only migration from the old Sonar key
    assert restores == text.count("actions/cache/save@")
    if kind == "gradle-security-reports":
        codeql = text.split("  codeql:", 1)[1].split("  trivy:", 1)[0]
        assert "gradle/actions/setup-gradle@" in codeql
        assert "gradle-home-cache-includes:" not in codeql
        assert codeql.index("org.gradle.caching=false") < codeql.index("codeql-action/autobuild")
        assert "check-codeql-sources.py" in codeql
    for step in text.split("\n      - ")[1:]:
        if "actions/cache/save@" in step or "gradle/actions/setup-gradle@" in step:
            assert "github.event.repository.default_branch" in step
            assert "github.event_name == 'push'" in step and "pull_request" not in step

with TemporaryDirectory() as tmp:
    repo = Path(tmp) / "repo"
    target = Path(tmp) / "cache"
    folder = repo / "org/example/1"
    folder.mkdir(parents=True)
    (folder / "_remote.repositories").write_text("dep.jar>central=\napp.jar>=\napp.jar>central=\n")
    for name in ("dep.jar", "app.jar", "app.pom", "missing.lastUpdated"):
        (folder / name).touch()
    subprocess.run([sys.executable, scripts / "filter-maven-cache.py", repo, target], check=True)
    assert sorted(p.name for p in target.rglob("*") if p.is_file()) == ["_remote.repositories", "dep.jar"]
    assert (folder / "app.jar").exists()

    sonar = (workflows / "common-java-maven-sonar.yml").read_text()
    migration = sonar.split("      - name: Keep only remote downloads", 1)[1]
    command = dedent(migration.split("run: |\n", 1)[1].split("\n      - name:", 1)[0])
    (Path(tmp) / ".octopus-base-sonar").symlink_to(scripts.parents[1], target_is_directory=True)
    for hit in ("true", "false"):
        home = Path(tmp) / hit
        restored = home / ".m2/repository"
        restored.mkdir(parents=True)
        (restored / "_remote.repositories").write_text("dep.jar>central=\napp.jar>=\napp.pom>=\n")
        for name in ("dep.jar", "app.jar", "app.pom"):
            (restored / name).touch()
        subprocess.run(["bash", "-e", "-c", command.replace("${{ steps.legacy-maven.outputs.cache-hit }}", hit)],
                       env={**os.environ, "HOME": str(home), "RUNNER_TEMP": str(home)}, cwd=tmp, check=True)
        assert (restored / "dep.jar").exists() == (hit == "true")
        assert not (restored / "app.jar").exists() and not (restored / "app.pom").exists()

    archive = Path(tmp) / "src.zip"
    for language, file, ok in [("actions", "build.yml", True), ("java-kotlin", "build.yml", False),
                               ("java,actions", "A.java", True), ("java-kotlin,actions", "B.kt", True)]:
        with ZipFile(archive, "w") as data:
            data.writestr(file, "class Example {}")
        result = subprocess.run([sys.executable, scripts / "check-codeql-sources.py", language, archive],
                                capture_output=True)
        assert (result.returncode == 0) == ok, result.stderr
print("Dependency cache scenarios passed")
