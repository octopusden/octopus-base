#!/usr/bin/env bash
#
# Finish mode only: which of this release's GitHub Packages publications are already there?
#
# A finishing release (central-preflight.sh) completes a run that published to Central and died
# before its later steps. Whether that run reached "Publish to GitHub Packages" depends on where
# it died, and a GitHub Packages version is immutable: publishing one that exists fails the run,
# and a red run is never registered. So the publish step runs only when this says something is
# missing.
#
# Inputs (env):
#   ROUTED_FILE        `group:artifact:version<TAB>repository URL` per line, written by
#                      list-publications.init.gradle during the preflight (required)
#   REGISTRY_OVERRIDE  https://maven.pkg.github.com/OWNER/REPO when the release names a shared
#                      registry; it replaces every declared URL, as the routing init script does
#   GITHUB_PACKAGES_USERNAME, GITHUB_PACKAGES_TOKEN
#                      the credentials the publish step uses; the registry authenticates reads
#   GITHUB_OUTPUT      receives `missing=true` or `missing=false`
#
# Exit 0 with missing=true: none is there, publish them. Exit 0 with missing=false: all are there,
# skip the publish. Exit 1: anything else — no list, an unanswered lookup, or only SOME present.
# This fails closed, unlike the preflight: reading an error as "absent" publishes into a version
# that may exist, reading it as "present" skips a publication that is missing, and both are worse
# than a red run that says which.

set -uo pipefail

ROUTED_FILE="${ROUTED_FILE:-}"
REGISTRY_OVERRIDE="${REGISTRY_OVERRIDE:-}"
fail() { echo "::error title=GitHub Packages check failed::$*"; exit 1; }

[ -n "$ROUTED_FILE" ] && [ -s "$ROUTED_FILE" ] ||
  fail "The preflight listed no publication routed to GitHub Packages at this version, so whether the earlier run published them is unknown. Nothing was published. Check the registry by hand and publish what is missing, then re-dispatch this release. Until then the version stays published and unrecorded: finish it with .github/scripts/recover-release.sh from an octopus-base checkout (Release Pipeline, 'Recovering a published, unrecorded release')."
[ -n "${GITHUB_OUTPUT:-}" ] || fail "No GITHUB_OUTPUT to report the result to."

declare -a present=() absent=()
while IFS=$'\t' read -r gav url || [ -n "$gav" ]; do
  [ -n "$gav" ] || continue
  if [[ ! "$gav" =~ ^([A-Za-z0-9_.-]+):([A-Za-z0-9_.-]+):([A-Za-z0-9_.+-]+)$ ]]; then
    fail "Unusable routed publication '$gav'."
  fi
  g="${BASH_REMATCH[1]}"; a="${BASH_REMATCH[2]}"; v="${BASH_REMATCH[3]}"
  base="${REGISTRY_OVERRIDE:-$url}"
  base="${base%/}"
  [[ "$base" =~ ^https:// ]] || fail "The registry for $gav is '$base', not an https URL; cannot check it."
  pom="$base/$(printf '%s' "$g" | tr '.' '/')/$a/$v/$a-$v.pom"
  # The credential goes through a config on stdin, not argv, so it is not in the process list.
  code="$(curl -sS -I -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 30 -K - "$pom" \
    <<<"user = \"${GITHUB_PACKAGES_USERNAME:-}:${GITHUB_PACKAGES_TOKEN:-}\"" 2>/dev/null)" || code="000"
  case "$code" in
    200|302) echo "  present  $gav"; present+=("$gav") ;;
    404)     echo "  missing  $gav"; absent+=("$gav") ;;
    *)       fail "GitHub Packages answered HTTP ${code} for $gav ($pom), so whether it is there is unknown. Nothing was published; re-run when the registry answers." ;;
  esac
done < "$ROUTED_FILE"

# A file holding only blank lines passes the -s test above and leaves both lists empty, which
# the first branch below would read as "all present" — skipping a publish that nothing checked.
if [ $(( ${#present[@]} + ${#absent[@]} )) -eq 0 ]; then
  fail "The preflight listed no publication routed to GitHub Packages at this version, so whether the earlier run published them is unknown. Nothing was published. Check the registry by hand and publish what is missing, then re-dispatch this release. Until then the version stays published and unrecorded: finish it with .github/scripts/recover-release.sh from an octopus-base checkout (Release Pipeline, 'Recovering a published, unrecorded release')."
fi

if [ "${#absent[@]}" -eq 0 ]; then
  echo "Every routed publication is already in GitHub Packages; nothing to publish."
  echo "missing=false" >> "$GITHUB_OUTPUT"
elif [ "${#present[@]}" -eq 0 ]; then
  echo "None of the routed publications is in GitHub Packages; publishing them."
  echo "missing=true" >> "$GITHUB_OUTPUT"
else
  fail "Only some routed publications are in GitHub Packages (present: ${present[*]}; missing: ${absent[*]}). Publishing all of them would fail on the ones that exist, since a version there is immutable. Publish the missing ones by hand, then re-dispatch this release. Until then the version stays published and unrecorded: finish it with .github/scripts/recover-release.sh from an octopus-base checkout (Release Pipeline, 'Recovering a published, unrecorded release')."
fi
