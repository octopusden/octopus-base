#!/usr/bin/env bash
#
# Finish mode only: does Maven Central serve EVERY file of this version, not just its poms?
#
# The preflight switches a re-dispatch to finish mode when each coordinate's pom is on repo1.
# Central copies a version directory file by file, so a pom proves nothing about the jar, the
# sources, the javadoc, the Gradle module or the signatures. A finishing release skips the
# Portal step that would otherwise wait for them, so it waits here instead: tagging and
# registering a version whose jar Central does not serve yet would hand consumers a release
# they cannot resolve. The file set per coordinate is portal-publish.sh's (repo1-files.sh).
#
# Inputs (env):
#   COORDS_FILE    `group:artifact` per line, the preflight's listing (required)
#   BUILD_VERSION  the version being finished (required)
#   RUNNER_TEMP    scratch directory (default /tmp)
#   REPO1          repository base URL (default repo1; overridable for the tests)
#   RETRY_DELAY    seconds before the first retry when repo1 does not answer (default 10; for the tests)
#
# Exit 0: every expected file is served. Exit 1: anything else, and nothing has been done yet —
# this runs before the tag, the release and any GitHub Packages publish.

set -uo pipefail

: "${BUILD_VERSION:?BUILD_VERSION is required}"
COORDS_FILE="${COORDS_FILE:-}"
# shellcheck disable=SC2034  # read by repo1-files.sh
TMP="${RUNNER_TEMP:-/tmp}"
REPO1="${REPO1:-https://repo1.maven.org/maven2}"
RECOVER="Until then the version stays published and unrecorded; .github/scripts/recover-release.sh from an octopus-base checkout finishes it by hand (Release Pipeline, 'Recovering a published, unrecorded release')."

declare -a MAVEN_COORDS=()
if [ -n "$COORDS_FILE" ] && [ -f "$COORDS_FILE" ]; then
  while IFS= read -r ga || [ -n "$ga" ]; do
    ga="${ga//$'\r'/}"
    [ -n "$ga" ] || continue
    MAVEN_COORDS+=("$ga:$BUILD_VERSION")
  done < "$COORDS_FILE"
fi
if [ "${#MAVEN_COORDS[@]}" -eq 0 ]; then
  echo "::error title=Central files not checked::No coordinate of ${BUILD_VERSION} was listed, so whether Central serves its files is unknown. Nothing was done. ${RECOVER}"
  exit 1
fi

# Sourced from beside this script; the callers fetch the whole scripts directory.
# shellcheck source=/dev/null
. "$(dirname "${BASH_SOURCE[0]}")/repo1-files.sh"

# The preflight that chose finish mode rides out a short 429 (central-preflight.sh); without the
# same here, the run would get past it only to fail on the next request. So no answer is asked
# again, twice at most, after Retry-After when repo1 gives one (capped at 30s) or a doubling
# delay — at most about a minute. A missing file is not retried: waiting is the re-dispatch's job.
delay="${RETRY_DELAY:-10}"
for attempt in 1 2 3; do
  if repo1_serves_all; then
    echo "Maven Central serves all ${REPO1_CHECKED} expected file(s) of ${BUILD_VERSION}."
    exit 0
  fi
  [ -n "$REPO1_UNANSWERED" ] && [ "$attempt" -lt 3 ] || break
  wait_s="$delay"
  if [ -n "$REPO1_RETRY_AFTER" ]; then wait_s="$REPO1_RETRY_AFTER"; [ "$wait_s" -le 30 ] || wait_s=30; fi
  echo "  repo1 did not answer for ${REPO1_UNANSWERED}; asking again in ${wait_s}s"
  sleep "$wait_s"
  delay=$(( delay * 2 ))
done
if [ -n "$REPO1_UNKNOWN" ]; then
  # Waiting would not help: no file set is known for this packaging, so no amount of time
  # makes this check pass.
  echo "::error title=Central files cannot be checked::${REPO1_UNKNOWN} has no known set of files, so whether Central serves all of ${BUILD_VERSION} cannot be decided here and this run will not finish the release. Nothing was done. Check the files on repo1 by hand. ${RECOVER}"
  exit 1
fi
if [ -n "$REPO1_UNANSWERED" ]; then
  # Not evidence that a file is missing: a 429 is Central limiting this runner (octopus-base#273).
  echo "::error title=Maven Central did not answer::Maven Central did not answer for ${REPO1_UNANSWERED}, so whether it serves every file of ${BUILD_VERSION} is unknown. If that is HTTP 429, Central is rate-limiting this runner. Nothing was done. Re-dispatch the same version later; it finishes once Central answers."
  exit 1
fi
echo "::error title=Central does not serve every file yet::Maven Central does not serve ${REPO1_MISSING:-every expected file} of ${BUILD_VERSION} yet. Central copies a version file by file, and a finishing release must not tag and register one that cannot be resolved. Nothing was done. Re-dispatch the same version once repo1 serves every file; it finishes then."
exit 1
