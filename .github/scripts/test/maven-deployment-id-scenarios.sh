#!/usr/bin/env bash
#
# Scenario tests for the "Read the Portal deployment id" step of
# .github/workflows/common-java-maven-release.yml.
#
# The script under test is the step's `run:` body, EXTRACTED from the workflow and executed the way
# a runner executes `shell: bash`, so there is no second copy of the logic to drift.
#
# The property under test: a deploy through central-publishing-maven-plugin that left no
# deployment id stops the release, because without the id the Portal step is skipped and nothing
# confirms that Central serves the version before it is tagged and registered. A publication that
# does not go through the Portal still passes with an empty id, as before.
#
# Usage: bash .github/scripts/test/maven-deployment-id-scenarios.sh   (from the repo root)

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
workflow="$here/../../workflows/common-java-maven-release.yml"
[ -f "$workflow" ] || { echo "workflow not found: $workflow"; exit 1; }

body="$(mktemp)"
python3 - "$workflow" "$body" <<'PY'
import io, sys
workflow, out = sys.argv[1], sys.argv[2]
lines = io.open(workflow, encoding="utf-8").read().splitlines()
try:
    start = next(i for i, l in enumerate(lines) if l.strip() == "- name: Read the Portal deployment id")
except StopIteration:
    sys.exit("step 'Read the Portal deployment id' not found")
run = next((i for i in range(start, len(lines)) if lines[i].strip() == "run: |"), None)
if run is None:
    sys.exit("the step has no 'run: |' body")
shell = next((lines[i].strip() for i in range(start, run) if lines[i].strip().startswith("shell:")), None)
if shell != "shell: bash":
    sys.exit("scenarios only model 'shell: bash'; step declares %r" % shell)
indent = len(lines[run]) - len(lines[run].lstrip()) + 2
collected = []
for line in lines[run + 1:]:
    if line.strip() and not line.startswith(" " * indent):
        break
    collected.append(line[indent:] if len(line) > indent else line.strip())
if not any("deploymentId" in l for l in collected):
    sys.exit("extracted body does not read deploymentId; extraction is wrong")
io.open(out, "w", encoding="utf-8").write("\n".join(collected) + "\n")
PY
[ -s "$body" ] || { echo "could not extract the step body"; exit 1; }

pass=0; fail=0
# run <name> <expected-rc> <expected id output> <must-match> [<must-not-match>]
#   LOG  the deploy log the step reads
run() {
  local name="$1" erc="$2" eid="$3" want="$4" nowant="${5:-}" dir out rc ok=true
  dir="$(mktemp -d)"; out="$dir/out"
  printf '%s\n' "$LOG" > "$dir/maven-deploy.log"
  : > "$dir/github-output"
  RUNNER_TEMP="$dir" GITHUB_OUTPUT="$dir/github-output" \
    bash --noprofile --norc -eo pipefail "$body" > "$out" 2>&1
  rc=$?
  [ "$rc" = "$erc" ] || { ok=false; echo "  rc=$rc expected=$erc"; }
  if [ -n "$eid" ] && ! grep -qxF "$eid" "$dir/github-output"; then
    ok=false; echo "  output: $(cat "$dir/github-output") expected: $eid"
  fi
  [ -n "$want" ] && ! grep -qE -- "$want" "$out" && { ok=false; echo "  missing: $want"; }
  [ -n "$nowant" ] && grep -qE -- "$nowant" "$out" && { ok=false; echo "  unexpected: $nowant"; }
  if $ok; then echo "PASS  $name"; pass=$((pass+1)); else
    echo "FAIL  $name"; fail=$((fail+1)); sed 's/^/    | /' "$out"
  fi
}

LOG='' run "an empty log cannot rule out a Portal deployment" 1 "" "Missing Maven deploy log" "not Portal-bound"

# Lines as octopus-wl-tool's release run 41021743786 printed them (central-publishing 0.12.0).
GOAL='[INFO] --- central-publishing:0.12.0:publish (injected-central-publishing) @ wl-tool ---'
UPLOADED='[INFO] Uploaded bundle successfully, deployment name: Deployment, deploymentId: 9fe1ef07-5330-4910-9b27-f0a446844f41. Deployment will publish automatically'

LOG="$GOAL
$UPLOADED" run "reads the id the plugin printed" 0 "id=9fe1ef07-5330-4910-9b27-f0a446844f41" "Portal deployment: 9fe1ef07" "::error"
LOG="$GOAL
[INFO] BUILD SUCCESS" run "the plugin ran and printed no id: stops before the tag" 1 "" \
  "::error title=No Portal deployment id::.*not tagged or registered"
LOG='[INFO] --- central-publishing-maven-plugin:0.4.0:publish (injected-central-publishing) @ x ---' \
  run "the pre-3.9 goal line counts as well" 1 "" "No Portal deployment id"
LOG='[INFO] --- maven-deploy-plugin:3.1.1:deploy (default-deploy) @ x ---
[INFO] Uploaded to nexus: https://nexus.example/x.jar' \
  run "a deploy that is not Portal-bound still passes with an empty id" 0 "id=" "not Portal-bound" "::error"
LOG='[INFO] Downloaded from central: https://repo.maven.apache.org/maven2/org/sonatype/central/central-publishing-maven-plugin/0.12.0/central-publishing-maven-plugin-0.12.0.pom' \
  run "a plugin download alone proves no upload" 1 "" "Unconfirmed Maven deployment"
LOG='Picked up JAVA_TOOL_OPTIONS: -Dfile.encoding=UTF-8' \
  run "quiet Maven with JVM stderr cannot bypass the check" 1 "" "Unconfirmed Maven deployment" "not Portal-bound"
LOG='[INFO] --- deploy:3.1.1:deploy (default-deploy) @ x ---' \
  run "a deploy goal without an upload cannot bypass the check" 1 "" "Unconfirmed Maven deployment"
LOG='[INFO] --- deploy:3.1.1:deploy (default-deploy) @ x ---
[INFO] Uploaded to github: https://maven.pkg.github.com/o/r/x.jar' \
  run "Maven 3.9 standard upload" 0 "id=" "not Portal-bound"
LOG="[INFO] --- deploy:3.1.1:deploy (default-deploy) @ x ---
[INFO] Uploaded to github: https://maven.pkg.github.com/o/r/x.jar
$GOAL" run "Portal goal wins over other uploads" 1 "" "No Portal deployment id"

echo
LOG=$'[INFO] --- deploy:3.1.1:deploy (default-deploy) @ x ---\n[INFO] Uploaded to github: https://example/x.jar\n[INFO] --- \e[32mcentral-publishing\e[0m:0.12.0:publish' \
  run "colour cannot hide a Portal goal in a mixed reactor" 1 "" "No Portal deployment id"
echo "RESULT: pass=$pass fail=$fail"
[ "$fail" = 0 ]
