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
#   ROUTED_FILE        `group:artifact:version<TAB>repository URL<TAB>file file ...` per routed
#                      publication, written by list-routed-files.init.gradle with the publish
#                      step's environment, so the URL is already the shared registry when one is
#                      named; `!<TAB>name` marks a publication whose files could not be read (required)
#   GITHUB_PACKAGES_USERNAME, GITHUB_PACKAGES_TOKEN
#                      the credentials the publish step uses; the registry authenticates reads
#   GITHUB_OUTPUT      receives `missing=true` or `missing=false`
#
# A publication counts as there only when EVERY file Gradle would upload for it is: Gradle's
# Maven publisher writes the main artifact, the pom and then the rest one by one, so a publish
# that died part-way leaves a pom without, say, the classified boot jar after it.
# Checksums (.md5, .sha*) and maven-metadata.xml are not asked about. A publish that died right
# after its last file, before that file's checksums, therefore reads as complete: every file a
# consumer resolves is there, which is what this check is for.
#
# Exit 0 with missing=true: no file of any publication is there, publish them. Exit 0 with
# missing=false: all files of all of them are there, skip the publish. Exit 1: anything else — no
# list, an unreadable publication, an unanswered lookup, or only SOME files present.
# This fails closed, unlike the preflight: reading an error as "absent" publishes into a version
# that may exist, reading it as "present" skips a publication that is missing, and both are worse
# than a red run that says which.

set -uo pipefail

ROUTED_FILE="${ROUTED_FILE:-}"
RECOVER="Until then the version stays published and unrecorded: finish it with .github/scripts/recover-release.sh from an octopus-base checkout (Release Pipeline, 'Recovering a published, unrecorded release')."
fail() { echo "::error title=GitHub Packages check failed::$*"; exit 1; }
NO_LIST="The routed publications of this version could not be listed, so whether the earlier run published them is unknown. Nothing was published. Check the registry by hand and publish what is missing, then re-dispatch this release. ${RECOVER}"

[ -n "$ROUTED_FILE" ] && [ -s "$ROUTED_FILE" ] || fail "$NO_LIST"
[ -n "${GITHUB_OUTPUT:-}" ] || fail "No GITHUB_OUTPUT to report the result to."

# http_head <url> -> HTTP code. The credential goes through a config on stdin, not argv, so it
# is not in the process list.
http_head() {
  curl -sS -I -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 30 -K - "$1" \
    <<<"user = \"${GITHUB_PACKAGES_USERNAME:-}:${GITHUB_PACKAGES_TOKEN:-}\"" 2>/dev/null
}

declare -a present=() absent=() partial=()
while IFS=$'\t' read -r gav url files || [ -n "$gav" ]; do
  [ -n "$gav" ] || continue
  [ "$gav" != "!" ] || fail "The files of routed publication '${url}' could not be read (see the listing above), so whether it is complete in GitHub Packages is unknown. Nothing was published. ${RECOVER}"
  if [[ ! "$gav" =~ ^([A-Za-z0-9_.-]+):([A-Za-z0-9_.-]+):([A-Za-z0-9_.+-]+)$ ]]; then
    fail "Unusable routed publication '$gav'."
  fi
  g="${BASH_REMATCH[1]}"; a="${BASH_REMATCH[2]}"; v="${BASH_REMATCH[3]}"
  base="${url%/}"
  [[ "$base" =~ ^https:// ]] || fail "The registry for $gav is '$base', not an https URL; cannot check it."
  read -r -a names <<<"$files"
  [ "${#names[@]}" -gt 0 ] || fail "No file is listed for $gav, so whether it is complete is unknown. Nothing was published. ${RECOVER}"
  dir="$base/$(printf '%s' "$g" | tr '.' '/')/$a/$v"
  have=0; miss=""
  for n in "${names[@]}"; do
    [[ "$n" =~ ^[A-Za-z0-9_.+-]+$ ]] || fail "Unusable file name '$n' for $gav."
    code="$(http_head "$dir/$n")" || code="000"
    case "$code" in
      200|302) have=$((have+1)) ;;
      404)     miss="${miss:+$miss, }$n" ;;
      *)       fail "GitHub Packages answered HTTP ${code} for $dir/$n, so whether $gav is there is unknown. Nothing was published; re-run when the registry answers." ;;
    esac
  done
  if [ -z "$miss" ]; then
    echo "  present  $gav (all ${have} file(s))"; present+=("$gav")
  elif [ "$have" -eq 0 ]; then
    echo "  missing  $gav"; absent+=("$gav")
  else
    echo "  partial  $gav (missing: $miss)"; partial+=("$gav (missing: $miss)")
  fi
done < "$ROUTED_FILE"

# A file holding only blank lines passes the -s test above and leaves every list empty, which
# the first branch below would read as "all present" — skipping a publish that nothing checked.
[ $(( ${#present[@]} + ${#absent[@]} + ${#partial[@]} )) -gt 0 ] || fail "$NO_LIST"

if [ "${#partial[@]}" -gt 0 ]; then
  fail "Only part of a routed publication is in GitHub Packages: ${partial[*]}. A publish that died part-way leaves exactly this, and publishing again would fail on the files that exist, since a version there is immutable. Delete that package version (or upload the missing files by hand), then re-dispatch this release. ${RECOVER}"
elif [ "${#absent[@]}" -eq 0 ]; then
  echo "Every routed publication is completely in GitHub Packages; nothing to publish."
  echo "missing=false" >> "$GITHUB_OUTPUT"
elif [ "${#present[@]}" -eq 0 ]; then
  echo "None of the routed publications is in GitHub Packages; publishing them."
  echo "missing=true" >> "$GITHUB_OUTPUT"
else
  fail "Only some routed publications are in GitHub Packages (present: ${present[*]}; missing: ${absent[*]}). Publishing all of them would fail on the ones that exist, since a version there is immutable. Publish the missing ones by hand, then re-dispatch this release. ${RECOVER}"
fi
