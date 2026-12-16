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
        autobuild = codeql.split("uses: github/codeql-action/autobuild", 1)[1].split("\n      - ", 1)[0]
        assert "GRADLE_OPTS: ${{ env.GRADLE_OPTS }} -Dorg.gradle.caching=false" in autobuild
        assert codeql.count("org.gradle.caching=false") == 1 and "gradle.properties" not in codeql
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
    # A partial restore must never put a remote marker next to the runner's
    # untracked local JAR. Both Maven processes and staging use the isolated tree.
    assert sonar.count('mvn --batch-mode -Dmaven.repo.local="$RUNNER_TEMP/sonar-maven-repository"') == 2
    assert 'filter-maven-cache.py "$RUNNER_TEMP/sonar-maven-repository" "$RUNNER_TEMP/maven-downloads"' in sonar
    seed = sonar.split("      - name: Seed the Maven repository", 1)[1]
    command = dedent(seed.split("run: |\n", 1)[1].split("\n\n", 1)[0])
    home = Path(tmp) / "reused"
    local = home / ".m2/repository/org/example/1"
    local.mkdir(parents=True)
    (local / "dep.jar").write_text("local")
    cached = home / "maven-downloads/org/example/1"
    cached.mkdir(parents=True)
    (cached / "dep.jar").write_text("remote")
    (cached / "_remote.repositories").write_text("dep.jar>central=\n")
    subprocess.run(["bash", "-e", "-c", command], check=True,
                   env={**os.environ, "HOME": str(home), "RUNNER_TEMP": str(home)})
    assert (local / "dep.jar").read_text() == "local"
    assert not (local / "_remote.repositories").exists()
    subprocess.run([sys.executable, scripts / "filter-maven-cache.py",
                    home / "sonar-maven-repository", home / "maven-downloads"], check=True)
    assert (cached / "dep.jar").read_text() == "remote"
    assert (cached / "_remote.repositories").read_text() == "dep.jar>central=\n"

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
        assert not restored.exists()
        restored = home / "sonar-maven-repository"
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
