#!/usr/bin/env bash
#
# Scenario tests for .github/scripts/github-packages-presence.sh — the finish-mode check that
# decides whether the routed publications are published again. The registry is replaced by the
# stub curl in ./ghp.
#
# The property under test: publish only when NO file of any routed publication is there, skip
# only when EVERY file of every one is, and fail — never guess — on everything else, because a
# GitHub Packages version cannot be replaced and a publish that died part-way leaves some files.
#
# Usage: bash .github/scripts/test/github-packages-presence-scenarios.sh   (from the repo root)

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$here/../github-packages-presence.sh"
[ -f "$SCRIPT" ] || { echo "github-packages-presence.sh not found"; exit 1; }

pass=0; fail=0
DECLARED="https://maven.pkg.github.com/octopusden/octopus-components-registry-service"
SHARED="https://maven.pkg.github.com/octopusden/octopus-maven-packages"
A=components-registry-automation
GAV="org.octopusden.octopus.components.registry.automation:$A:3.2.7"
DIR="org/octopusden/octopus/components/registry/automation/$A/3.2.7"
ONE="$GAV	$DECLARED	$A-3.2.7.pom $A-3.2.7-all.jar"
TWO="$ONE
org.octopusden.octopus:other-tool:3.2.7	$DECLARED/	other-tool-3.2.7.pom"

# run <name> <expected-rc> <expected-output-line or ''> <must-match> [<must-not-match>]
#   ROUTED (file content; NO_FILE=1 for none), GHP_CODES, NO_OUTPUT=1, WANT_CALL
run() {
  local name="$1" erc="$2" wout="$3" want="$4" nowant="${5:-}"
  export STATE_DIR; STATE_DIR="$(mktemp -d)"
  local routed="$STATE_DIR/routed" outf="$STATE_DIR/gh-output" out="$STATE_DIR/out" rc ok=true
  [ "${NO_FILE:-}" = 1 ] || printf '%s\n' "${ROUTED-$ONE}" > "$routed"
  [ "${NO_OUTPUT:-}" = 1 ] && outf=""
  PATH="$here/ghp:$PATH" env ROUTED_FILE="$routed" \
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
  if [ -n "${WANT_CALLS:-}" ] && [ "$(wc -l < "$STATE_DIR/calls.log" 2>/dev/null | tr -d ' ')" != "$WANT_CALLS" ]; then
    ok=false; echo "  calls: $(wc -l < "$STATE_DIR/calls.log" | tr -d ' ') expected $WANT_CALLS"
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
GHP_CODES="404 404" run "publishes when no file of the publication is there" 0 "missing=true" "publishing them"
GHP_CODES="200 200" WANT_CALLS=2 run "skips only when every file is there" 0 "missing=false" "nothing to publish"
GHP_CODES="302 200" run "a redirect to the file counts as there" 0 "missing=false" "nothing to publish"
GHP_CODES="200 404" run "refuses a publication with only its pom there" 1 "" "Only part of a routed publication.*missing: $A-3.2.7-all.jar"
GHP_CODES="404 200" run "refuses a publication with only its jar there" 1 "" "Only part of a routed publication.*missing: $A-3.2.7.pom"
ROUTED="$TWO" GHP_CODES="404 404 404" run "publishes when none of several is there" 0 "missing=true" "publishing them"
ROUTED="$TWO" GHP_CODES="200 200 200" run "skips when all of several are there" 0 "missing=false" ""
ROUTED="$TWO" GHP_CODES="200 200 404" run "refuses when only some publications are there" 1 "" "Only some routed publications.*present: .*$A.*missing: .*other-tool"

echo "-- never a guess ----------------------------------------------------------"
GHP_CODES=401 run "fails on an auth error rather than reading it as missing" 1 "" "HTTP 401"
GHP_CODES=500 run "fails on a server error" 1 "" "HTTP 500"
GHP_CODES=fail run "fails when the registry cannot be reached" 1 "" "HTTP 000"
GHP_CODES="404 500" run "one unanswered lookup fails the whole check" 1 "" "HTTP 500"
NO_FILE=1 run "fails when no list was written" 1 "" "could not be listed"
ROUTED='' run "fails on an empty list" 1 "" "could not be listed"
ROUTED="$ONE
!	bootJava" GHP_CODES="404 404" run "fails on a publication whose files could not be read" 1 "" "'bootJava' could not be read"
ROUTED="$GAV	$DECLARED	" run "fails on a publication with no file listed" 1 "" "No file is listed"
ROUTED="$GAV	$DECLARED	../x.pom" run "refuses a file name with a path in it" 1 "" "Unusable file name"
ROUTED="not a coordinate	$DECLARED	x.pom" run "fails on an unusable line" 1 "" "Unusable routed publication"
ROUTED="org.x:y:1.0	file:/tmp/repo	y-1.0.pom" run "refuses a non-https registry" 1 "" "not an https URL"
NO_OUTPUT=1 run "fails when the result cannot be reported" 1 "" "No GITHUB_OUTPUT"

echo "-- where it asks ---------------------------------------------------------"
WANT_CALL="HEAD $DECLARED/$DIR/$A-3.2.7-all.jar " \
  run "asks the listed registry for each listed file" 0 "missing=true" ""
ROUTED="$GAV	$SHARED	$A-3.2.7.pom" WANT_CALL="HEAD $SHARED/$DIR/$A-3.2.7.pom " \
  run "asks a shared registry when the list names one" 0 "missing=true" ""
ROUTED="$TWO" GHP_CODES="404 404 404" WANT_CALL="HEAD $DECLARED/org/octopusden/octopus/other-tool/3.2.7/other-tool-3.2.7.pom " \
  run "a trailing slash on the URL does not double up" 0 "missing=true" ""

echo
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
