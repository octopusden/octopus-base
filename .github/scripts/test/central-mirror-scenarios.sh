#!/usr/bin/env bash
#
# Scenario tests for the resolve-from-central-mirror switch: the workflow wiring, the Gradle
# installer and the Maven settings it writes. What the Gradle init script does to a real build's
# repository lists is central-mirror-fixture.sh.
#
#   - exactly the workflows that resolve for a build, sonar, quality, security or the dependency
#     graph have the input, a boolean that defaults to false
#   - in them every job that runs Gradle or Maven has one mirror step, gated on the input, after
#     the job's JDK (and Maven) and before its first Gradle or Maven command; the helper it runs
#     is fetched earlier in the job; every step added for the switch is gated on it, so off means
#     no step runs
#   - no release, publish or Central check refers to the mirror: the release workflows,
#     check-and-register, portal-publish.sh, the preflight, recover-release.sh
#   - the Gradle installer puts the init script into the Gradle user home's init.d and turns it
#     on for the rest of the job only
#   - the Maven settings get the mirror as an extra repository and pluginRepository in an active
#     profile, not as a <mirror>; everything already in the file stays; no credential matches it
#
# Usage: bash .github/scripts/test/central-mirror-scenarios.sh   (from the repo root)

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
GRADLE_INSTALLER="$root/.github/scripts/central-mirror-gradle.sh"
INIT="$root/.github/scripts/central-mirror.init.gradle"
MAVEN_HELPER="$root/.github/scripts/central-mirror-maven.sh"

pass=0; fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

check() {
  local rc=$?
  if [ "$rc" = "0" ]; then echo "PASS  $1"; pass=$((pass+1)); else
    echo "FAIL  $1 ($2)"; fail=$((fail+1))
    [ -n "${3:-}" ] && [ -f "$3" ] && { echo "--- $3:"; sed 's/^/    /' "$3" | tail -n 40; }
  fi
}

echo "-- the switch, against the workflow files ----------------------------------"
python3 - "$root" > "$tmp/wiring.log" 2>&1 <<'PY'
import glob, io, os, re, subprocess, sys
root = sys.argv[1]
wf_dir = os.path.join(root, ".github/workflows")

INPUT = "resolve-from-central-mirror"
GATE = "if: ${{ inputs.%s }}" % INPUT
STEP = "- name: Resolve from the Maven Central mirror"
# The workflows that resolve for a build. Pinned, so a new one fails here until it is added on
# purpose, and a release cannot gain the input unnoticed.
EXPECTED = {
    "common-java-gradle-build.yml",
    "common-java-gradle-sonar.yml",
    "common-java-gradle-quality-gates.yml",
    "common-java-gradle-security-reports.yml",
    "common-gradle-dependency-submission.yml",
    "common-java-maven-build.yml",
    "common-java-maven-sonar.yml",
}
# What starts a Gradle or Maven resolution in a job: a command line, CodeQL's autobuild, the
# dependency-submission action, or a caller-supplied command.
RUNS = re.compile(r"(\./gradlew|gradle-with-retry\.sh|(^|[\s|;&(])mvn\s|codeql-action/autobuild@|"
                  r"gradle/actions/dependency-submission@|inputs\.dependency-check-command)")
JDK = re.compile(r"uses: actions/setup-java@")
MVN_INSTALL = "- name: Install Maven"

problems = []

def jobs_of(lines):
    start = next((i for i, l in enumerate(lines) if l.rstrip() == "jobs:"), None)
    if start is None:
        return []
    heads = [i for i in range(start + 1, len(lines)) if re.match(r"^  [A-Za-z0-9_-]+:\s*$", lines[i])]
    return [(lines[h].strip()[:-1], h, heads[k + 1] if k + 1 < len(heads) else len(lines))
            for k, h in enumerate(heads)]

def steps_of(lines, first, end):
    """(start, end) of each step of a job: lines at the job's step indent starting with '- '."""
    starts = [i for i in range(first, end) if re.match(r"^      - ", lines[i])]
    return [(s, starts[k + 1] if k + 1 < len(starts) else end) for k, s in enumerate(starts)]

def input_block(lines, name):
    at = next((i for i, l in enumerate(lines) if l.rstrip() == "      %s:" % name), None)
    if at is None:
        return None
    block = []
    for l in lines[at + 1:]:
        if l.strip() and len(l) - len(l.lstrip()) <= 6:
            break
        block.append(l.strip())
    return block

found = set()
for path in sorted(glob.glob(os.path.join(wf_dir, "*.yml"))):
    name = os.path.basename(path)
    lines = io.open(path, encoding="utf-8").read().splitlines()
    block = input_block(lines, INPUT)
    if block is None:
        continue
    found.add(name)
    if "type: boolean" not in block or "default: false" not in block:
        problems.append("%s: %s is not a boolean defaulting to false" % (name, INPUT))
    for job, first, end in jobs_of(lines):
        steps = steps_of(lines, first, end)
        def text(se):
            return "\n".join(lines[se[0]:se[1]])
        def code(se):
            return "\n".join(l for l in lines[se[0]:se[1]] if not l.lstrip().startswith("#"))
        runs = [k for k, se in enumerate(steps) if RUNS.search(code(se))]
        mirror = [k for k, se in enumerate(steps) if lines[se[0]].strip() == STEP]
        where = "%s/%s" % (name, job)
        if not runs:
            if mirror:
                problems.append("%s: a mirror step in a job that resolves nothing" % where)
            continue
        if len(mirror) != 1:
            problems.append("%s: resolves but has %d mirror steps" % (where, len(mirror)))
            continue
        m = mirror[0]
        body = text(steps[m])
        if GATE not in body:
            problems.append("%s: the mirror step is not gated on %s" % (where, INPUT))
        if m > runs[0]:
            problems.append("%s: the mirror step comes after the first resolution" % where)
        jdk = [k for k, se in enumerate(steps) if JDK.search(text(se))]
        if not jdk or jdk[-1] > m:
            problems.append("%s: the mirror step does not come after the job's last setup-java" % where)
        tool = "maven" if "central-mirror-maven.sh" in body else "gradle" if "central-mirror-gradle.sh" in body else None
        if tool is None:
            problems.append("%s: the mirror step runs neither helper" % where)
            continue
        uses_mvn = any(re.search(r"(^|[\s|;&(])mvn\s", code(steps[k])) for k in runs)
        if (tool == "maven") != uses_mvn:
            problems.append("%s: the mirror step runs the %s helper in a job that runs %s"
                            % (where, tool, "Maven" if uses_mvn else "Gradle"))
        if tool == "maven":
            inst = [k for k, se in enumerate(steps) if lines[se[0]].strip() == MVN_INSTALL]
            if not inst or inst[0] > m:
                problems.append("%s: the Maven mirror step does not come after Install Maven" % where)
        helper_dir = re.search(r"run: bash (\S+)/\.github/scripts/central-mirror-", body).group(1)
        fetch = [k for k, se in enumerate(steps[:m])
                 if "repository: octopusden/octopus-base" in text(se) and "path: %s" % helper_dir in text(se)]
        if not fetch:
            problems.append("%s: %s is not fetched before the mirror step" % (where, helper_dir))
    # Every step the switch added is gated on it: compare with the workflow before this change,
    # when git can tell. A step gated on the input is either new or was already conditional.
    for job, first, end in jobs_of(lines):
        for s, e in steps_of(lines, first, end):
            if any(INPUT in l and "if:" in l for l in lines[s:e]):
                if not any(l.strip() == GATE for l in lines[s:e]):
                    problems.append("%s/%s: a step mentions %s in a condition other than the plain gate"
                                    % (name, job, INPUT))

if found != EXPECTED:
    problems.append("workflows with %s changed: missing %s, unexpected %s"
                    % (INPUT, sorted(EXPECTED - found) or "none", sorted(found - EXPECTED) or "none"))

# Where the mirror may appear at all. Everything that releases, publishes, or checks what is on
# Central must answer from Central: a mirror that lags would give it wrong answers.
ALLOWED = {".github/scripts/gradle-with-retry.sh", ".github/scripts/central-mirror.init.gradle", ".github/scripts/central-mirror-gradle.sh",
           ".github/scripts/central-mirror-maven.sh", ".github/scripts/test/central-mirror-scenarios.sh",
           ".github/scripts/test/central-mirror-fixture.sh",
           ".github/workflows/check-octopus-test-consumer.yml"} \
          | {".github/workflows/" + n for n in EXPECTED}
hits = subprocess.run(["grep", "-rlE", r"central-mirror(-gradle\.sh|-maven\.sh|\.init\.gradle|-scenarios|-fixture)|resolve-from-central-mirror|storage-download\.googleapis|OCTOPUS_CENTRAL_MIRROR",
                       ".github", "teamcity"], cwd=root, capture_output=True, text=True).stdout.split()
for hit in sorted(set(hits) - ALLOWED):
    problems.append("%s refers to the mirror; only the build-side workflows and their helpers may" % hit)
for must_not in (".github/workflows/common-java-gradle-release.yml", ".github/workflows/common-java-maven-release.yml",
                 ".github/workflows/common-check-and-register-release.yml", ".github/workflows/common-register-release.yml",
                 ".github/scripts/portal-publish.sh", ".github/scripts/central-preflight.sh",
                 ".github/scripts/central-preflight-step.sh", ".github/scripts/recover-release.sh"):
    if not os.path.exists(os.path.join(root, must_not)):
        problems.append("%s no longer exists; update this list" % must_not)

for p in problems:
    print("PROBLEM " + p)
sys.exit(1 if problems else 0)
PY
check "exactly the build-side workflows have the switch, wired and gated in every resolving job" \
  "see the problems" "$tmp/wiring.log"

echo "-- the Gradle init script and its installer ---------------------------------"
! grep -nE 'http://|allowInsecureProtocol|credentials|password' "$INIT" | grep -v '^\s*[0-9]*:\s*//' | grep -q .; check \
  "the init script uses HTTPS only and configures no credential" "found an insecure URL or a credential"
grep -qF "System.getenv('OCTOPUS_CENTRAL_MIRROR') != 'true'" "$INIT"; check \
  "the init script does nothing unless the job turned it on" "the OCTOPUS_CENTRAL_MIRROR guard is missing"

guh="$tmp/gradle-home"
: > "$tmp/github_env"
GRADLE_USER_HOME="$guh" GITHUB_ENV="$tmp/github_env" bash "$GRADLE_INSTALLER" > "$tmp/install.log" 2>&1
cmp -s "$INIT" "$guh/init.d/octopus-central-mirror.init.gradle"; check \
  "the installer copies the init script into the Gradle user home's init.d" "file missing or different" "$tmp/install.log"
[ "$(cat "$tmp/github_env")" = "OCTOPUS_CENTRAL_MIRROR=true" ]; check \
  "and turns it on for the rest of the job through GITHUB_ENV" "unexpected GITHUB_ENV content" "$tmp/github_env"
HOME="$tmp/home" GITHUB_ENV="$tmp/github_env2" bash "$GRADLE_INSTALLER" > /dev/null 2>&1 \
  && [ -f "$tmp/home/.gradle/init.d/octopus-central-mirror.init.gradle" ]; check \
  "without GRADLE_USER_HOME it uses ~/.gradle, as Gradle and CodeQL's autobuild do" "wrong default"
! ( unset GITHUB_ENV; GRADLE_USER_HOME="$tmp/gh3" bash "$GRADLE_INSTALLER" ) > /dev/null 2>&1 \
  && [ ! -e "$tmp/gh3" ]; check "outside a workflow step (no GITHUB_ENV) it fails rather than half-installs" "it succeeded"

echo "-- the Maven settings ---------------------------------------------------------"
# A stub Maven home like the one Install Maven leaves under RUNNER_TEMP, whose conf/settings.xml
# is the distribution's: comments, and the http-blocking <mirror> Maven 3.8.1+ ships.
mh="$tmp/maven"
mkdir -p "$mh/bin" "$mh/conf" "$tmp/mvn-home"
printf '#!/bin/sh\nexit 0\n' > "$mh/bin/mvn"; chmod +x "$mh/bin/mvn"
cat > "$mh/conf/settings.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<!-- licence header -->
<settings xmlns="http://maven.apache.org/SETTINGS/1.2.0"
          xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
          xsi:schemaLocation="http://maven.apache.org/SETTINGS/1.2.0 https://maven.apache.org/xsd/settings-1.2.0.xsd">
  <!-- localRepository
  <localRepository>/path/to/local/repo</localRepository>
  -->
  <servers>
    <server><id>ossrh</id><username>${env.MAVEN_USERNAME}</username><password>${env.MAVEN_PASSWORD}</password></server>
  </servers>
  <mirrors>
    <mirror>
      <id>maven-default-http-blocker</id>
      <mirrorOf>external:http:*</mirrorOf>
      <url>http://0.0.0.0/</url>
      <blocked>true</blocked>
    </mirror>
  </mirrors>
  <profiles>
    <profile><id>existing</id></profile>
  </profiles>
</settings>
XML
export GITHUB_ENV="$tmp/maven-env" RUNNER_TEMP="$tmp"
cp "$mh/conf/settings.xml" "$tmp/settings.orig.xml"
PATH="$mh/bin:$PATH" HOME="$tmp/mvn-home" bash "$MAVEN_HELPER" > "$tmp/maven.log" 2>&1; check \
  "the helper runs against the Maven on PATH" "it failed" "$tmp/maven.log"
PATH="$mh/bin:$PATH" HOME="$tmp/mvn-home" bash "$MAVEN_HELPER" >> "$tmp/maven.log" 2>&1; check \
  "and runs again without error" "the second run failed" "$tmp/maven.log"
backup="$(sed -n 's/^OCTOPUS_ORIGINAL_MAVEN_SETTINGS=//p' "$GITHUB_ENV")"
cmp -s "$backup" "$tmp/settings.orig.xml"; check "saved original global settings once" "invalid backup"
unset GITHUB_ENV
[ -z "$(ls -A "$tmp/mvn-home")" ]; check \
  "it leaves ~/.m2/settings.xml, which setup-java writes, alone" "it wrote under HOME"

# verify <settings.xml> — the mirror as an extra repository and pluginRepository, in an active
# profile, once; prints problems.
verify() {
  python3 - "$1" "${2:-}" <<'PY'
import sys
import xml.etree.ElementTree as ET
path, orig = sys.argv[1], sys.argv[2]
ID, URL = "octopus-central-mirror", "https://maven-central.storage-download.googleapis.com/maven2/"
root = ET.parse(path).getroot()
ns = root.tag[1:].split("}")[0] if root.tag.startswith("{") else ""
q = lambda p: "/".join(("{%s}%s" % (ns, x) if ns else x) for x in p.split("/"))
bad = []
profiles = [p for p in root.findall(q("profiles/profile")) if p.findtext(q("id")) == ID]
if len(profiles) != 1:
    bad.append("%d mirror profiles" % len(profiles))
else:
    p = profiles[0]
    for kind in ("repositories/repository", "pluginRepositories/pluginRepository"):
        repos = p.findall(q(kind))
        if len(repos) != 1:
            bad.append("%s: %d entries" % (kind, len(repos)))
            continue
        r = repos[0]
        if r.findtext(q("id")) != ID or r.findtext(q("url")) != URL:
            bad.append("%s: id/url %s %s" % (kind, r.findtext(q("id")), r.findtext(q("url"))))
        if r.findtext(q("releases/enabled")) != "true" or r.findtext(q("snapshots/enabled")) != "false":
            bad.append("%s: not releases-only" % kind)
    if p.find(q("activation")) is not None:
        bad.append("activated by <activation>, which a POM profile can switch off")
active = [a.text for a in root.findall(q("activeProfiles/activeProfile"))]
if active.count(ID) != 1:
    bad.append("activeProfiles lists the mirror profile %d times" % active.count(ID))
for m in root.findall(q("mirrors/mirror")):
    if URL.rstrip("/") in (m.findtext(q("url")) or "") or m.findtext(q("id")) == ID:
        bad.append("the mirror is a <mirror>, which would replace Central")
if any(s.findtext(q("id")) == ID for s in root.findall(q("servers/server"))):
    bad.append("a <server> matches the mirror's id, so its credentials would go to the mirror")
if orig:
    before = ET.parse(orig).getroot()
    for kind in ("servers/server", "mirrors/mirror", "profiles/profile"):
        ids = lambda r: [e.findtext(q("id")) for e in r.findall(q(kind))]
        missing = [i for i in ids(before) if i not in ids(root)]
        if missing:
            bad.append("%s lost: %s" % (kind, missing))
print("\n".join(bad))
sys.exit(1 if bad else 0)
PY
}

verify "$mh/conf/settings.xml" "$tmp/settings.orig.xml" > "$tmp/verify.log"; check \
  "settings: repository and pluginRepository, releases only, active profile, no <mirror>, once" \
  "see the problems" "$tmp/verify.log"
grep -q '<!-- localRepository' "$mh/conf/settings.xml" && grep -q 'maven-default-http-blocker' "$mh/conf/settings.xml"; check \
  "the distribution's comments and its http blocker stay" "the helper dropped existing content" "$mh/conf/settings.xml"
! grep -q 'ns0:' "$mh/conf/settings.xml"; check \
  "the settings keep their default namespace" "elements got a namespace prefix, which Maven rejects" "$mh/conf/settings.xml"

mkdir -p "$tmp/new"
bash "$MAVEN_HELPER" "$tmp/new/settings.xml" > "$tmp/maven-new.log" 2>&1 && verify "$tmp/new/settings.xml" > "$tmp/verify.log"; check \
  "a missing settings file is created with just the mirror profile" "see the problems" "$tmp/verify.log"
printf '<settings><activeProfiles><activeProfile>x</activeProfile></activeProfiles></settings>\n' > "$tmp/plain.xml"
bash "$MAVEN_HELPER" "$tmp/plain.xml" > /dev/null 2>&1 && verify "$tmp/plain.xml" > "$tmp/verify.log" \
  && grep -q '<activeProfile>x</activeProfile>' "$tmp/plain.xml"; check \
  "settings with no namespace, and an activeProfiles list of their own, are merged" "see the problems" "$tmp/verify.log"

echo
# Exercise both retry loops with a failed mirror and a healthy upstream.
cat > "$tmp/mvn" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$RUNNER_TEMP/calls"
while [ "$#" -gt 0 ]; do
  if [ "$1" = --global-settings ]; then
    cmp -s "$2" "$RUNNER_TEMP/settings.orig.xml"
    exit $?
  fi
  shift
done
echo '[ERROR] Could not transfer artifact from mirror'
exit 9
STUB
cat > "$tmp/gradlew" <<'STUB'
#!/usr/bin/env bash
echo "$OCTOPUS_CENTRAL_MIRROR" >> "$RUNNER_TEMP/gradle-calls"
[ "$OCTOPUS_CENTRAL_MIRROR" = false ] && exit 0
printf '* What went wrong:\nstatus code 429\n* Try:\n'
exit 9
STUB
chmod +x "$tmp/mvn" "$tmp/gradlew"
sed -n '/^      - name: Maven build$/,/^      - name: /p' "$root/.github/workflows/common-java-maven-build.yml" |
  sed -n '/^        run: |$/,$p' | sed -n 's/^          //p' > "$tmp/build.sh"
cp "$mh/conf/settings.xml" "$tmp/active.xml"
PATH="$tmp:$PATH" OCTOPUS_ORIGINAL_MAVEN_SETTINGS="$backup" OCTOPUS_RETRY_DELAY_SECONDS=0 \
  bash -eo pipefail "$tmp/build.sh" > "$tmp/retry.log" 2>&1 &&
  grep -q 'tool=maven initial_mirror=true' "$tmp/retry.log" &&
  [ "$(grep -c . "$tmp/calls")" = 2 ] &&
  ! head -1 "$tmp/calls" | grep -q -- '--global-settings' &&
  cmp -s "$tmp/active.xml" "$mh/conf/settings.xml"; check \
  "only Maven retry bypasses mirror" "unexpected settings" "$tmp/retry.log"
(
  export OCTOPUS_CENTRAL_MIRROR=true OCTOPUS_RETRY_DELAY_SECONDS=0
  bash "$root/.github/scripts/gradle-with-retry.sh" "$tmp/gradlew" build &&
    [ "$OCTOPUS_CENTRAL_MIRROR" = true ]
) > "$tmp/gradle.log" 2>&1 &&
  grep -q 'tool=gradle initial_mirror=true' "$tmp/gradle.log" &&
  [ "$(cat "$tmp/gradle-calls")" = "$(printf 'true\nfalse')" ]; check \
  "only Gradle retry bypasses mirror" "unexpected flag" "$tmp/gradle.log"

echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
