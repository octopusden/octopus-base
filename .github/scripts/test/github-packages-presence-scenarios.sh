#!/usr/bin/env bash
#
# Scenario tests for .github/scripts/github-packages-presence.sh — the finish-mode check that
# decides whether the routed publications are published again. The registry is replaced by the
# stub curl in ./ghp.
#
# The property under test: publish only when NONE is there, skip only when ALL are, and fail —
# never guess — on everything else, because a GitHub Packages version cannot be replaced.
#
# Usage: bash .github/scripts/test/github-packages-presence-scenarios.sh   (from the repo root)

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$here/../github-packages-presence.sh"
[ -f "$SCRIPT" ] || { echo "github-packages-presence.sh not found"; exit 1; }

pass=0; fail=0
DECLARED="https://maven.pkg.github.com/octopusden/octopus-components-registry-service"
SHARED="https://maven.pkg.github.com/octopusden/octopus-maven-packages"
ONE="org.octopusden.octopus.components.registry.automation:components-registry-automation:3.2.7	$DECLARED"
TWO="$ONE
org.octopusden.octopus:other-tool:3.2.7	$DECLARED/"

# run <name> <expected-rc> <expected-output-line or ''> <must-match> [<must-not-match>]
#   ROUTED (file content; NO_FILE=1 for none), GHP_CODES, OVERRIDE, NO_OUTPUT=1
run() {
  local name="$1" erc="$2" wout="$3" want="$4" nowant="${5:-}"
  export STATE_DIR; STATE_DIR="$(mktemp -d)"
  local routed="$STATE_DIR/routed" outf="$STATE_DIR/gh-output" out="$STATE_DIR/out" rc ok=true
  [ "${NO_FILE:-}" = 1 ] || printf '%s\n' "${ROUTED-$ONE}" > "$routed"
  [ "${NO_OUTPUT:-}" = 1 ] && outf=""
  PATH="$here/ghp:$PATH" env ROUTED_FILE="$routed" REGISTRY_OVERRIDE="${OVERRIDE:-}" \
    GITHUB_PACKAGES_USERNAME=octopusden GITHUB_PACKAGES_TOKEN=s3cret GITHUB_OUTPUT="$outf" \
    GHP_CODES="${GHP_CODES:-404}" "${BASH:-bash}" "$SCRIPT" > "$out" 2>&1
  rc=$?
  [ "$rc" = "$erc" ] || { ok=false; echo "  rc=$rc expected=$erc"; }
  local got=""; [ -n "$outf" ] && [ -f "$outf" ] && got="$(cat "$outf")"
  [ "$got" = "$wout" ] || { ok=false; echo "  GITHUB_OUTPUT='$got' expected='$wout'"; }
  [ -n "$want" ] && ! grep -qE "$want" "$out" && { ok=false; echo "  missing: $want"; }
  [ -n "$nowant" ] && grep -qE "$nowant" "$out" && { ok=false; echo "  unexpected: $nowant"; }
  if [ -n "${WANT_CALL:-}" ] && ! grep -qF -- "$WANT_CALL" "$STATE_DIR/calls.log" 2>/dev/null; then
    ok=false; echo "  no call: $WANT_CALL"; sed 's/^/    calls: /' "$STATE_DIR/calls.log" 2>/dev/null
  fi
  # Every request is a HEAD with the credential on stdin, never in argv.
  if [ -s "$STATE_DIR/calls.log" ] && grep -qvE '^HEAD https://[^ ]+ user = "octopusden:s3cret"$' "$STATE_DIR/calls.log"; then
    ok=false; echo "  a request was not a HEAD with the credential on stdin:"; sed 's/^/    /' "$STATE_DIR/calls.log"
  fi
  if $ok; then echo "PASS  $name"; pass=$((pass+1)); else
    echo "FAIL  $name"; fail=$((fail+1)); sed 's/^/    | /' "$out"
  fi
}

echo "-- the decision -----------------------------------------------------------"
GHP_CODES=404 run "publishes when the publication is missing" 0 "missing=true" "publishing them"
GHP_CODES=200 run "skips when the publication is there" 0 "missing=false" "nothing to publish"
GHP_CODES=302 run "a redirect to the file counts as there" 0 "missing=false" "nothing to publish"
ROUTED="$TWO" GHP_CODES="404 404" run "publishes when none of several is there" 0 "missing=true" "publishing them"
ROUTED="$TWO" GHP_CODES="200 200" run "skips when all of several are there" 0 "missing=false" ""
ROUTED="$TWO" GHP_CODES="200 404" run "refuses when only some are there" 1 "" "Only some routed publications.*present: .*components-registry-automation.*missing: .*other-tool"

echo "-- never a guess ----------------------------------------------------------"
GHP_CODES=401 run "fails on an auth error rather than reading it as missing" 1 "" "HTTP 401"
GHP_CODES=500 run "fails on a server error" 1 "" "HTTP 500"
GHP_CODES=fail run "fails when the registry cannot be reached" 1 "" "HTTP 000"
ROUTED="$TWO" GHP_CODES="404 500" run "one unanswered lookup fails the whole check" 1 "" "HTTP 500"
NO_FILE=1 run "fails when the preflight wrote no list" 1 "" "listed no publication"
ROUTED='' run "fails on an empty list" 1 "" "listed no publication"
ROUTED="not a coordinate	$DECLARED" run "fails on an unusable line" 1 "" "Unusable routed publication"
ROUTED="org.x:y:1.0	file:/tmp/repo" run "refuses a non-https registry" 1 "" "not an https URL"
NO_OUTPUT=1 run "fails when the result cannot be reported" 1 "" "No GITHUB_OUTPUT"

echo "-- where it asks ---------------------------------------------------------"
WANT_CALL="HEAD $DECLARED/org/octopusden/octopus/components/registry/automation/components-registry-automation/3.2.7/components-registry-automation-3.2.7.pom " \
  run "asks the declared registry for the pom at that version" 0 "missing=true" ""
OVERRIDE="$SHARED" WANT_CALL="HEAD $SHARED/org/octopusden/octopus/components/registry/automation/components-registry-automation/3.2.7/components-registry-automation-3.2.7.pom " \
  run "a shared registry replaces the declared URL" 0 "missing=true" ""
ROUTED="$TWO" GHP_CODES="404 404" WANT_CALL="HEAD $DECLARED/org/octopusden/octopus/other-tool/3.2.7/other-tool-3.2.7.pom " \
  run "a trailing slash on the URL does not double up" 0 "missing=true" ""

echo
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
