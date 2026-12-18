#!/usr/bin/env bash
#
# Scenario tests for .github/scripts/central-preflight-step.sh — the paths that decide
# whether the Central preflight runs at all.
#
# The consumer's Gradle wrapper is replaced by a fake `./gradlew` in a temp workspace, which
# is what makes the interesting cases reachable: a listing that exits non-zero, one that
# stalls past the timeout, one that writes nothing, and one that writes coordinates. repo1 is
# replaced by the stub curl next to this file.
#
# The property under test: none of those may fail the step. A release must run unless the
# preflight itself says the version is fully published — a listing that silently produced
# nothing must be reported, not swallowed and not fatal.
#
# Usage: bash .github/scripts/test/preflight-step-scenarios.sh   (from the repo root)

# shellcheck disable=SC2016
# The GRADLEW values below are single-quoted on purpose: they are the BODY of the fake
# wrapper, written to a file and expanded when that wrapper runs, not here. Expanding
# $OCTOPUS_COORDS_FILE at this point would write the empty string into the fixture.

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
scripts="$here/.."
[ -f "$scripts/central-preflight-step.sh" ] || { echo "central-preflight-step.sh not found"; exit 1; }

pass=0; fail=0

# run <name> <expected-rc> <must-match> [<must-not-match>]
#   GRADLEW      body of the fake wrapper; it may write "$OCTOPUS_COORDS_FILE"
#   TIMEOUT      LISTING_TIMEOUT for the run
#   REPO1_CODES, EXPECT_COORDS, EXPECT_VERSION  as for the stub curl
run() {
  local name="$1" erc="$2" want="$3" nowant="${4:-}"
  export STATE_DIR RUNNER_TEMP
  STATE_DIR="$(mktemp -d)"; RUNNER_TEMP="$(mktemp -d)"
  local ws="$STATE_DIR/workspace"; mkdir -p "$ws"
  {
    echo '#!/usr/bin/env bash'
    echo 'set -u'
    printf '%s\n' "${GRADLEW:-exit 0}"
  } > "$ws/gradlew"
  chmod +x "$ws/gradlew"

  # Unset and empty are different inputs here, and it is the UNSET one that used to exit 1
  # under `set -u`. So the assignment is OMITTED rather than emptied — `env -u VAR VAR=x`
  # would set it again, the assignment being processed after the -u.
  local -a envs=(-u BUILD_VERSION -u HELPER_DIR)
  [ "${UNSET_BUILD_VERSION:-}" = "1" ] || envs+=("BUILD_VERSION=${VERSION:-2.0.105}")
  [ "${UNSET_HELPER_DIR:-}" = "1" ] || envs+=("HELPER_DIR=${HELPER_OVERRIDE:-$scripts}")

  local out="$STATE_DIR/out.txt" rc ok=true
  ( cd "$ws" && PATH="$here/preflight:$PATH" env "${envs[@]}" \
      LISTING_TIMEOUT="${TIMEOUT:-300}" \
      DRY_RUN=false GITHUB_REPOSITORY="${REPO:-}" \
      REPO1_CODES="${REPO1_CODES:-404}" \
      EXPECT_COORDS="${EXPECT_COORDS:-org.octopusden.octopus:client}" \
      EXPECT_VERSION="${VERSION:-2.0.105}" \
      FLOW_TYPE="${FLOW:-}" TAG_STATE="${TAG_STATE:-no}" RELEASE_STATE="${RELEASE_STATE:-no}" TAGS="${TAGS:-}" \
      GITHUB_OUTPUT="$STATE_DIR/github-output" \
      bash "$scripts/central-preflight-step.sh" ) >"$out" 2>&1
  rc=$?

  [ "$rc" = "$erc" ] || { ok=false; echo "  rc=$rc expected=$erc"; }
  [ -n "$want" ] && ! grep -qE "$want" "$out" && { ok=false; echo "  missing: $want"; }
  [ -n "$nowant" ] && grep -qE "$nowant" "$out" && { ok=false; echo "  unexpected: $nowant"; }
  local mode=""; [ -f "$STATE_DIR/github-output" ] && mode="$(cat "$STATE_DIR/github-output")"
  [ "$mode" = "${WANT_MODE:-}" ] || { ok=false; echo "  GITHUB_OUTPUT='$mode' expected='${WANT_MODE:-}'"; }
  if $ok; then echo "PASS  $name"; pass=$((pass+1)); else
    echo "FAIL  $name"; fail=$((fail+1)); sed 's/^/    | /' "$out"
  fi
}

WRITES_ONE='printf "org.octopusden.octopus:client\n" > "$OCTOPUS_COORDS_FILE"'

# A missing timeout(1) made four of these pass for the wrong reason on the first run: the
# listing failed before the fake wrapper ran at all. Name it rather than let it happen again.
if command -v timeout >/dev/null 2>&1; then
  echo "timeout(1) present: the ceiling is exercised."
else
  echo "NOTE  timeout(1) is absent here, so the ceiling itself is not exercised; the stall"
  echo "      scenario below only checks that an unbounded listing still cannot fail the step."
fi

echo "-- the listing works -----------------------------------------------------"
GRADLEW="$WRITES_ONE" REPO1_CODES=404 \
  run "hands the listed coordinates to the preflight" 0 "the version is free"
GRADLEW="$WRITES_ONE" REPO1_CODES=404 \
  run "shows what would be published" 0 "Publications this release would publish"
GRADLEW="$WRITES_ONE" REPO1_CODES=200 \
  run "still stops when everything is published" 1 "already published on Maven Central"

echo "-- the listing passes the release version through -------------------------"
GRADLEW='[ "$OCTOPUS_RELEASE_VERSION" = "2.0.105" ] || { echo "wrong version: $OCTOPUS_RELEASE_VERSION"; exit 3; }
printf "org.octopusden.octopus:client\n" > "$OCTOPUS_COORDS_FILE"' \
  run "tells Gradle which version is being released" 0 "the version is free" "wrong version"
GRADLEW='case "$*" in *"list-publications.init.gradle"*) : ;; *) echo "no init script: $*"; exit 3 ;; esac
case "$1" in octopusListPublications) : ;; *) echo "not the listing task: $*"; exit 3 ;; esac
case "$*" in *-Pnexus=true*) : ;; *) echo "publications not shaped like the real upload: $*"; exit 3 ;; esac
printf "org.octopusden.octopus:client\n" > "$OCTOPUS_COORDS_FILE"' \
  run "runs the listing task with the init script and the real upload's properties" 0 "the version is free" "no init script|not shaped|not the listing task"

echo "-- the listing fails, stalls, or produces nothing -------------------------"
GRADLEW='echo "BUILD FAILED: something in the consumer build"; exit 1' \
  run "proceeds and says so when Gradle exits non-zero" 0 "Publication listing failed"
GRADLEW='echo "BUILD FAILED: something in the consumer build"; exit 1' \
  run "shows the Gradle output when there are no coordinates" 0 "something in the consumer build"
if command -v timeout >/dev/null 2>&1; then
  GRADLEW='sleep 30' TIMEOUT=2 \
    run "proceeds when the listing stalls past its timeout" 0 "Publication listing failed"
else
  GRADLEW='sleep 1; printf "org.octopusden.octopus:client\n" > "$OCTOPUS_COORDS_FILE"' \
    run "runs the listing unbounded, and says so, without timeout(1)" 0 "listing is unbounded"
fi
GRADLEW='exit 0' \
  run "proceeds when the listing writes nothing at all" 0 "preflight skipped"
GRADLEW='printf "" > "$OCTOPUS_COORDS_FILE"' \
  run "proceeds when the listing writes an empty file" 0 "preflight skipped"

echo "-- an incomplete helper checkout ------------------------------------------"
HELPER_OVERRIDE="$(mktemp -d)" GRADLEW="$WRITES_ONE" \
  run "proceeds when the helper directory is missing its scripts" 0 "preflight skipped" "::error"

echo "-- inputs the caller always sets, and must not stop a release anyway ------"
# Neither is reachable from the workflow — HELPER_DIR is a literal there and BUILD_VERSION is
# a job-level env, so it is set-but-possibly-empty. That was equally true of the
# `BUILD_VERSION:?` that came out of central-preflight.sh, and it came out because "only the
# preflight's verdict may stop a release" is worth being literally true.
UNSET_HELPER_DIR=1 GRADLEW="$WRITES_ONE" WANT_REPO1_CALLS=0 \
  run "proceeds when no helper directory is passed" 0 "No helper directory was passed" "::error"
UNSET_BUILD_VERSION=1 GRADLEW="$WRITES_ONE" WANT_REPO1_CALLS=0 \
  run "proceeds when BUILD_VERSION is not even set" 0 "preflight skipped" "::error"

echo "-- a publication at another version is surfaced before the build ---------"
# The mixed case is the silent one: the coordinate file is non-empty, so the listing log is
# not printed, and without this the operator learns about it only after the build.
MIXED='printf "org.octopusden.octopus:client\n" > "$OCTOPUS_COORDS_FILE"
echo "skipping org.octopusden.octopus:legacy:unspecified - not the version being released (2.0.105)"'
GRADLEW="$MIXED" REPO1_CODES=404 \
  run "warns that a publication carries another version" 0 "::warning title=Publication at another version::"
GRADLEW="$MIXED" REPO1_CODES=404 \
  run "names the skipped publication, not just the count" 0 "org.octopusden.octopus:legacy:unspecified"
GRADLEW="$MIXED" REPO1_CODES=404 \
  run "a foreign version is a warning, never a stop" 0 "the version is free" "::error"
GRADLEW="$WRITES_ONE" REPO1_CODES=404 \
  run "says nothing about other versions when there are none" 0 "" "Publication at another version"

echo "-- a publication routed to GitHub Packages is named, not hidden -----------"
ROUTED='printf "org.octopusden.octopus:client\n" > "$OCTOPUS_COORDS_FILE"
echo "skipping org.octopusden.octopus:client-fat:2.0.105 - routed to GitHub Packages, not Central"'
GRADLEW="$ROUTED" REPO1_CODES=404 \
  run "names a publication left out as routed" 0 "^  skipping org.octopusden.octopus:client-fat:2.0.105 - routed" "::warning title=Publication at another version"
GRADLEW="$ROUTED" REPO1_CODES=404 \
  run "routing is information, never a warning or a stop" 0 "the version is free" "::warning|::error"
GRADLEW="$WRITES_ONE" REPO1_CODES=404 \
  run "says nothing about routing when nothing is routed" 0 "" "Left out as routed"

echo "-- a routing entry the routing step rejects is a warning -----------------"
REJECTED='printf "org.octopusden.octopus:client\n" > "$OCTOPUS_COORDS_FILE"
echo "listing every publication: github-packages-publications has :bootJvaa, which the routing step rejects - Validate publication routing fails on it after this check"'
GRADLEW="$REJECTED" REPO1_CODES=404 \
  run "warns that the routing list was not applied" 0 "::warning title=Routing list not applied::"
GRADLEW="$REJECTED" REPO1_CODES=404 \
  run "names the rejected entry" 0 "^  listing every publication: .*:bootJvaa" "Left out as routed"
GRADLEW="$REJECTED" REPO1_CODES=404 \
  run "an unapplied routing list never stops the release by itself" 0 "the version is free" "::error"
GRADLEW="$ROUTED" REPO1_CODES=404 \
  run "a routing list that applies raises no routing warning" 0 "" "Routing list not applied"

echo "-- finish mode reaches the workflow ---------------------------------------"
# The decision is central-preflight.sh's; what this step owes it is the plumbing — the flow
# type in and the step's output file through.
WANT_MODE=mode=finish REPO=octopusden/x FLOW=hybrid GRADLEW="$WRITES_ONE" REPO1_CODES=200 \
  run "hands finish mode to the workflow" 0 "Finishing an earlier release" "::error"
REPO=octopusden/x FLOW=public GRADLEW="$WRITES_ONE" REPO1_CODES=200 \
  run "the flow type reaches the decision" 1 "not a hybrid-flow release"
# A listing that wrote part of the set and then failed is enough to warn about what it found,
# never enough to skip the upload on: a publication it never reached could be missing.
REPO=octopusden/x FLOW=hybrid GRADLEW="$WRITES_ONE
echo 'BUILD FAILED after the listing'; exit 1" REPO1_CODES=200 \
  run "does not finish from a listing that failed after writing" 1 "cannot finish it, because the publication listing failed" "Finishing an earlier release"

echo "-- finish mode skips every step that builds or uploads -------------------"
# No canary reaches finish mode (a dry run never sets it), so the step conditions are pinned
# against the workflow file: a step that forgets the guard uploads a version Central already
# holds, or rebuilds and re-pushes an image, on exactly the run meant to avoid both.
wf="$here/../../workflows/common-java-gradle-release.yml"
step_if() { # <step name> -> its `if:` line
  awk -v n="      - name: $1" '$0 == n { f = 1; next } f && /^      - name:/ { exit } f && /^        if:/ { print; exit }' "$wf"
}
check_if() { # <step name> <must-match ERE> <label>
  local line; line="$(step_if "$1")"
  if [ -n "$line" ] && grep -qE -- "$2" <<<"$line"; then echo "PASS  $3"; pass=$((pass+1)); else
    echo "FAIL  $3"; fail=$((fail+1)); echo "    | ${line:-<no if: found for step '$1'>}"; fi
}
for st in "Gradle build" "Gradle build docker image" "Log in to Docker Registry" "Push to docker registry" \
          "Guard against publishing fat jars to Maven Central" "Check Central checksum files" \
          "Prepare staging-profile init script" "Publish to Sonatype Nexus" "Publish deployment via Central Portal"; do
  check_if "$st" "steps\.preflight\.outputs\.mode != 'finish'" "finish mode skips: $st"
done
check_if "Check Central serves every file before finishing" "steps\.preflight\.outputs\.mode == 'finish'" "the Central file check runs in finish mode"
check_if "Check GitHub Packages before finishing" "steps\.preflight\.outputs\.mode == 'finish'" "the presence check runs in finish mode"
check_if "Publish to GitHub Packages" "mode != 'finish'\) \|\| steps\.ghp-presence\.outputs\.missing == 'true'" "finish mode publishes to GitHub Packages only what is missing"
check_if "Check GitHub Packages before finishing" "!inputs.dry-run .* !inputs.publish-to-nexus" "check Packages-only releases before publishing"
check_if "Diagnose GitHub Packages failure" "failure\\(\\) && steps.publish-packages.outcome == 'failure'" "diagnose only failed Packages uploads"
check_if "Check GitHub Packages after verified Portal resume" "inputs.resume-deployment-id != ''" "inspect Packages on Portal resume"
check_if "Publish to GitHub Packages" "inputs.resume-deployment-id == ''.*resumed-packages.outputs.missing == 'true'" "resume publishes only absent packages"
# Order matters as much as the conditions: a presence check placed after the publish leaves its
# output empty when the publish is evaluated, so the routed publications would be skipped in a
# green run. The preflight has to come before both for the same reason.
pos() { grep -nxF "      - name: $1" "$wf" | head -1 | cut -d: -f1; }
p_pre="$(pos 'Preflight — is this version already on Maven Central?')"
p_cen="$(pos 'Check Central serves every file before finishing')"
p_chk="$(pos 'Check GitHub Packages before finishing')"; p_pub="$(pos 'Publish to GitHub Packages')"
if [ -n "$p_pre" ] && [ -n "$p_cen" ] && [ -n "$p_chk" ] && [ -n "$p_pub" ] &&
   [ "$p_pre" -lt "$p_cen" ] && [ "$p_cen" -lt "$p_chk" ] && [ "$p_chk" -lt "$p_pub" ]; then
  echo "PASS  preflight, the Central file check, the presence check, then the GitHub Packages publish"; pass=$((pass+1)); else
  echo "FAIL  preflight, the Central file check, the presence check, then the GitHub Packages publish (lines: ${p_pre:-?} ${p_cen:-?} ${p_chk:-?} ${p_pub:-?})"; fail=$((fail+1)); fi
# The Central file check has to come before anything a finishing run writes: the GitHub Packages
# publish is the first such step, and the tag job runs after this whole job.
p_rt="$(pos 'Validate publication routing')"
if [ -n "$p_cen" ] && [ -n "$p_rt" ] && [ "$p_cen" -lt "$p_rt" ]; then
  echo "PASS  the Central file check runs before the routing is even validated"; pass=$((pass+1)); else
  echo "FAIL  the Central file check runs before the routing is even validated (lines: ${p_cen:-?} ${p_rt:-?})"; fail=$((fail+1)); fi

# The routed list must be taken with the publish step's environment: a build may shape its routed
# publication on OCTOPUS_GITHUB_PACKAGES_URL, and signing adds the .asc files. So every variable
# the publish step sets must reach the listing with the same value.
step_body() { awk -v n="      - name: $1" '$0 == n { f = 1; print; next } f && /^      - name:/ { exit } f { print }' "$wf"; }
step_body 'Check GitHub Packages before finishing' > "${TMPDIR:-/tmp}/ghp-check.$$"
step_body 'Publish to GitHub Packages' > "${TMPDIR:-/tmp}/ghp-pub.$$"
for var in OCTOPUS_GITHUB_PACKAGES_PUBLICATIONS OCTOPUS_GITHUB_PACKAGES_URL GITHUB_PACKAGES_USERNAME \
           GITHUB_PACKAGES_TOKEN SIGNING_KEY SIGNING_PASSPHRASE; do
  want_line="$(grep -E "^          $var:" "${TMPDIR:-/tmp}/ghp-pub.$$")"
  if [ -n "$want_line" ] && grep -qxF -- "$want_line" "${TMPDIR:-/tmp}/ghp-check.$$"; then
    echo "PASS  the routed listing gets the publish step's $var"; pass=$((pass+1)); else
    echo "FAIL  the routed listing gets the publish step's $var"; fail=$((fail+1)); fi
done
grep -q 'scripts/check-packages.sh' "${TMPDIR:-/tmp}/ghp-check.$$" || exit 1
cat "$here/../check-packages.sh" >> "${TMPDIR:-/tmp}/ghp-check.$$"
for want in 'export-signing-env.sh' 'publication-routing.init.gradle' 'list-routed-files.init.gradle' 'gradlew octopusListRoutedFiles'; do
  if grep -qF -- "$want" "${TMPDIR:-/tmp}/ghp-check.$$"; then echo "PASS  the routed listing uses $want"; pass=$((pass+1)); else
    echo "FAIL  the routed listing uses $want"; fail=$((fail+1)); fi
done
if ! grep -q 'Pnexus' "${TMPDIR:-/tmp}/ghp-check.$$"; then echo "PASS  the routed listing runs without -Pnexus, as the publish does"; pass=$((pass+1)); else
  echo "FAIL  the routed listing runs without -Pnexus, as the publish does"; fail=$((fail+1)); fi
rm -f "${TMPDIR:-/tmp}/ghp-check.$$" "${TMPDIR:-/tmp}/ghp-pub.$$"
if grep -qE '^        id: preflight$' "$wf"; then echo "PASS  the preflight step has the id the conditions read"; pass=$((pass+1)); else
  echo "FAIL  the preflight step has the id the conditions read"; fail=$((fail+1)); fi

echo
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
