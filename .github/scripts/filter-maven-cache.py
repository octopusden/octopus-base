"""Stage remote Maven downloads without modifying the runner's local repository."""
import shutil
import sys
from pathlib import Path

repo, target = map(Path, sys.argv[1:])
target.mkdir(parents=True, exist_ok=False)
for marker in repo.rglob("_remote.repositories"):
    if marker.is_symlink() or marker.parent.name.endswith("-SNAPSHOT"):
        continue
    remote, local = set(), set()
    for line in marker.read_text(encoding="latin1").splitlines():
        if line.startswith(("#", "!")) or ">" not in line:
            continue
        name, origin = line.split(">", 1)
        if origin == "=":
            local.add(name)
        elif origin.endswith("="):
            remote.add(name)
    # A local install may overwrite an earlier download of the same coordinate.
    for source in marker.parent.iterdir():
        if source.name not in remote - local or source.is_symlink() or not source.is_file():
            continue
        folder = target / marker.parent.relative_to(repo)
        if not folder.exists():
            folder.mkdir(parents=True)
            shutil.copy2(marker, folder)
        shutil.copy2(source, folder)
