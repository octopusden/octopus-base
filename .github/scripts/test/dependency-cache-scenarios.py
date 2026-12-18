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

# Keep Resolver 2 origin keys intact. Mixed and local origins must still disqualify a file.
with TemporaryDirectory() as tmp:
    root = Path(tmp)
    repo = root / "repo"
    repo.mkdir()
    qualified = "central-8fac3ebd6edbaca3c794783fa38088af0aa128e7="
    alternate = "central-8acfd72d699ec69e88df063ce2e6ca19133ffba2="
    cases = {
        "legacy.jar": ["central="],
        "parent.pom": [qualified],
        "both.jar": ["central=", alternate],
        "mixed.jar": [qualified, "private="],
        "installed.jar": [qualified, "="],
        "ambiguous.jar": [qualified, alternate],
        "short.jar": ["central-deadbeef="],
        "invalid.jar": ["central-" + "z" * 40 + "="],
        "other.jar": ["other-" + "a" * 40 + "="],
    }
    for name in cases:
        (repo / name).touch()
    (repo / "_remote.repositories").write_text("".join(
        f"{name}>{key}\n" for name, keys in cases.items() for key in keys))
    staged = root / "staged"
    subprocess.run([sys.executable, scripts / "filter-maven-cache.py", repo, staged, "--central-only"], check=True)
    kept = {"legacy.jar", "parent.pom", "both.jar"}
    assert {p.name for p in staged.iterdir()} == kept | {"_remote.repositories"}
    assert set((staged / "_remote.repositories").read_text().splitlines()) == {
        f"{name}>{key}" for name in kept for key in cases[name]
    }

# Read filtered downloads before versions:set without adding a release writer.
build = (workflows / "common-java-maven-build.yml").read_text()
release = (workflows / "common-java-maven-release.yml").read_text()
for step in release.split("\n      - name: ")[1:]:
    if "actions/cache/save@" in step:
        assert step.startswith("Save verified Maven distribution\n") and "maven-build-downloads" not in step
assert "actions/cache@" not in release
assert "inputs.dry-run || (inputs.trust-build-cache && steps.built-commit.outputs.sha == github.sha && github.ref == format('refs/heads/{0}', github.event.repository.default_branch)" in release
assert "default: false" in release.split("trust-build-cache:", 1)[1].split("flow-type:", 1)[0]
assert "cache-hit == 'true' || (inputs.dry-run && steps.maven.outputs.cache-matched-key != '')" in release
assert release.index("Seed Maven from filtered") < release.index("mvn --batch-mode")
assert build.index("mvn --batch-mode") < build.index("filter-maven-cache.py") < build.index("- name: Save maven")
assert "steps.stage-downloads.outcome == 'success' && steps.stage-downloads.outputs.populated == 'true'" in build
assert "gpg-private-key: ${{ !inputs.dry-run && secrets.GPG_PRIVATE_KEY || '' }}" in release
assert "job.workflow_sha" in build and "persist-credentials: false" in build
for workflow in (build, release):
    restore = workflow.split("id: maven\n", 1)[1].split("\n\n", 1)[0]
    assert "actions/cache/restore@v4" in restore and "runner.environment == 'github-hosted'" in restore
    assert "path: ${{ runner.temp }}/maven-build-downloads" in restore
    assert "maven-build-v2-" in restore
    assert "cache-matched-key != ''" in workflow
def dependency_source(workflow):
    return workflow.split("id: maven\n", 1)[1].split("actions/cache/restore@v4", 1)[1].split("restore-keys:", 1)[0]
assert dependency_source(build) == dependency_source(release)
assert build.split("Seed Maven from filtered", 1)[1].split("run: |", 1)[1].split("\n\n", 1)[0] == release.split("Seed Maven from filtered", 1)[1].split("run: |", 1)[1].split("\n\n", 1)[0]

with TemporaryDirectory() as tmp:
    root = Path(tmp)
    (root / ".octopus-base-maven-cache").symlink_to(scripts.parents[1])
    producer = root / "producer"
    repo = producer / ".m2/repository"
    parent = repo / "org/example/parent/2.3.2"
    parent.mkdir(parents=True)
    (parent / "_remote.repositories").write_text(
        "parent-2.3.2.pom>central=\nlocal.jar>central=\nlocal.jar>=\nx.lastUpdated>central=\nprivate.jar>internal=\nprivate.jar>central=\nlink.jar>central=\n")
    (parent / "parent-2.3.2.pom").write_text(
        "<project><modelVersion>4.0.0</modelVersion><groupId>org.example</groupId>"
        "<artifactId>parent</artifactId><version>2.3.2</version><packaging>pom</packaging></project>")
    for name in ("local.jar", "private.jar", "x.lastUpdated"):
        (parent / name).touch()
    (parent / "link.jar").symlink_to(parent / "private.jar")
    snap = parent.parent / "3-SNAPSHOT"
    snap.mkdir()
    (snap / "_remote.repositories").write_text("snap.jar>central=\n")
    (snap / "snap.jar").touch()
    stage = dedent(build.split("id: stage-downloads", 1)[1].split("run: |\n", 1)[1].split("\n\n", 1)[0])
    env = {**os.environ, "HOME": str(producer), "RUNNER_TEMP": tmp}
    env["GITHUB_OUTPUT"] = str(root / "output")
    subprocess.run(["bash", "-ec", stage], cwd=tmp, env=env, check=True)
    assert (root / "output").read_text().strip() == "populated=true"
    (root / "empty").mkdir()
    (root / "output").write_text("")
    other = root / "mirror/.m2/repository/org/example/lib/1"
    other.mkdir(parents=True)
    (other / "_remote.repositories").write_text("lib-1.jar>other=\n")
    (other / "lib-1.jar").touch()
    subprocess.run(["bash", "-ec", stage], cwd=tmp, env={**env, "RUNNER_TEMP": str(root / "empty"),
                    "HOME": str(root / "mirror")}, check=True)
    assert not (root / "output").read_text()
    cache = root / "maven-build-downloads"
    assert sorted(x.name for x in cache.rglob("*") if x.is_file()) == ["_remote.repositories", "parent-2.3.2.pom"]
    assert (cache / parent.relative_to(repo) / "_remote.repositories").read_text() == "parent-2.3.2.pom>central=\n"
    seed = dedent(release.split("Seed Maven from filtered", 1)[1].split("run: |\n", 1)[1].split("\n\n", 1)[0])
    subprocess.run(["bash", "-ec", seed], cwd=tmp, env=env, check=True)
    assert cache.exists() and (parent / "local.jar").exists()
    env["HOME"] = str(root / "consumer")
    (root / "consumer/.m2/repository").mkdir(parents=True)
    subprocess.run(["bash", "-ec", seed], cwd=tmp, env=env, check=True)
    restored = root / "consumer/.m2/repository"
    assert (restored / parent.relative_to(repo) / "parent-2.3.2.pom").is_file()
    # An unavailable cache directory leaves a new Maven home untouched.
    subprocess.run(["bash", "-ec", seed], cwd=tmp, env={**env, "HOME": str(root / "cold")}, check=True)
    assert not (root / "cold/.m2/repository").exists()
    if os.environ.get("CHECK_OFFLINE_MAVEN") == "1":
        (root / "pom.xml").write_text(
            "<project><modelVersion>4.0.0</modelVersion><parent><groupId>org.example</groupId>"
            "<artifactId>parent</artifactId><version>2.3.2</version><relativePath/></parent>"
            "<artifactId>child</artifactId><packaging>pom</packaging>"
            f"<repositories><repository><id>central</id><url>{restored.as_uri()}</url>"
            "</repository></repositories></project>")
        (root / "empty.xml").write_text("<settings/>")
        # Let the installed Maven write its real tracking keys from a file-only repository.
        fresh = root / "fresh"
        filtered = root / "filtered"
        mvn = ["mvn", "-B", "-gs", "empty.xml", "-s", "empty.xml"]
        subprocess.run([*mvn, f"-Dmaven.repo.local={fresh}", "validate"], cwd=tmp, env=env, check=True)
        subprocess.run([sys.executable, scripts / "filter-maven-cache.py", fresh, filtered, "--central-only"],
                       check=True)
        marker = parent.relative_to(repo) / "_remote.repositories"
        keys = {line for line in (fresh / marker).read_text().splitlines()
                if line.startswith("parent-2.3.2.pom>")}
        assert keys and set((filtered / marker).read_text().splitlines()) == keys
        (restored / parent.relative_to(repo) / "parent-2.3.2.pom").unlink()
        subprocess.run([*mvn, "-o", f"-Dmaven.repo.local={filtered}", "validate"], cwd=tmp, env=env, check=True)
print("PASS filtered Maven build cache and read-only release restore")
