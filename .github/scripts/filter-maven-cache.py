"""Stage remote Maven downloads without modifying the runner's local repository."""
import shutil
import sys
from pathlib import Path

central_only = sys.argv[3:] == ["--central-only"]
repo, target = map(Path, sys.argv[1:3] if central_only else sys.argv[1:])
if central_only and (repo.is_symlink() or not repo.is_dir()):
    sys.exit("No local Maven repository to filter")
target.mkdir(parents=True, exist_ok=False)
for marker in repo.rglob("_remote.repositories"):
    if not marker.is_file() or marker.is_symlink() or marker.parent.name.endswith("-SNAPSHOT"):
        continue
    remote, local = set(), set()
    for line in marker.read_text(encoding="latin1").splitlines():
        if line.startswith(("#", "!")) or ">" not in line:
            continue
        name, origin = line.split(">", 1)
        if origin == "=" or (central_only and origin != "central="):
            local.add(name)
        elif origin.endswith("="):
            remote.add(name)
    # A local install may overwrite an earlier download of the same coordinate.
    for source in marker.parent.iterdir():
        if source.name not in remote - local or source.is_symlink() or not source.is_file():
            continue
        if central_only and (source.name == marker.name or source.name.endswith(".lastUpdated")):
            continue
        folder = target / marker.parent.relative_to(repo)
        if not folder.exists():
            folder.mkdir(parents=True)
            if not central_only:
                shutil.copy2(marker, folder)
        if central_only:
            with (folder / marker.name).open("a", encoding="latin1") as out:
                out.write(f"{source.name}>central=\n")
        shutil.copy2(source, folder)
