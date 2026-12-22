#!/usr/bin/env bash
#
# Scenario tests for the "Push to docker registry" step of common-java-gradle-release.yml.
# The step's own `run:` body is extracted from the workflow and executed with `docker` and
# `sleep` stubbed, so there is no second copy of the logic to drift.
#
# Usage: bash .github/scripts/test/docker-push-retry-scenarios.sh   (from the repo root)

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
workflow="$here/../../workflows/common-java-gradle-release.yml"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

python3 - "$workflow" "$work/body" <<'PY' || exit 1
import sys, textwrap
text = open(sys.argv[1], encoding="utf-8").read()
step = text.split("      - name: Push to docker registry\n")
if len(step) != 2:
    sys.exit("step 'Push to docker registry' not found exactly once")
lines = step[1].split("        run: |\n", 1)[1].splitlines()
# What the body cannot show: the modes that must not push, and a failed push stopping the job
# before the first upload.
header = step[1].split("        run: |\n", 1)[0]
condition = next(l for l in header.splitlines() if l.strip().startswith("if:"))
for guard in ("inputs.docker-image", "!inputs.dry-run", "steps.preflight.outputs.mode != 'finish'",
              "inputs.resume-deployment-id == ''"):
    if guard not in condition:
        sys.exit("the push step lost its condition: " + guard)
if "continue-on-error" in header:
    sys.exit("a failed push must stop the job")
for name in ("Publish to Sonatype Nexus", "Publish deployment via Central Portal", "Publish to GitHub Packages"):
    publish = step[1].split("      - name: " + name + "\n")
    if len(publish) != 2:
        sys.exit("'%s' does not come after the push" % name)
    if any(f in publish[1].split("      - name:", 1)[0].split("run:", 1)[0] for f in ("always()", "failure()", "cancelled()")):
        sys.exit("'%s' can run after a failed push" % name)
body = []
for line in lines:
    if line.strip() and not line.startswith(" " * 10):
        break
    body.append(line)
body = textwrap.dedent("\n".join(body))
if "docker push" not in body:
    sys.exit("extracted body does not push; extraction is wrong")
open(sys.argv[2], "w", encoding="utf-8").write(body + "\n")
PY

mkdir "$work/bin"
cat > "$work/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$STATE/calls"
line="$(sed -n "$(wc -l < "$STATE/calls" | tr -d ' ')p" "$STATE/attempts")"
[ -n "$line" ] || { echo "stub docker: unexpected attempt" >&2; exit 99; }
echo "${line#* }" >&2
exit "${line%% *}"
STUB
# shellcheck disable=SC2016 # expanded by the stub, not here
printf '%s\n' '#!/usr/bin/env bash' 'echo "$1" >> "$STATE/sleeps"' > "$work/bin/sleep"
chmod +x "$work/bin/docker" "$work/bin/sleep"

pass=0; fail=0
# run <name> <attempts: "exit-code output" per line> <expected-rc> <expected pushes> <expected sleeps> <must-match>
run() {
  local state="$work/state" rc pushes sleeps ok=true
  rm -rf "$state"; mkdir "$state"; : > "$state/sleeps"
  printf '%s\n' "$2" > "$state/attempts"
  # The step declares no shell, so the runner uses `bash -e`, without pipefail.
  PATH="$work/bin:$PATH" STATE="$state" RUNNER_TEMP="$state" DOCKER_IMAGE=app BUILD_VERSION=1.2.3 \
    bash -e "$work/body" > "$state/out" 2>&1
  rc=$?
  pushes="$(grep -cx 'push ghcr.io/octopusden/app:1.2.3' "$state/calls")"
  sleeps="$(tr '\n' ' ' < "$state/sleeps")"
  [ "$rc" = "$3" ] || { ok=false; echo "  rc: want $3, got $rc"; }
  [ "$pushes" = "$4" ] || { ok=false; echo "  pushes: want $4, got $pushes"; }
  [ "${sleeps% }" = "$5" ] || { ok=false; echo "  sleeps: want '$5', got '${sleeps% }'"; }
  grep -qE "$6" "$state/out" || { ok=false; echo "  missing: $6"; }
  if [ "$3" = 0 ] && grep -q '::error' "$state/out"; then ok=false; echo "  unexpected ::error"; fi
  if $ok; then pass=$((pass+1)); echo "ok   $1"
  else fail=$((fail+1)); echo "FAIL $1"; sed 's/^/     | /' "$state/out"; fi
}

run "a push that succeeds runs once" "0 digest: sha256:1" 0 1 "" 'digest'
run "a dropped blob costs another push, not a build" $'1 unknown blob\n0 digest: sha256:1' 0 2 "30" '::warning title=Docker push retried::'
run "the last attempt can still succeed" $'1 unknown blob\n1 unknown blob\n1 EOF\n0 digest: sha256:1' 0 4 "30 60 120" 'digest'
run "a push that never succeeds fails the step and says what to do" $'1 unknown blob\n1 unknown blob\n1 unknown blob\n1 unknown blob' 1 4 "30 60 120" '::error title=Docker push failed on every attempt::.*in 4 attempts \(unknown blob\).*safe to start the release again'
run "a denied push is not repeated" "1 denied: permission_denied: write_package" 1 1 "" '::error title=Docker push refused::'
run "an unauthorized push is not repeated" "1 unauthorized: authentication required" 1 1 "" '::error title=Docker push refused::'
run "only an error counts as a refusal, not a name in the output" $'1 [ghcr.io/octopusden/access-denied-page] unknown blob\n0 digest: sha256:1' 0 2 "30" 'digest'

echo "passed: $pass, failed: $fail"
[ "$fail" -eq 0 ]
