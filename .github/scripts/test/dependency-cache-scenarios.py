"""Offline regression checks for GitHub dependency caching."""
from pathlib import Path
import subprocess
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
    assert text.count("actions/cache/restore@") == text.count("actions/cache/save@")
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

    archive = Path(tmp) / "src.zip"
    for language, file, ok in [("actions", "build.yml", True), ("java-kotlin", "build.yml", False),
                               ("java,actions", "A.java", True), ("java-kotlin,actions", "B.kt", True)]:
        with ZipFile(archive, "w") as data:
            data.writestr(file, "class Example {}")
        result = subprocess.run([sys.executable, scripts / "check-codeql-sources.py", language, archive],
                                capture_output=True)
        assert (result.returncode == 0) == ok, result.stderr
print("Dependency cache scenarios passed")
