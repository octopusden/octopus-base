#!/usr/bin/env bash
#
# Makes Maven resolve from Google's mirror of Maven Central before Central itself
# (resolve-from-central-mirror), for dependencies and plugins alike.
#
# The mirror is an ADDITIONAL repository and pluginRepository, in a profile the settings activate,
# not a <mirror>: a <mirror> of central would replace Central, so a file missing from the mirror
# would fail the build, where this way Maven goes on to Central. Repositories from settings
# profiles come before those of the POM, and Central (from the super POM) comes last.
#
# Written into the GLOBAL settings of the Maven on PATH - the one the Install Maven step put under
# RUNNER_TEMP - not into ~/.m2/settings.xml: setup-java owns that file (its <server> entries,
# rewritten on every setup-java), and Maven merges the two. The repository's id matches no
# <server>, so no credential is sent to the mirror. Releases only: the mirror has no snapshots.
#
# Usage: bash central-mirror-maven.sh [settings.xml]   (default: <maven home>/conf/settings.xml)

set -euo pipefail

if [ "$#" -ge 1 ]; then
  settings="$1"
else
  mvn_bin="$(command -v mvn)" || { echo "::error title=No Maven on PATH::central-mirror-maven.sh runs after Install Maven." >&2; exit 1; }
  settings="$(cd "$(dirname "$(readlink -f "$mvn_bin")")/.." && pwd)/conf/settings.xml"
fi

python3 - "$settings" <<'PY'
import os, sys, tempfile
import xml.etree.ElementTree as ET

path = sys.argv[1]
ID = "octopus-central-mirror"
URL = "https://maven-central.storage-download.googleapis.com/maven2/"
DEFAULT_NS = "http://maven.apache.org/SETTINGS/1.2.0"

if os.path.exists(path) and os.path.getsize(path) > 0:
    tree = ET.parse(path, parser=ET.XMLParser(target=ET.TreeBuilder(insert_comments=True)))
    root = tree.getroot()
else:
    root = ET.Element("{%s}settings" % DEFAULT_NS)
    tree = ET.ElementTree(root)

ns = root.tag[1:].split("}")[0] if root.tag.startswith("{") else ""
ET.register_namespace("", ns)
q = lambda name: "{%s}%s" % (ns, name) if ns else name

def child(parent, name):
    found = parent.find(q(name))
    if found is None:
        found = ET.SubElement(parent, q(name))
    return found

def text(parent, name, value):
    ET.SubElement(parent, q(name)).text = value

profiles = child(root, "profiles")
existing = [p for p in profiles.findall(q("profile")) if p.findtext(q("id")) == ID]
# Keep the original file private and intact across repeated setup steps.
if not existing and os.environ.get("GITHUB_ENV"):
    with tempfile.NamedTemporaryFile(dir=os.getenv("RUNNER_TEMP"), delete=False) as backup:
        if os.path.isfile(path) and os.path.getsize(path):
            with open(path, "rb") as source:
                backup.write(source.read())
        else:
            backup.write(b"<settings/>")
    with open(os.environ["GITHUB_ENV"], "a") as env:
        print("OCTOPUS_ORIGINAL_MAVEN_SETTINGS=" + backup.name, file=env)
for old in existing:
    profiles.remove(old)
profile = ET.SubElement(profiles, q("profile"))
text(profile, "id", ID)
for group, kind in (("repositories", "repository"), ("pluginRepositories", "pluginRepository")):
    repo = ET.SubElement(ET.SubElement(profile, q(group)), q(kind))
    text(repo, "id", ID)
    text(repo, "name", "Google's mirror of Maven Central")
    text(repo, "url", URL)
    text(ET.SubElement(repo, q("releases")), "enabled", "true")
    text(ET.SubElement(repo, q("snapshots")), "enabled", "false")

active = child(root, "activeProfiles")
if not any(a.text == ID for a in active.findall(q("activeProfile"))):
    text(active, "activeProfile", ID)

tree.write(path, encoding="UTF-8", xml_declaration=True)
PY
echo "Central mirror: Maven settings $settings resolve from the mirror before Maven Central."
