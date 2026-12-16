#!/usr/bin/env bash
#
# Scenario tests for .github/scripts/central-preflight.sh.
#
# Maven Central and the GitHub API are replaced by the stubs in ./preflight (put on
# PATH), so every verdict — including the ones that need a specific mix of published and
# free coordinates, or a lookup that fails without saying 404 — runs offline and
# deterministically.
#
# The property under test is asymmetric and worth stating: the ONLY outcome that may stop
# a release is "every coordinate the upload would send is already on Central". Everything
# inconclusive must proceed, because this check exists to save a doomed build, never to
# become a new way for a workable release not to run.
#
# Usage: bash .github/scripts/test/central-preflight-scenarios.sh   (from the repo root)

# The script under test runs under the SAME interpreter as this suite ($BASH), not whatever
# `bash` resolves to on PATH: parameter expansion differs between bash 3.2 and bash 5, and a
# suite that silently ran the newer one would not be testing the interpreter it was invoked with.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$here/../central-preflight.sh"
[ -f "$SCRIPT" ] || { echo "central-preflight.sh not found next to the test dir"; exit 1; }

pass=0; fail=0

# run <name> <expected-rc> <must-match> [<must-not-match>]
# Scenario knobs are passed by the caller as environment variables (see the stubs).
run() {
  local name="$1" erc="$2" want="$3" nowant="${4:-}"
  export STATE_DIR RUNNER_TEMP
  STATE_DIR="$(mktemp -d)"; RUNNER_TEMP="$(mktemp -d)"

  local coords="$RUNNER_TEMP/coords.txt"
  if [ "${NO_COORDS_FILE:-}" = "1" ]; then
    coords="$RUNNER_TEMP/absent.txt"
  elif [ "${UNTERMINATED:-}" = "1" ]; then
    # No trailing newline: `read` returns non-zero on the last line, so a loop that tests
    # only its exit status silently drops that coordinate.
    printf '%s' "${COORDS-org.octopusden.octopus:client}" > "$coords"
  else
    printf '%s\n' "${COORDS-org.octopusden.octopus:client}" > "$coords"
  fi

  # Computed rather than expanded inline: "empty on purpose" and "unset, use the default"
  # are different things, and a nested parameter expansion cannot express both.
  local bv="${VERSION:-2.0.105}"
  [ "${NO_VERSION:-}" = "1" ] && bv=""

  local out="$STATE_DIR/out.txt" rc ok=true
  PATH="$here/preflight:$PATH" env \
    BUILD_VERSION="$bv" \
    COORDS_FILE="$coords" \
    DRY_RUN="${DRY:-false}" \
    PREFLIGHT_BUDGET="${BUDGET:-90}" PREFLIGHT_RETRY_DELAY="${RETRY_DELAY:-0}" \
    GITHUB_REPOSITORY="${REPO-octopusden/octopus-external-systems-client}" \
    REPO1_CODES="${REPO1_CODES:-404}" \
    EXPECT_COORDS="${COORDS-org.octopusden.octopus:client}" \
    EXPECT_VERSION="${VERSION:-2.0.105}" \
    TAG_STATE="${TAG_STATE:-no}" RELEASE_STATE="${RELEASE_STATE:-no}" \
    OCTOPUS_GITHUB_PACKAGES_PUBLICATIONS="${ROUTED:-}" \
    FLOW_TYPE="${FLOW:-}" TAGS="${TAGS:-}" TAGS_STATE="${TAGS_STATE:-ok}" \
    GITHUB_OUTPUT="${GH_OUTPUT-$STATE_DIR/github-output}" \
    "${BASH:-bash}" "$SCRIPT" >"$out" 2>&1
  rc=$?

  [ "$rc" = "$erc" ] || { ok=false; echo "  rc=$rc expected=$erc"; }
  [ -n "$want" ] && ! grep -qE "$want" "$out" && { ok=false; echo "  missing: $want"; }
  [ -n "$nowant" ] && grep -qE "$nowant" "$out" && { ok=false; echo "  unexpected: $nowant"; }
  if [ -n "${WANT_REPO1_CALLS:-}" ]; then
    # No `|| echo 0`: with the file present and no match, grep -c prints 0 and exits 1, so
    # the fallback would fire too and n would become two lines.
    local n=0
    [ -f "$STATE_DIR/calls.log" ] && n=$(grep -c 'maven2' "$STATE_DIR/calls.log")
    [ "$n" = "$WANT_REPO1_CALLS" ] || { ok=false; echo "  repo1 calls=$n expected=$WANT_REPO1_CALLS"; }
  fi
  if [ -n "${MAX_TIMEOUT:-}" ] && ! awk -v cap="$MAX_TIMEOUT" '$1 <= 0 || $1 > cap {exit 1}' "$STATE_DIR/timeouts"; then
    ok=false; echo "  request timeout exceeds the preflight budget"
  fi
  # Only the status code is read, so a body must never be requested. Asserted on every
  # scenario rather than in one of its own: a regression to GET would otherwise stay green.
  if [ -s "$STATE_DIR/calls.log" ] && grep -qv '^HEAD ' "$STATE_DIR/calls.log"; then
    ok=false; echo "  a repo1 request was not a HEAD:"; sed 's/^/    /' "$STATE_DIR/calls.log"
  fi
  # The mode is the step's only output, and every scenario says whether it must be there:
  # a finish that is announced but not handed over would run a full upload, and one handed
  # over without being announced would skip the upload silently.
  local mode=""
  [ -f "$STATE_DIR/github-output" ] && mode="$(cat "$STATE_DIR/github-output")"
  [ "$mode" = "${WANT_MODE:-}" ] || { ok=false; echo "  GITHUB_OUTPUT='$mode' expected='${WANT_MODE:-}'"; }
  if $ok; then echo "PASS  $name"; pass=$((pass+1)); else
    echo "FAIL  $name"; fail=$((fail+1)); sed 's/^/    | /' "$out"
  fi
}

TWO_COORDS='org.octopusden.octopus:client
org.octopusden.octopus:teamcity-client'

echo "-- the version is free ---------------------------------------------------"
REPO1_CODES=404 \
  run "starts the release when Central holds nothing" 0 "the version is free" "::error"
COORDS="$TWO_COORDS" REPO1_CODES="404 404" WANT_REPO1_CALLS=2 \
  run "checks every coordinate, not just the first" 0 "the version is free" "::error"

echo "-- the version is fully published (the only stopping verdict) -------------"
REPO1_CODES=200 TAG_STATE=yes RELEASE_STATE=yes \
  run "stops when published and already recorded (#195)" 1 "Version already released" "Version published but not recorded"
REPO1_CODES=200 TAG_STATE=yes RELEASE_STATE=yes \
  run "classifies the stop as deterministic" 1 "RELEASE_PUBLISH_CLASS=deterministic"
REPO1_CODES=200 TAG_STATE=yes RELEASE_STATE=yes \
  run "says the retry cannot help" 1 "RELEASE_PUBLISH_RETRYABLE=false"
REPO1_CODES=200 TAG_STATE=no RELEASE_STATE=no \
  run "stops with the recovery when published but unrecorded (#189)" 1 "Version published but not recorded" "could not be determined"
REPO1_CODES=200 TAG_STATE=yes RELEASE_STATE=no \
  run "treats a tag without a release as unrecorded" 1 "octopus-base#189"
REPO1_CODES=200 TAG_STATE=fail RELEASE_STATE=yes \
  run "does not read a failed tag lookup as absent" 1 "could not be determined" "published but not recorded"
COORDS="$TWO_COORDS" REPO1_CODES="200 200" TAG_STATE=yes RELEASE_STATE=yes \
  run "stops only after every coordinate answers present" 1 "all 2 coordinate"
# The remedy it prints is copied by an operator during an incident, so it has to be runnable:
# recover-release.sh takes the coordinates as ONE comma-separated argument, and a space-separated
# list makes it exit with usage for every multi-module component.
COORDS="$TWO_COORDS" REPO1_CODES="200 200" TAG_STATE=no RELEASE_STATE=no \
  run "prints the coordinates comma-separated, as the reconciler takes them" 1 "org.octopusden.octopus:client,org.octopusden.octopus:teamcity-client"

echo "-- inconclusive: must proceed --------------------------------------------"
COORDS="$TWO_COORDS" REPO1_CODES="200 404" WANT_REPO1_CALLS=2 \
  run "proceeds on a partial overlap, saying why" 0 "partially on Maven Central" "::error"
REPO1_CODES=500 \
  run "proceeds when Central does not answer" 0 "inconclusive" "::error"
COORDS="$TWO_COORDS" REPO1_CODES="200 000" \
  run "proceeds when one coordinate is unanswered, even with another published" 0 "inconclusive" "::error"
COORDS="$TWO_COORDS" REPO1_CODES="000 200" WANT_REPO1_CALLS=1 \
  run "stops asking once the verdict is already inconclusive" 0 "already inconclusive" "::error"
REPO1_CODES=200 TAG_STATE=yes RELEASE_STATE=yes \
  run "does not call a tagged release complete without the log" 1 "octopus-release-log"
echo "-- a 429 or 5xx is asked again; the log names the code ----------------------"
REPO1_CODES="429 404" WANT_REPO1_CALLS=2 \
  run "a 429 then 404: asked again, and the version is free" 0 "retry .*repo1 answered HTTP 429" "inconclusive"
REPO1_CODES="503 404" WANT_REPO1_CALLS=2 \
  run "a 5xx is asked again too" 0 "repo1 answered HTTP 503" "inconclusive"
REPO1_CODES=429 WANT_REPO1_CALLS=3 \
  run "only 429s: three asks, then inconclusive with the code" 0 "inconclusive::.*\(HTTP 429\)" "::error"
REPO1_CODES="000 404" WANT_REPO1_CALLS=1 \
  run "a dropped connection is not asked again" 0 "did not answer: HTTP 000" "retry"
REPO1_CODES="429 404" BUDGET=5 MAX_TIMEOUT=5 WANT_REPO1_CALLS=2 run "both probes fit the remaining budget" 0 "the version is free"
REPO1_CODES=429 RETRY_DELAY=5 BUDGET=3 WANT_REPO1_CALLS=1 \
  run "no retry the budget cannot cover" 0 "inconclusive" "retry"
COORDS="$TWO_COORDS" BUDGET=0 WANT_REPO1_CALLS=0 \
  run "stops asking once its time budget is spent, and proceeds" 0 "budget for this check is spent" "::error"
COORDS="$TWO_COORDS" BUDGET=0 \
  run "says the budget is why the answer is missing" 0 "within this check's 0s budget"
NO_COORDS_FILE=1 \
  run "proceeds when the publication set could not be listed" 0 "preflight skipped" "::error"
COORDS="" \
  run "proceeds on an empty coordinate list" 0 "preflight skipped" "::error"
COORDS='not-a-coordinate
org.octopusden.octopus:client' REPO1_CODES=404 WANT_REPO1_CALLS=1 \
  run "ignores an unusable line and checks the rest" 0 "Ignoring 'not-a-coordinate'"
COORDS="org.octopusden.octopus:client:2.0.105" WANT_REPO1_CALLS=0 \
  run "refuses a coordinate that still carries a version" 0 "Ignoring 'org.octopusden.octopus:client:2.0.105'"
COORDS='org.octopusden.octopus:../../evil' WANT_REPO1_CALLS=0 \
  run "refuses a coordinate that could escape the repo1 path" 0 "Ignoring"
COORDS=":" \
  run "proceeds when every coordinate was unusable" 0 "preflight skipped"

echo "-- inputs that used to stop the release ----------------------------------"
# The two paths the review found unpinned. Both are guarded upstream and neither is
# reachable from the release workflow today; they are pinned because "no verdict other than
# all-published may stop a release" is the property this whole step is built on, and an
# unpinned exception to it is one refactor away from becoming real.
NO_VERSION=1 WANT_REPO1_CALLS=0 \
  run "proceeds when no release version was passed" 0 "No release version was passed" "::error"
COORDS='org.octopusden.octopus:client' UNTERMINATED=1 REPO1_CODES=404 WANT_REPO1_CALLS=1 \
  run "reads a final line with no trailing newline" 0 "the version is free" "::error"

echo "-- dry run reports, never fails ------------------------------------------"
DRY=true REPO1_CODES=200 TAG_STATE=yes RELEASE_STATE=yes \
  run "warns instead of stopping under dry-run" 0 "a real release would stop here" "::error"

echo "-- no GitHub context -----------------------------------------------------"
REPO='' REPO1_CODES=200 \
  run "still stops without a repository to ask about the tag" 1 "could not be determined"

echo "-- finish mode: a re-dispatch completes a half-published release ----------"
# The incident: the run uploaded, gave up waiting for the Portal, and skipped the tag, the
# release and GitHub Packages. Re-dispatching the same version must finish it — and every
# condition that makes finishing unsafe must keep today's stop.
# Defaults only: a scenario overrides any of them by setting it in front of the call.
env_finish() { FLOW="${FLOW:-hybrid}" REPO1_CODES="${REPO1_CODES:-200}" TAG_STATE="${TAG_STATE:-no}" RELEASE_STATE="${RELEASE_STATE:-no}" TAGS="${TAGS-v2.0.103 v2.0.104}" "$@"; }
# A short rate limit: a half-published release re-dispatched to finish must not fall back
# to a full build and an upload Central refuses because of a short rate limit.
WANT_MODE=mode=finish REPO1_CODES="429 200" WANT_REPO1_CALLS=2 env_finish \
  run "a half-published release survives a short 429 and finishes" 0 "Finishing an earlier release" "inconclusive"
WANT_MODE=mode=finish env_finish \
  run "finishes when published, untagged, unreleased and newest (hybrid)" 0 "::notice title=Finishing an earlier release::" "::error|RELEASE_PUBLISH_CLASS"
WANT_MODE=mode=finish TAGS='' env_finish \
  run "finishes the first release of a repository with no tags" 0 "Finishing an earlier release"
TAGS='v2.0.105-rc1 vnext v10' env_finish \
  run "ignores tags that are not plain numeric versions, compares 10 > 2 numerically" 1 "v10 has shipped since"
WANT_MODE=mode=finish TAGS='v2.0.106-rc1 vnext release-2.1 v2.0.104' env_finish \
  run "ignores tags that are not plain v-numeric versions" 0 "Finishing an earlier release"
WANT_MODE=mode=finish TAGS='v2.0.99 v2.0.100' env_finish \
  run "compares numerically, not as text (2.0.100 < 2.0.105)" 0 "Finishing an earlier release"
WANT_MODE=mode=finish COORDS="$TWO_COORDS" REPO1_CODES="200 200" FLOW=hybrid TAG_STATE=no RELEASE_STATE=no \
  run "finishes only after every coordinate answers present" 0 "all 2 coordinate"
FLOW=public REPO1_CODES=200 TAG_STATE=no RELEASE_STATE=no \
  run "does not finish the public flow: the built commit is not known" 1 "cannot finish it, because this is not a hybrid-flow release"
TAG_STATE=yes env_finish \
  run "does not finish when the tag already exists" 1 "cannot finish it, because part of it is already recorded"
RELEASE_STATE=yes env_finish \
  run "does not finish when the release already exists" 1 "cannot finish it, because part of it is already recorded"
TAG_STATE=yes RELEASE_STATE=yes env_finish \
  run "does not finish a version that is fully recorded" 1 "Version already released" "Finishing"
TAG_STATE=fail env_finish \
  run "does not finish when the recorded state is unknown" 1 "could not be determined" "Finishing"
LISTING_FAILED=1 env_finish \
  run "does not finish from a failed listing: what it wrote may be only part of the set" 1 \
  "cannot finish it, because the publication listing failed" "Finishing"
TAGS='v2.0.104 v2.0.106' env_finish \
  run "does not finish when a newer version has shipped (release-log order)" 1 "v2.0.106 has shipped since.*top of octopus-release-log"
TAGS='v2.1.0' env_finish \
  run "a newer minor counts as newer" 1 "v2.1.0 has shipped since"
TAGS='v3' env_finish \
  run "a newer major with fewer parts counts as newer" 1 "v3 has shipped since"
TAGS_STATE=fail env_finish \
  run "does not finish when the tags cannot be listed" 1 "tags could not be listed"
VERSION=2.0.105-hotfix COORDS=org.octopusden.octopus:client env_finish \
  run "does not finish a version it cannot order" 1 "not a plain numeric version"
GH_OUTPUT='' env_finish \
  run "does not finish when the mode cannot be handed to the workflow" 1 "no writable GITHUB_OUTPUT"
GH_OUTPUT=/nonexistent/dir/out env_finish \
  run "does not finish when the output file cannot be written" 1 "no writable GITHUB_OUTPUT"
DRY=true env_finish \
  run "dry run says it would finish, and hands over no mode" 0 "Would finish an earlier release" "::error"
REPO1_CODES="404" FLOW=hybrid TAG_STATE=no RELEASE_STATE=no \
  run "a free version is an ordinary release, not a finish" 0 "the version is free" "Finishing"
COORDS="$TWO_COORDS" REPO1_CODES="200 404" FLOW=hybrid TAG_STATE=no RELEASE_STATE=no \
  run "a partial overlap is not a finish" 0 "partially on Maven Central" "Finishing"

echo "-- a release that also routes to GitHub Packages --------------------------"
# recover-release.sh finishes Central's record only; the routed publications are a ledger it
# never touches (#259), so every stopping verdict must say so when there are any.
R=':automation:maven, :plugin:maven'
REPO1_CODES=200 TAG_STATE=no RELEASE_STATE=no ROUTED="$R" \
  run "the #189 recovery says it does not publish the routed publications" 1 "Version published but not recorded.*GitHub Packages \\(:automation:maven, :plugin:maven\\)\\. Nothing above publishes them — recover-release.sh included"
REPO1_CODES=200 TAG_STATE=yes RELEASE_STATE=yes ROUTED="$R" \
  run "so does 'already released': the package can be missing anyway" 1 "Version already released.*GitHub Packages"
REPO1_CODES=200 TAG_STATE=fail RELEASE_STATE=yes ROUTED="$R" \
  run "so does the undetermined verdict" 1 "could not be determined.*GitHub Packages"
REPO1_CODES=200 TAG_STATE=no RELEASE_STATE=no ROUTED='  ' \
  run "says nothing about GitHub Packages when nothing is routed" 1 "Version published but not recorded" "GitHub Packages"
REPO1_CODES=404 ROUTED="$R" \
  run "routing alone never stops a release, nor adds the note to a go" 0 "the version is free" "::error|GitHub Packages"

echo
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
