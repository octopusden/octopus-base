"""Check the direct SCM tag in each published POM before resuming a release."""
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path


def check_pom(data, gav, expected, recovery="Verify the original run and use recover-release.sh."):
    if b"<!DOCTYPE" in data:
        raise ValueError(f"{gav} contains a document type")
    root = ET.fromstring(data)
    if root.tag not in ("project", "{http://maven.apache.org/POM/4.0.0}project"):
        raise ValueError(f"{gav} is not a Maven POM")
    ns = root.tag[:-len("project")]
    tags = root.findall(f"{ns}scm/{ns}tag")
    if len(tags) != 1 or not re.fullmatch("[0-9a-fA-F]{40}", (tags[0].text or "").strip()):
        raise ValueError(f"{gav} lacks a unique SCM commit. {recovery}")
    actual = tags[0].text.strip()
    if actual.lower() != expected.lower():
        raise ValueError(f"{gav} was built from {actual}, checked out {expected}. Stop and verify the release.")


def central(coords, version, expected):
    if not re.fullmatch("[0-9a-f]{40}", expected) or not re.fullmatch("[A-Za-z0-9][A-Za-z0-9._+-]*", version):
        raise ValueError("Invalid release commit or version")
    entries = Path(coords).read_text().splitlines()
    if not entries:
        raise ValueError("No Central publications to verify")
    for ga in entries:
        if not re.fullmatch(r"[\w-]+(?:\.[\w-]+)*:[\w-][\w.-]*", ga, re.ASCII):
            raise ValueError("Invalid publication coordinate")
        group, artifact = ga.split(":")
        url = (f"https://repo1.maven.org/maven2/{group.replace('.', '/')}/{artifact}/"
               f"{version}/{artifact}-{version}.pom")
        response = subprocess.run(["curl", "-fsS", "--max-time", "25", "--connect-timeout", "10",
                                   "--max-filesize", "5242880", url], stdout=subprocess.PIPE)
        if response.returncode:
            raise ValueError(f"Cannot read {ga}:{version} from Central. Retry later with the same commit.")
        check_pom(response.stdout, f"{ga}:{version}", expected)
    print(f"Verified {len(entries)} Central POM(s) against {expected}")


if __name__ == "__main__":
    try:
        if sys.argv[1] == "--generated":
            for pom in sys.argv[3:]:
                check_pom(Path(pom).read_bytes(), pom, sys.argv[2], "Fix the generated POM before uploading.")
        elif sys.argv[1] == "--pom":
            check_pom(sys.stdin.buffer.read(), sys.argv[2], sys.argv[3], "Verify the original run before manual recovery.")
        else:
            central(*sys.argv[1:])
    except (OSError, ValueError, ET.ParseError) as error:
        sys.exit(f"Release commit verification failed. {error}")
