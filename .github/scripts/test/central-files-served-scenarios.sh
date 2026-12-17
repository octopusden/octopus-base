#!/usr/bin/env bash
#
# Scenario tests for .github/scripts/central-files-served.sh — the finish-mode check that Maven
# Central serves every file of the version, not only the poms the preflight saw. repo1 is the
# stub curl next to this file (the one portal-publish-scenarios.sh uses), so the file set per
# packaging is exercised through the same repo1-files.sh the Portal helper sources.
#
# The property under test: finish only when every expected file answers 200; a missing file is
# "wait and re-dispatch", a packaging with no known file set is a refusal that points at the
# manual recovery — waiting would never make it pass.
#
# Needs bash >= 4, as repo1-files.sh does. Usage (from the repo root):
#   bash .github/scripts/test/central-files-served-scenarios.sh

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$here/../central-files-served.sh"
[ -f "$SCRIPT" ] || { echo "central-files-served.sh not found"; exit 1; }
if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then echo "needs bash >= 4 (this is $BASH_VERSION)"; exit 1; fi

pass=0; fail=0
LIB="org.octopusden.octopus:octopus-quality-plugin"
MARKER="org.octopusden.octopus-quality:org.octopusden.octopus-quality.gradle.plugin"
BASE="org/octopusden/octopus/octopus-quality-plugin/2.5.0/octopus-quality-plugin-2.5.0"

# run <name> <expected-rc> <must-match> [<must-not-match>]
#   COORDS (file content; NO_FILE=1 for none), and the stub's REPO1_* / POM_* knobs
run() {
  local name="$1" erc="$2" want="$3" nowant="${4:-}"
  export STATE_DIR; STATE_DIR="$(mktemp -d)"
  local out="$STATE_DIR/out" rc ok=true
  [ "${NO_FILE:-}" = 1 ] || printf '%s\n' "${COORDS-$LIB
$MARKER}" > "$STATE_DIR/coords"
  PATH="$here:$PATH" COORDS_FILE="$STATE_DIR/coords" BUILD_VERSION=2.5.0 RUNNER_TEMP="$STATE_DIR" RETRY_DELAY=0 \
    "$BASH" "$SCRIPT" > "$out" 2>&1
  rc=$?
  [ "$rc" = "$erc" ] || { ok=false; echo "  rc=$rc expected=$erc"; }
  [ -n "$want" ] && ! grep -qE "$want" "$out" && { ok=false; echo "  missing: $want"; }
  [ -n "$nowant" ] && grep -qE "$nowant" "$out" && { ok=false; echo "  unexpected: $nowant"; }
  if [ -n "${WANT_CALL:-}" ] && ! grep -qF -- "$WANT_CALL" "$STATE_DIR/calls.log" 2>/dev/null; then
    ok=false; echo "  no call: $WANT_CALL"; sed 's/^/    calls: /' "$STATE_DIR/calls.log" 2>/dev/null
  fi
  if $ok; then echo "PASS  $name"; pass=$((pass+1)); else
    echo "FAIL  $name"; fail=$((fail+1)); sed 's/^/    | /' "$out"
  fi
}

echo "-- every file, not just the pom ------------------------------------------"
# jar packaging: pom, jar, sources, javadoc and a signature each = 8; the marker: pom + .asc = 2.
run "finishes when every file is served" 0 "serves all 10 expected file"
REPO1_MISSING_SUFFIX="-2.5.0.jar" run "refuses while the jar is not served" 1 \
  "does not serve every file yet::.*octopus-quality-plugin-2.5.0.jar of 2.5.0" "Re-dispatch.*recover-release|serves all"
REPO1_MISSING_SUFFIX="-sources.jar.asc" run "refuses while a signature is not served" 1 "sources.jar.asc of 2.5.0"
REPO1_MISSING_SUFFIX="-javadoc.jar" run "refuses while the javadoc is not served" 1 "javadoc.jar of 2.5.0"
REPO1_MISSING_SUFFIX="plugin-2.5.0.pom" run "refuses when a pom itself is gone" 1 "octopus-quality-plugin-2.5.0.pom of 2.5.0"
POM_STYLE=gradle REPO1_MISSING_SUFFIX=".module" run "requires the Gradle module when the pom announces one" 1 "\.module of 2.5.0"
POM_STYLE=gradle run "finishes with the Gradle module served" 0 "serves all 12 expected file"
REPO1_MISSING_SUFFIX="-2.5.0.jar" run "a missing file means wait, then re-dispatch" 1 "Re-dispatch the same version once repo1 serves every file"

echo "-- never a guess ----------------------------------------------------------"
REPO1_POM_FOR_UNKNOWN=1 POM_PACKAGING=war run "refuses a packaging with no known file set, without telling to wait" 1 \
  "cannot be checked::.*octopus-quality-plugin:2.5.0 \(packaging 'war'\).*recover-release.sh" "Re-dispatch the same version"
NO_FILE=1 run "refuses when nothing was listed" 1 "Central files not checked"
COORDS='' run "refuses an empty list" 1 "Central files not checked"
REPO1_CODES="200 500" run "an unanswered request is not a pass" 1 "did not answer for .*\(HTTP 500\)" "serves all"
REPO1_CODES="429 200" run "a short 429 is asked again and the release finishes" 0 \
  "did not answer for .*\(HTTP 429\); asking again in 0s" "Maven Central did not answer::"
REPO1_CODES="429 200" STUB_RETRY_AFTER=1 run "a Retry-After is waited out before asking again" 0 "asking again in 1s"
REPO1_CODES="200 404" run "a missing file is not asked again" 1 "does not serve every file yet" "asking again"
REPO1_CODES="200 000" run "a dropped connection is no answer, with code 000" 1 "did not answer for .*\(HTTP 000\)" "does not serve"
REPO1_CODES="200 429" run "a 429 is reported as no answer, not as a missing file" 1 \
  "Maven Central did not answer::.*\(HTTP 429\).*rate-limiting this runner" "does not serve"
REPO1_CODES="429" run "a 429 on the pom is no answer either" 1 "did not answer for .*plugin-2.5.0.pom \(HTTP 429\)" "does not serve"
HEAD_CURL_FAIL=1 run "a cut-off HEAD cannot confirm a file despite HTTP 200" 1 "transfer cut off" "serves all"
POM_CURL_FAIL=1 run "a pom transfer cut off is no answer" 1 "transfer cut off" "does not serve"

echo "-- what it asks ----------------------------------------------------------"
WANT_CALL="HEAD https://repo1.maven.org/maven2/$BASE-sources.jar" \
  run "asks repo1 for the listed coordinate at the version being finished" 0 ""
COORDS="$LIB" WANT_CALL="GET https://repo1.maven.org/maven2/$BASE.pom" \
  run "reads the packaging from the pom" 0 "serves all 8 expected file"

echo
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
