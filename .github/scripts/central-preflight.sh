#!/usr/bin/env bash
#
# Preflight: refuse to start a release whose version is ALREADY on Maven Central.
#
# Without this, a release builds, signs, stages and uploads every artifact before
# Sonatype rejects the batch at `closeSonatypeStagingRepository` with
#
#   Deployment reached an unexpected status: Failed
#     - Component with package url: 'pkg:maven/<group>/<artifact>@<version>' already exists
#
# i.e. a full build spent to learn something one HTTP request answers up front, reported
# with a message that names neither the situation nor the remedy (octopus-base#195).
#
# Inputs (env):
#   BUILD_VERSION      version this release would publish (required)
#   COORDS_FILE        file listing the publications this release would upload, one
#                      `group:artifact` per line, as produced by the coordinate listing in
#                      the release workflow, which already filters to the release version
#                      and deduplicates (required; may be absent or empty — see below)
#   DRY_RUN            "true" => never fail, report only
#   GITHUB_REPOSITORY  owner/repo, for the "is it recorded on our side" lookup (optional)
#   GH_TOKEN           token for that lookup (optional)
#   PREFLIGHT_BUDGET   seconds the whole repo1 sweep may take, retries included (default 90)
#   PREFLIGHT_RETRY_DELAY
#                      seconds before the first retry of a 429 or 5xx; doubled for the second
#                      (default 5; set by the tests only)
#   OCTOPUS_GITHUB_PACKAGES_PUBLICATIONS
#                      publications this release routes to GitHub Packages (optional); only
#                      named in a stop, because recover-release.sh does not publish them
#   FLOW_TYPE          the release workflow's flow-type; only "hybrid" can finish (below)
#   GITHUB_OUTPUT      where `mode=finish` is written (the step's output file)
#   LISTING_FAILED     "1" when the coordinate listing failed or timed out: what it wrote
#                      may be only part of the set, so finish mode is refused (below)
#
# Exit 0 = start the release, 1 = do not. Exit 0 with `mode=finish` written to GITHUB_OUTPUT =
# start it in finish mode: an earlier run of THIS version published to Central and died before
# tagging, and this run completes it (GitHub Packages, tag, release) without uploading again.
#
# WHY THIS IS FAIL-OPEN, unlike the taggability check in the same job. That check
# refuses a release it cannot verify, because failing early costs a build while failing
# late leaves a published, immutable, untagged version. Here the asymmetry runs the
# other way: this step only ever SAVES a build that would have failed anyway, so an
# unreachable repo1, an unlistable publication set or an unreadable tag must never
# block a release that would have succeeded. Anything inconclusive warns and proceeds,
# leaving the release exactly as it behaves today.
#
# Consequently only ONE verdict stops the release: every coordinate the upload would
# send is already on Central. That is not a heuristic — the upload sends exactly these
# coordinates, and Central refuses a coordinate that exists, so the close step provably
# cannot succeed. A PARTIAL overlap does NOT stop it: over-reporting by the listing
# (a publication shaped out of the real upload) could otherwise block a release whose
# actual coordinates are free.

set -uo pipefail

# Fail open even here. An empty version means nothing can be checked, and the release
# workflow guards it for both flows long before this point — but "the only verdict that may
# stop a release is that every coordinate is published" is worth being literally true rather
# than nearly true, so a broken invocation warns and gets out of the way.
if [ -z "${BUILD_VERSION:-}" ]; then
  echo "::warning title=Central preflight skipped::No release version was passed to the preflight, so there is nothing to ask Central about. Continuing."
  exit 0
fi
COORDS_FILE="${COORDS_FILE:-}"
DRY_RUN="${DRY_RUN:-false}"
GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-}"

# Sourced from beside this script; the callers fetch the whole scripts directory.
# shellcheck source=/dev/null
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/repo1-coordinate.sh"
PREFLIGHT_BUDGET="${PREFLIGHT_BUDGET:-90}"
PREFLIGHT_RETRY_DELAY="${PREFLIGHT_RETRY_DELAY:-5}"
# The request itself — HEAD, short ceilings, and why — lives in repo1-coordinate.sh, sourced
# above. PREFLIGHT_BUDGET bounds the sweep as a whole, so a partial outage cannot turn a cheap
# question into a long one.

# Report the verdict and leave. In dry-run every stop degrades to a warning: a dry run
# publishes nothing, and this is the only run type in which the logic gets exercised
# outside a real release.
stop() { # <title> <message>
  if [ "$DRY_RUN" = "true" ]; then
    echo "::warning title=$1::$2 (dry run — a real release would stop here.)"
    exit 0
  fi
  echo "RELEASE_PUBLISH_CLASS=deterministic"
  echo "RELEASE_PUBLISH_RETRYABLE=false"
  echo "::error title=$1::$2"
  exit 1
}

if [ -z "$COORDS_FILE" ] || [ ! -s "$COORDS_FILE" ]; then
  echo "::warning title=Central preflight skipped::No publication at $BUILD_VERSION was listed — either the listing failed, or this build declares none at that version. Either way there is nothing to ask Central about. Continuing — a version that is already there will be rejected at the close step, as it was before this check existed."
  exit 0
fi

# The pattern is strict on purpose: these values are interpolated into a URL, so a
# coordinate carrying anything but the characters a Maven group or artifact id may hold —
# a version still attached, a path traversal, a shell metacharacter — is refused rather
# than sent. The listing is expected to be already filtered to the release version and
# deduplicated, so neither is redone here.
declare -a COORDS=()
# `|| [ -n "$line" ]` so a final line with no trailing newline is still read. The producer
# always terminates its lines, so this is insurance — but it insures in the direction that
# matters: silently dropping one FREE coordinate would turn a partial overlap into "every
# coordinate is published" and stop a release that would have run.
while IFS= read -r line || [ -n "$line" ]; do
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  [ -n "$line" ] || continue
  if [[ ! "$line" =~ ^[A-Za-z0-9_.-]+:[A-Za-z0-9_.-]+$ ]]; then
    echo "::warning title=Unusable publication coordinate::Ignoring '$line'."
    continue
  fi
  COORDS+=("$line")
done < "$COORDS_FILE"

if [ "${#COORDS[@]}" -eq 0 ]; then
  echo "::warning title=Central preflight skipped::None of the listed coordinates was usable, so there is nothing to ask Central about. Continuing."
  exit 0
fi

echo "::group::Asking Maven Central about $BUILD_VERSION (${#COORDS[@]} coordinate(s))"
declare -a PRESENT=() ABSENT=() UNKNOWN=()
sweep_start=$SECONDS
budget_spent=false
for i in "${!COORDS[@]}"; do
  ga="${COORDS[$i]}"
  # Out of budget: every coordinate left is recorded as unanswered rather than asked about.
  # That lands in the inconclusive branch below, which lets the release run — the same
  # outcome as any other unanswered question, reached without spending more time.
  if (( SECONDS - sweep_start >= PREFLIGHT_BUDGET )); then
    budget_spent=true
    echo "  skipped  ${COORDS[*]:$i} (the ${PREFLIGHT_BUDGET}s budget for this check is spent)"
    UNKNOWN+=("${COORDS[@]:$i}")
    break
  fi
  # The probe is shared with the #189 reconciler; only the verdict below is ours. See
  # repo1-coordinate.sh for why the split falls there.
  #
  # A 429 or a 5xx is asked again, twice at most and only while the budget lasts: the answer
  # decides between a normal release and finishing a half-published one, and for the latter a
  # short rate limit used to mean a full build and an upload Central refuses (octopus-base#273).
  # A dropped connection (000) is not retried — it already cost up to the probe's timeout.
  state="$(repo1_coordinate_state "$ga" "$BUILD_VERSION" "$(( PREFLIGHT_BUDGET - (SECONDS - sweep_start) ))")"
  delay="$PREFLIGHT_RETRY_DELAY"
  for _ in 1 2; do
    case "$state" in "unknown 429"|"unknown 5"??) : ;; *) break ;; esac
    (( SECONDS - sweep_start + delay < PREFLIGHT_BUDGET )) || break
    echo "  retry    $ga in ${delay}s (repo1 answered HTTP ${state#unknown })"
    sleep "$delay"
    state="$(repo1_coordinate_state "$ga" "$BUILD_VERSION" "$(( PREFLIGHT_BUDGET - (SECONDS - sweep_start) ))")"
    delay=$(( delay * 2 ))
  done
  case "$state" in
    present) echo "  PRESENT  $ga"; PRESENT+=("$ga") ;;
    absent)  echo "  free     $ga"; ABSENT+=("$ga") ;;
    # Anything else answers nothing: a 5xx, a rate limit, a proxy error or an empty
    # body from a dropped connection all look alike here, and none of them is
    # evidence that the version is free.
    # One unanswered coordinate already fixes the verdict as inconclusive — the branch below
    # is checked before any other — so every further request is provably wasted. In an outage
    # that is the difference between one timeout and one per publication.
    *)   echo "  unknown  $ga (repo1 did not answer: HTTP ${state#unknown })"; UNKNOWN+=("$ga (HTTP ${state#unknown })")
         if [ $((i + 1)) -lt "${#COORDS[@]}" ]; then
           echo "  skipped  ${COORDS[*]:$((i + 1))} (the verdict is already inconclusive)"
           UNKNOWN+=("${COORDS[@]:$((i + 1))}")
         fi
         break ;;
  esac
done
echo "::endgroup::"

if [ "${#UNKNOWN[@]}" -gt 0 ]; then
  reason="did not answer"
  [ "$budget_spent" = true ] && reason="did not answer within this check's ${PREFLIGHT_BUDGET}s budget"
  echo "::warning title=Central preflight inconclusive::Maven Central ${reason} for ${#UNKNOWN[@]} of ${#COORDS[@]} coordinate(s) (${UNKNOWN[*]}), so whether $BUILD_VERSION is already published is unknown. Continuing rather than blocking a release that may be perfectly valid."
  exit 0
fi

if [ "${#PRESENT[@]}" -eq 0 ]; then
  echo "Maven Central holds none of the ${#COORDS[@]} coordinate(s) at $BUILD_VERSION — the version is free."
  exit 0
fi

if [ "${#ABSENT[@]}" -gt 0 ]; then
  # Neither a clean re-release nor a normal one. Report and proceed: the coordinates the
  # upload will actually send may all be free, and this step must not be the reason a
  # workable release does not run. If a sent coordinate is among the present ones, the
  # close step fails exactly as it did before this check existed.
  echo "::warning title=Version partially on Maven Central::${#PRESENT[@]} of ${#COORDS[@]} coordinate(s) at $BUILD_VERSION are already published (${PRESENT[*]}), the rest are free (${ABSENT[*]}). Central versions are immutable, so the published ones cannot be replaced. Continuing, because a partial overlap does not prove this release cannot publish — but if it fails at the close step with 'already exists', this is why. A version published without a tag or release-log entry is octopus-base#189."
  exit 0
fi

# Every coordinate is on Central: the upload cannot succeed. Which situation this is
# depends on whether OUR side recorded that release — and that distinction is the whole
# difference between "release the next version" and "run the recovery" (#195 vs #189).
tag="v$BUILD_VERSION"
recorded="unknown"
neither_recorded=false
if [ -n "$GITHUB_REPOSITORY" ] && command -v gh >/dev/null 2>&1; then
  # Fail-closed reading, fail-open effect: only a confirmed 404 counts as "absent", and
  # anything else leaves `recorded` at unknown, which only softens the wording.
  ref_rc=0; ref_out="$(gh api "repos/${GITHUB_REPOSITORY}/git/ref/tags/${tag}" 2>&1)" || ref_rc=$?
  rel_rc=0; rel_out="$(gh api "repos/${GITHUB_REPOSITORY}/releases/tags/${tag}" 2>&1)" || rel_rc=$?
  is404() { grep -qE 'HTTP 404|"status": ?"404"|Not Found' <<<"$1"; }
  if [ "$ref_rc" -eq 0 ] && [ "$rel_rc" -eq 0 ]; then
    recorded="yes"
  elif { [ "$ref_rc" -eq 0 ] || is404 "$ref_out"; } && { [ "$rel_rc" -eq 0 ] || is404 "$rel_out"; }; then
    # At least one is a confirmed absence, and neither lookup failed for another reason.
    recorded="no"
    [ "$ref_rc" -eq 0 ] && echo "Tag ${tag} exists; the GitHub release does not."
    [ "$rel_rc" -eq 0 ] && echo "GitHub release ${tag} exists; the tag does not."
    [ "$ref_rc" -ne 0 ] && [ "$rel_rc" -ne 0 ] && neither_recorded=true
  else
    printf '%s\n%s\n' "$ref_out" "$rel_out" >&2
    echo "::warning title=Recorded-state lookup failed::Could not determine whether ${tag} is recorded on our side; reporting the Central finding alone."
  fi
fi

# The reconciler takes its coordinates as ONE comma-separated argument, so build them that way
# rather than printing the array space-separated: an operator copying the line below during an
# incident would otherwise get "usage" for every multi-module component.
present_csv="$(IFS=,; printf '%s' "${PRESENT[*]}")"

# Every recovery below is about Central and our record of it. A repository that also routes
# publications to GitHub Packages has a third ledger none of them covers: a run that died after
# Central and before its GitHub Packages step left those versions missing, and recover-release.sh
# publishes nothing (octopus-base#259). components-registry-automation 3.2.6 was lost that way
# while the release itself looked complete — so this is said in every branch, "released" included.
# Newlines are dropped: the text ends up inside a one-line workflow command.
routed_note=""
routed_pubs="$(printf '%s' "${OCTOPUS_GITHUB_PACKAGES_PUBLICATIONS:-}" | tr -d '\r\n')"
routed_pubs="${routed_pubs#"${routed_pubs%%[![:space:]]*}"}"
routed_pubs="${routed_pubs%"${routed_pubs##*[![:space:]]}"}"
if [ -n "$routed_pubs" ]; then
  routed_note=" This release also routes publications to GitHub Packages (${routed_pubs}). Nothing above publishes them — recover-release.sh included — so also check that ${BUILD_VERSION} is in that registry: a run that died between Central and its GitHub Packages step left them missing (octopus-base#259)."
fi

# ---------------------------------------------------------------------------------------------
# Finish mode. The commonest way to reach "published but not recorded" is a run that uploaded,
# then gave up waiting for the Central Portal and skipped everything after it: GitHub Packages,
# the tag, the release and so the registration. Central completes the deployment on its own.
# Re-dispatching that version then used to stop here and send the operator to recover-release.sh;
# when every condition below holds, it finishes the release instead. Each condition closes a way
# in which finishing would do harm, and any doubt keeps the stop, which is today's behaviour:
#
# - hybrid flow only. Its checkout is pinned by commit-hash, which a re-dispatch of the same
#   version carries again, so the tag lands on the commit that was built. The public flow
#   re-resolves the branch, which may have moved since.
# - neither the tag nor the release exists. That is what a run which died before its tagging job
#   leaves. Only one of them is a different state with its own remedy (re-running the failed
#   tagging job), and older versions sit in exactly that state in real repositories — a stale
#   dispatch of one of them must not "finish" it.
# - no tag newer than this version. Registration prepends to the release log, and release
#   post-processing reads its FIRST line; finishing V after V+1 shipped would put V on top.
#   recover-release.sh inserts in order, so that case keeps pointing there.
# - the mode can be handed to the workflow. Without the output file the run would go on to a
#   full upload that Central refuses, so that is a stop as well.
#
# Prints nothing and returns 0 when finishing is safe; otherwise prints why not.
version_gt() { # <a> <b> → true when a > b; both dot-separated non-negative integers
  local IFS=. i
  local -a a b
  read -r -a a <<<"$1"; read -r -a b <<<"$2"
  for ((i = 0; i < ${#a[@]} || i < ${#b[@]}; i++)); do
    if ((10#${a[i]:-0} > 10#${b[i]:-0})); then return 0; fi
    if ((10#${a[i]:-0} < 10#${b[i]:-0})); then return 1; fi
  done
  return 1
}
finish_blocker() {
  # Finishing skips the upload, so the listed coordinates must be ALL of them: a listing that
  # failed after writing part of the set would let a missing publication be tagged and
  # registered as released.
  if [ "${LISTING_FAILED:-}" = "1" ]; then
    echo "the publication listing failed, so the listed coordinates may not be all of them"; return
  fi
  if [ "${FLOW_TYPE:-}" != "hybrid" ]; then
    echo "this is not a hybrid-flow release, so the commit the earlier run built is not known here"; return
  fi
  if [ "$neither_recorded" != true ]; then
    echo "part of it is already recorded, which is not what a run that died before tagging leaves — if that run's tagging job failed, re-run its failed jobs instead"; return
  fi
  if [[ ! "$BUILD_VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
    echo "${BUILD_VERSION} is not a plain numeric version, so whether a newer one has shipped cannot be decided"; return
  fi
  local refs rc=0 newer=""
  refs="$(gh api --paginate "repos/${GITHUB_REPOSITORY}/git/matching-refs/tags/v" --jq '.[].ref' 2>&1)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "$refs" >&2
    echo "the repository's tags could not be listed, so whether a newer version has shipped is unknown"; return
  fi
  local ref v
  while IFS= read -r ref; do
    v="${ref#refs/tags/v}"
    [[ "$v" =~ ^[0-9]+(\.[0-9]+)*$ ]] || continue
    if version_gt "$v" "$BUILD_VERSION" && { [ -z "$newer" ] || version_gt "$v" "$newer"; }; then
      newer="$v"
    fi
  done <<<"$refs"
  if [ -n "$newer" ]; then
    echo "v${newer} has shipped since, and registering ${BUILD_VERSION} the ordinary way would put it above ${newer} at the top of octopus-release-log, where release post-processing reads the current version"; return
  fi
  if [ -z "${GITHUB_OUTPUT:-}" ] || ! { echo "mode=finish" >> "$GITHUB_OUTPUT"; } 2>/dev/null; then
    echo "the finish mode could not be handed to the workflow (no writable GITHUB_OUTPUT)"; return
  fi
}

if [ "$recorded" = "no" ]; then
  # Dry run: report what a real release would do, and do not hand over the mode — a dry run
  # publishes nothing, and skipping the guard and checksum steps there would only lose their
  # coverage.
  if [ "$DRY_RUN" = "true" ]; then
    blocker="$(GITHUB_OUTPUT=/dev/null finish_blocker)"
  else
    blocker="$(finish_blocker)"
  fi
  if [ -z "$blocker" ]; then
    if [ "$DRY_RUN" = "true" ]; then
      echo "::notice title=Would finish an earlier release::${BUILD_VERSION} is on Maven Central with neither ${tag} nor its release. A real release would finish it: no upload, then GitHub Packages, the tag and the release. (dry run)"
    else
      echo "::notice title=Finishing an earlier release::${BUILD_VERSION} is already on Maven Central (all ${#PRESENT[@]} coordinate(s)) with neither ${tag} nor its GitHub release: an earlier run published it and died before tagging. This run does not upload again. It publishes any routed GitHub Packages publication that is missing, then creates the tag at the checked-out commit and the release, and registration follows as usual."
    fi
    exit 0
  fi
fi

case "$recorded" in
  yes)
    stop "Version already released" \
      "$BUILD_VERSION is already published on Maven Central (all ${#PRESENT[@]} coordinate(s)), with tag ${tag} and its GitHub release in place. This release would rebuild the same version and be rejected at the close step, so release the next version instead. If the dispatch came from internal CI, the version it resolved is stale: the compile build that produces the next version had not finished when the release was triggered. Before moving on, check that octopus-release-log has an entry for ${BUILD_VERSION}: registration is a separate job, off by default and then a separate run gated on the release having succeeded, so it can be missing while the tag and release are present — octopus-base#189 records a version left exactly like that. If it is missing, run .github/scripts/recover-release.sh from an octopus-base checkout (Release Pipeline, 'Recovering a published, unrecorded release'): it leaves the tag and the release that already exist alone and writes only the entry.${routed_note}"
    ;;
  no)
    stop "Version published but not recorded" \
      "$BUILD_VERSION is already published on Maven Central (all ${#PRESENT[@]} coordinate(s)), but ${tag} is not fully recorded here. This is octopus-base#189: an earlier run published and then died before tagging. This run cannot finish it, because ${blocker:-the recorded state could not be checked}; and a plain upload cannot work, because Central refuses a version that exists. Recovery: from an octopus-base checkout run .github/scripts/recover-release.sh ${GITHUB_REPOSITORY} ${BUILD_VERSION} <built-commit> ${present_csv} — it asks Central itself and then completes the tag, the release and the release-log entry, in that order. The built commit is the 'Built commit' annotation on the failed run's page; the current head is usually NOT it, and on a resumed run that annotation points at the earlier run instead. The first invocation only plans; add --apply once the plan reads right. Then release the next version.${routed_note}"
    ;;
  *)
    stop "Version already on Maven Central" \
      "$BUILD_VERSION is already published on Maven Central (all ${#PRESENT[@]} coordinate(s)), so this release would be rejected at the close step after a full build. Whether it is recorded here could not be determined — check whether tag ${tag}, its GitHub release and the octopus-release-log entry exist: all present means simply release the next version, any missing means octopus-base#189, and .github/scripts/recover-release.sh in octopus-base is what finishes it.${routed_note}"
    ;;
esac
