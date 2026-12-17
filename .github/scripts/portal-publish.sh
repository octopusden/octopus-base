#!/usr/bin/env bash
#
# Finish a Sonatype release through the Central Portal Publisher API.
#
# The OSSRH-compat Nexus2 `release` transition is unreliable (it leaves the
# deployment `closed`, so nothing reaches Maven Central). This script replaces it:
# after Gradle has uploaded + closed the staging repository, it maps that repo to
# its Portal deployment, waits for VALIDATED, publishes explicitly, waits for
# PUBLISHED (or for repo1 to serve every file of the deployment), and finally verifies that Maven
# Central serves every file of the deployment.
#
# Inputs (env):
#   MAVEN_USERNAME, MAVEN_PASSWORD  Portal/OSSRH token pair (required)
#   BUILD_VERSION                   expected release version (required)
#   STAGING_PROFILE_ID              namespace, e.g. org.octopusden (optional; when
#                                   blank the search is unfiltered and the namespace
#                                   check is skipped — matches "blank = auto-lookup")
#   PUBLISH_LOG                     Gradle publish log, to read the compat repo key
#   RESUME_DEPLOYMENT_ID            optional: skip the search, use this deployment
#   EXPECTED_COORDS_FILE            required on Gradle resume, one group:artifact per line
#   REQUIRE_COORDS                  optional: "group:artifact ..." that must be present
#   RELEASE_FLOW                    optional: "maven" or "gradle" (default); picks the
#                                   recovery instruction in a resumable failure
#
# Emits classification markers for the caller / TeamCity to scrape:
#   RELEASE_PUBLISH_CLASS=published                  (success)
#   RELEASE_PUBLISH_CLASS=deterministic|transient|resumable
#   RELEASE_PUBLISH_RETRYABLE=false|true
#   RELEASE_PUBLISH_RESUME_DEPLOYMENT_ID=<id>        (resumable, deployment known)
#   RELEASE_PUBLISH_COMPAT_KEY=<key>                 (staging repo, for manual triage)

set -uo pipefail

: "${MAVEN_USERNAME:?MAVEN_USERNAME is required}"
: "${MAVEN_PASSWORD:?MAVEN_PASSWORD is required}"
: "${BUILD_VERSION:?BUILD_VERSION is required}"
STAGING_PROFILE_ID="${STAGING_PROFILE_ID:-}"
PUBLISH_LOG="${PUBLISH_LOG:-}"
RESUME_DEPLOYMENT_ID="${RESUME_DEPLOYMENT_ID:-}"
REQUIRE_COORDS="${REQUIRE_COORDS:-}"
RELEASE_FLOW="${RELEASE_FLOW:-gradle}"
PUBLISH_POLL_SECONDS="${PUBLISH_POLL_SECONDS:-20}"
TMP="${RUNNER_TEMP:-/tmp}"

HOST="https://ossrh-staging-api.central.sonatype.com"
PORTAL="https://central.sonatype.com/api/v1/publisher"
# shellcheck disable=SC2034  # read by repo1-files.sh
REPO1="https://repo1.maven.org/maven2"
# Bearer must be base64 of "user:token" with no trailing newline and no line wrap.
AUTH="Authorization: Bearer $(printf '%s' "${MAVEN_USERNAME}:${MAVEN_PASSWORD}" | base64 | tr -d '\n')"
NET=(-sS --connect-timeout 15)

# Deadlines (seconds) — overridable for the canary.
#
# PUBLISH_DEADLINE is set from an observation rather than guessed. In
# octopus-components-registry-service 3.0.9 (deployment b8df3ec1, run 30552430027,
# 2026-07-30) the publish was accepted at 14:38:33 and this script gave up at 15:08:35 —
# exactly the 1800s then in force, with the deployment still PUBLISHING. Central did
# finish shortly afterwards, at about 15:10, so roughly 32 minutes in total; that last
# figure comes from the release notes written by hand afterwards, NOT from the run, which
# had already stopped and so recorded no PUBLISHED state. 2700s covers the ~32 minutes
# with about 13 minutes to spare. Note it is one data point: no second slow publish has
# been observed.
#
# The publish had succeeded; only the waiting gave up. Because that happens after the
# upload, the tag, the GitHub release and the release-log entry were all skipped, leaving
# a state the pipeline cannot finish by itself (see octopus-base#189).
#
# Before raising this further, check the OUTER budget, which this script cannot see.
# TeamCity's poller waits on the whole release run; its OCTOPUS_RELEASE_TIMEOUT is
# configured in TeamCity, not declared here, and was 60 minutes when this was written.
# 2700s does NOT by itself guarantee the run fits: the deadlines below are sequential, so
# this wait plus CENTRAL_DEADLINE alone permit 75 minutes, and all four permit 115 —
# before any build, tagging or registration time. In practice the phases after PUBLISHED
# cost seconds (measured: 6s in octopus-dms-service run 30597896298), which is why the
# arithmetic has not bitten. Treat 2700 as "covers the observed publish", not as
# "provably inside the TeamCity budget".
SEARCH_DEADLINE="${SEARCH_DEADLINE:-600}"
VALIDATE_DEADLINE="${VALIDATE_DEADLINE:-1800}"
PUBLISH_DEADLINE="${PUBLISH_DEADLINE:-2700}"
CENTRAL_DEADLINE="${CENTRAL_DEADLINE:-1800}"
# Interval between repo1 checks once PUBLISHED; overridable for the tests.
CENTRAL_POLL_SECONDS="${CENTRAL_POLL_SECONDS:-30}"
# The longest Retry-After from repo1 that is honoured as given; a longer one is cut to this.
# Overridable for the tests only.
RETRY_AFTER_CAP="${RETRY_AFTER_CAP:-300}"
# Settling window before re-reading state after an inconclusive publish response.
SETTLE_SECONDS="${SETTLE_SECONDS:-45}"

DID="${RESUME_DEPLOYMENT_ID}"
REPO_KEY=""
STATUS_JSON="$TMP/portal-status.json"

classify() { # class retryable
  echo "RELEASE_PUBLISH_CLASS=$1"
  echo "RELEASE_PUBLISH_RETRYABLE=$2"
  [ -n "$DID" ] && echo "RELEASE_PUBLISH_DEPLOYMENT_ID=$DID"
  [ -n "$REPO_KEY" ] && echo "RELEASE_PUBLISH_COMPAT_KEY=$REPO_KEY"
  : > "$TMP/publish-classified"
}

fail_deterministic() { classify deterministic false; echo "::error title=Deterministic publish failure::$*"; exit 1; }
fail_transient()     { classify transient true;      echo "::error title=Transient publish failure::$*"; exit 1; }
# After a deployment exists, a blind re-dispatch would upload the version twice.
fail_resumable() {
  classify resumable false
  if [ -n "$DID" ]; then
    echo "RELEASE_PUBLISH_RESUME_DEPLOYMENT_ID=$DID"
    local how restart="Do not restart the release from the external system that dispatched it: a new run uploads ${BUILD_VERSION} again and Central rejects it."
    if [ "$RELEASE_FLOW" = "maven" ]; then
      how="Use \"Re-run failed jobs\" on this run: the Finish publication job does not upload, it re-checks deployment ${DID}."
    else
      how="Re-dispatch with resume-deployment-id=${DID} — a plain re-run would upload ${BUILD_VERSION} a second time."
    fi
    if [ "$RELEASE_FLOW" = "gradle" ]; then
      # The Portal keeps a deployment's component list for hours only (octopus-base#263), after
      # which a resume fails. The Gradle release finishes a version Central already serves when
      # it is simply re-dispatched (finish mode, central-preflight.sh), so that is the way out
      # once the deployment completes — but not before: until repo1 serves every coordinate, a
      # restart uploads again.
      how="${how} The Portal forgets the deployment's components within hours, after which that fails; then, once Maven Central serves every artifact of ${BUILD_VERSION}, re-dispatch the release from the external system WITHOUT resume-deployment-id instead: a hybrid-flow release finishes without uploading (GitHub Packages, tag, release). A public-flow release cannot finish that way; it needs .github/scripts/recover-release.sh."
      restart="Until Central serves every artifact, do not restart the release any other way: a new run uploads ${BUILD_VERSION} again and Central rejects it."
    fi
    echo "::error title=Resumable publish failure::$* ${how} ${restart}"
  else
    echo "::error title=Resumable publish failure::$* The artifacts are staged but no Portal deployment id is known yet. Do NOT plainly re-run (that uploads ${BUILD_VERSION} again): look it up with the compat key above via GET ${HOST}/manual/search/repositories?ip=any (Bearer auth) and re-dispatch with resume-deployment-id, or drop that staging repository first."
  fi
  exit 1
}

case "$PUBLISH_POLL_SECONDS" in
  ''|*[!0-9]*) fail_deterministic "PUBLISH_POLL_SECONDS must be a positive integer (got '${PUBLISH_POLL_SECONDS}')." ;;
esac
[ "$((10#$PUBLISH_POLL_SECONDS))" -gt 0 ] \
  || fail_deterministic "PUBLISH_POLL_SECONDS must be a positive integer (got '${PUBLISH_POLL_SECONDS}')."

# http METHOD URL OUTFILE -> prints HTTP status (000 on transport error).
# Response headers land in <OUTFILE>.headers (needed for Retry-After).
http() {
  local method="$1" url="$2" out="$3" code
  code=$(curl "${NET[@]}" --max-time "${4:-120}" -o "$out" -D "${out}.headers" -w '%{http_code}' -X "$method" -H "$AUTH" -H 'Accept: application/json' "$url" 2>/dev/null)
  if [ -z "$code" ]; then echo "000"; else echo "$code"; fi
}

now() { date +%s; }

# ---------------------------------------------------------------------------
# 1. Locate the Portal deployment
# ---------------------------------------------------------------------------
if [ -n "$DID" ]; then
  echo "Resuming deployment $DID (upload skipped)."
else
  [ -n "$PUBLISH_LOG" ] && [ -f "$PUBLISH_LOG" ] \
    || fail_deterministic "PUBLISH_LOG is required when RESUME_DEPLOYMENT_ID is not set."
  mapfile -t created < <(grep -oE "Created staging repository '[^']+'" "$PUBLISH_LOG" 2>/dev/null | sed -E "s/^.*'([^']+)'.*$/\1/" | sort -u)
  if [ "${#created[@]}" -eq 0 ]; then
    fail_deterministic "No 'Created staging repository' line in the publish log — nothing was staged."
  elif [ "${#created[@]}" -gt 1 ]; then
    printf 'Staged repositories: %s\n' "${created[*]}"
    fail_deterministic "The build created ${#created[@]} staging repositories; this flow publishes exactly one. Publish them manually or split the release."
  fi
  REPO_KEY="${created[0]}"
  echo "Compat staging repository: $REPO_KEY"
  echo "RELEASE_PUBLISH_COMPAT_KEY=$REPO_KEY"

  # The search key is prefixed ("<user>/<ip>/<repo-id>"), so match by suffix.
  # Without a namespace the search is unfiltered — the key-suffix match still pins it.
  search_url="$HOST/manual/search/repositories?ip=any"
  [ -n "$STAGING_PROFILE_ID" ] && search_url="${search_url}&profile_id=${STAGING_PROFILE_ID}"
  sf="$TMP/portal-search.json"
  deadline=$(( $(now) + SEARCH_DEADLINE ))
  while :; do
    code=$(http GET "$search_url" "$sf")
    if [ "$code" = "200" ]; then
      DID=$(jq -r --arg k "$REPO_KEY" '.repositories[]? | select(.key | endswith($k)) | .portal_deployment_id // empty' "$sf" 2>/dev/null | head -1)
      [ -n "$DID" ] && [ "$DID" != "null" ] && break
      echo "Portal deployment id not published yet for $REPO_KEY; waiting..."
    elif [ "$code" = "401" ] || [ "$code" = "403" ]; then
      fail_deterministic "GET /manual/search/repositories -> HTTP $code (credentials/permissions)."
    else
      echo "GET /manual/search/repositories -> HTTP $code; retrying..."
    fi
    if [ "$(now)" -ge "$deadline" ]; then
      echo "  (last search body):"; head -c 2000 "$sf" 2>/dev/null; echo
      fail_resumable "The staging repository was created but never appeared as a Portal deployment within ${SEARCH_DEADLINE}s."
    fi
    sleep 15
  done
fi
echo "Portal deployment id: $DID"
echo "RELEASE_PUBLISH_DEPLOYMENT_ID=$DID"

# ---------------------------------------------------------------------------
# 2. Wait for VALIDATED (or notice it already moved on)
# ---------------------------------------------------------------------------
dump_errors() {
  local out
  out=$(jq -r 'if (.errors|type)=="object" then (.errors|to_entries[]|"  - \(.key): \(.value|tostring)")
               elif (.errors|type)=="array" then (.errors[]|"  - \(.|tostring)")
               else empty end' "$STATUS_JSON" 2>/dev/null)
  if [ -n "$out" ]; then echo "$out"; else echo "  (no .errors field; raw status body):"; head -c 2000 "$STATUS_JSON"; echo; fi
}

poll_state() { jq -r '.deploymentState // empty' "$STATUS_JSON" 2>/dev/null; }

state=""
deadline=$(( $(now) + VALIDATE_DEADLINE ))
while :; do
  code=$(http POST "$PORTAL/status?id=$DID" "$STATUS_JSON")
  state=$(poll_state)
  echo "POST /status?id=$DID -> HTTP $code state=${state:-?}"
  case "$code" in
    200) : ;;
    401|403) fail_deterministic "POST /status -> HTTP $code (credentials/permissions)." ;;
    404)
      # Right after the hand-off the deployment may not be queryable yet.
      echo "  status 404 — treating as propagation delay, still waiting (verify the id if this persists)..."
      ;;
    *) echo "  transient HTTP $code, retrying..." ;;
  esac
  case "$state" in
    VALIDATED)            break ;;
    PUBLISHING|PUBLISHED) echo "Deployment already $state — skipping the publish call."; break ;;
    FAILED)
      echo "::group::Deployment validation errors"; dump_errors; echo "::endgroup::"
      fail_deterministic "Deployment $DID is FAILED (validation). Fix the cause; a FAILED deployment cannot be published or resumed."
      ;;
    *) : ;;  # PENDING / VALIDATING / empty
  esac
  if [ "$(now)" -ge "$deadline" ]; then
    fail_resumable "Deployment $DID did not reach VALIDATED within ${VALIDATE_DEADLINE}s (last state=${state:-unknown})."
  fi
  sleep 15
done

# ---------------------------------------------------------------------------
# 3. Guard: the deployment must be the one we just built
#    (protects against a wrong resume-deployment-id publishing someone else's work)
# ---------------------------------------------------------------------------
mapfile -t RAW_PURLS < <(jq -r '.purls[]? // empty' "$STATUS_JSON" 2>/dev/null)
declare -a MAVEN_COORDS=()
for p in "${RAW_PURLS[@]:-}"; do
  p="${p%%[?#]*}"
  case "$p" in pkg:maven/*) : ;; *) continue ;; esac
  rest="${p#pkg:maven/}"
  ga="${rest%@*}"; ver="${rest##*@}"
  grp="${ga%/*}"; art="${ga##*/}"
  [ -n "$grp" ] && [ -n "$art" ] && [ -n "$ver" ] || continue
  MAVEN_COORDS+=("$grp:$art:$ver")
done

# Classifier-stripped purls (sources/javadoc) collapse into duplicates.
if [ "${#MAVEN_COORDS[@]}" -gt 0 ]; then
  mapfile -t MAVEN_COORDS < <(printf '%s\n' "${MAVEN_COORDS[@]}" | sort -u)
fi

if [ "${#MAVEN_COORDS[@]}" -eq 0 ]; then
  echo "  (raw status body):"; head -c 2000 "$STATUS_JSON"; echo
  fail_deterministic "No Maven coordinates (purls) reported for deployment $DID — cannot verify what would be published."
fi

echo "::group::Deployment coordinates"
printf '  %s\n' "${MAVEN_COORDS[@]}"
echo "  purls as reported by Portal:"
printf '    %s\n' "${RAW_PURLS[@]}"
echo "::endgroup::"

# The publication guard makes the same version assertion BEFORE the upload, and this one is
# not redundant with it: that guard sees what this build produced, while this sees what the
# deployment being published actually contains — which is a different thing when
# resume-deployment-id names someone else's deployment. Keep both.
for c in "${MAVEN_COORDS[@]}"; do
  grp="${c%%:*}"; ver="${c##*:}"
  [ "$ver" = "$BUILD_VERSION" ] \
    || fail_deterministic "Deployment $DID contains version '$ver' but this release is '$BUILD_VERSION' — refusing to publish (wrong resume-deployment-id?)."
  if [ -n "$STAGING_PROFILE_ID" ]; then
    case "$grp" in
      "$STAGING_PROFILE_ID"|"$STAGING_PROFILE_ID".*) : ;;
      *) fail_deterministic "Deployment $DID contains group '$grp' outside namespace '$STAGING_PROFILE_ID' — refusing to publish." ;;
    esac
  fi
done
[ -n "$STAGING_PROFILE_ID" ] || echo "::warning::No staging-profile-id configured — namespace check skipped (the version was still verified)."


# A Gradle resume may name a valid deployment of a different component in the
# same namespace. Require set equality before the irreversible Portal POST.
if [[ -n "$RESUME_DEPLOYMENT_ID" && "$RELEASE_FLOW" == gradle ]]; then
  [[ -s "${EXPECTED_COORDS_FILE:-}" ]] || fail_deterministic "Missing expected publication coordinates."
  jq -e '.purls | type == "array" and length > 0 and all(.[]; type == "string" and
      test("^pkg:maven/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+@[A-Za-z0-9._+-]+([?#].*)?$"))' "$STATUS_JSON" >/dev/null \
    || fail_deterministic "Malformed publication in deployment $DID. Refusing to resume."
  expected=$(LC_ALL=C sort -u "$EXPECTED_COORDS_FILE") || fail_deterministic "Cannot read expected coordinates."
  actual=$(printf '%s\n' "${MAVEN_COORDS[@]%:*}" | LC_ALL=C sort -u) || fail_deterministic "Cannot list deployment."
  [[ "$actual" == "$expected" ]] || fail_deterministic "Wrong deployment $DID. Expected [$expected], found [$actual]."
fi

for want in $REQUIRE_COORDS; do
  found=false
  for c in "${MAVEN_COORDS[@]}"; do
    [ "${c%:*}" = "$want" ] && found=true && break
  done
  $found || fail_deterministic "Deployment $DID does not contain the required coordinate '$want:$BUILD_VERSION'."
done

# ---------------------------------------------------------------------------
# 4. Publish (irreversible)
# ---------------------------------------------------------------------------
# Any inconclusive response is reconciled against the deployment state rather than
# re-POSTed or declared fatal: the publish may have been accepted, and a late
# 400/409 usually means "no longer VALIDATED", i.e. it already went through.
reconcile_after_publish() { # $1 = context for the log
  echo "  $1 — settling, then re-reading the deployment state..."
  sleep "$SETTLE_SECONDS"
  http POST "$PORTAL/status?id=$DID" "$STATUS_JSON" >/dev/null
  state=$(poll_state)
  echo "  post-settle state=${state:-unknown}"
  case "$state" in
    PUBLISHING|PUBLISHED) return 0 ;;
    VALIDATED)            return 1 ;;
    FAILED)
      echo "::group::Deployment errors"; dump_errors; echo "::endgroup::"
      fail_deterministic "Deployment $DID became FAILED during publish."
      ;;
    *) fail_resumable "Deployment $DID is in state '${state:-unknown}' after an inconclusive publish call." ;;
  esac
}

if [ "$state" = "VALIDATED" ]; then
  resp="$TMP/portal-publish-resp"
  attempt=0
  while :; do
    attempt=$(( attempt + 1 ))
    code=$(http POST "$PORTAL/deployment/$DID" "$resp")
    echo "POST /deployment/$DID (attempt $attempt) -> HTTP $code"
    case "$code" in
      204|200) echo "Publish accepted."; break ;;
      401|403)
        echo "  (response body):"; head -c 2000 "$resp" 2>/dev/null; echo
        fail_deterministic "POST /deployment/$DID -> HTTP $code (credentials/permissions)."
        ;;
      400|404|409|422)
        # May equally mean "already past VALIDATED" — check before condemning it.
        echo "  (response body):"; head -c 2000 "$resp" 2>/dev/null; echo
        if reconcile_after_publish "HTTP $code"; then break; fi
        fail_deterministic "POST /deployment/$DID -> HTTP $code and the deployment is still VALIDATED."
        ;;
      429)
        ra=$(awk 'BEGIN{IGNORECASE=1} /^retry-after:/ {gsub(/\r/,""); print $2}' "${resp}.headers" 2>/dev/null | head -1)
        echo "  rate limited; sleeping ${ra:-30}s"
        sleep "${ra:-30}"
        ;;
      *)
        if reconcile_after_publish "inconclusive response ($code)"; then break; fi
        ;;
    esac
    [ "$attempt" -ge 5 ] && fail_resumable "Publish call for $DID did not succeed after $attempt attempts."
  done
fi

# ---------------------------------------------------------------------------
# 5. Wait for PUBLISHED
# ---------------------------------------------------------------------------
# The file check itself is shared with the finish path of a re-dispatched release.
# shellcheck source=/dev/null
. "$(dirname "${BASH_SOURCE[0]}")/repo1-files.sh"
# Seconds until the next repo1 check: the given interval, or the Retry-After repo1 sent with a
# refusal when that is longer (capped) — asking a rate-limited host sooner only extends the limit.
# Never past the current wait's $deadline, so a Retry-After does not stretch the deadlines, which
# already strain the outer budget (see the deadline comment at the top).
repo1_pause() { # interval
  local s="$1" left
  if [ -n "$REPO1_UNANSWERED" ] && [ -n "$REPO1_RETRY_AFTER" ] && [ "$REPO1_RETRY_AFTER" -gt "$s" ]; then
    s="$REPO1_RETRY_AFTER"; [ "$s" -le "$RETRY_AFTER_CAP" ] || s="$RETRY_AFTER_CAP"
    echo "  waiting ${s}s, as repo1's Retry-After asks" >&2
  fi
  left=$(( deadline - $(now) ))
  [ "$left" -ge 0 ] || left=0
  if [ "$s" -gt "$left" ]; then s="$left"; echo "  (cut to ${s}s: the deadline)" >&2; fi
  echo "$s"
}
repo1_resume=0
deadline=$(( $(now) + PUBLISH_DEADLINE ))
publication_time_left() {
  left=$(( deadline - $(now) ))
  if (( left <= 0 )); then
    fail_resumable "Deployment $DID did not reach PUBLISHED within ${PUBLISH_DEADLINE}s (last state=${state:-unknown})."
  fi
}
publication_status() {
  publication_time_left
  code=$(http POST "$PORTAL/status?id=$DID" "$STATUS_JSON" "$(( left < 120 ? left : 120 ))")
  publication_time_left
  state=$(poll_state)
}

while :; do
  publication_status
  echo "POST /status?id=$DID -> HTTP $code state=${state:-?}"
  case "$code" in
    401|403) fail_deterministic "POST /status -> HTTP $code while waiting for PUBLISHED (credentials/permissions)." ;;
    *) : ;;
  esac
  case "$state" in
    PUBLISHED) echo "Deployment $DID is PUBLISHED."; break ;;
    FAILED)
      echo "::group::Deployment errors"; dump_errors; echo "::endgroup::"
      fail_deterministic "Deployment $DID became FAILED while publishing."
      ;;
    *) : ;;
  esac
  # Portal can say PUBLISHING long after repo1 serves everything (octopus-base#250). Runs while
  # /status is unreachable too (state unknown). A repo1 error or a missing file means "not yet".
  if [ "$(now)" -lt "$repo1_resume" ]; then
    echo "  waiting for repo1 Retry-After while polling the Portal"
  elif repo1_serves_all "$deadline"; then
    lag_state="${state:-unknown}"
    # Tie the shortcut to this deployment: a deployment that has failed meanwhile is not released.
    publication_status
    echo "POST /status?id=$DID (re-check) -> HTTP $code state=${state:-?}"
    if [ "$state" = "FAILED" ]; then
      echo "::group::Deployment errors"; dump_errors; echo "::endgroup::"
      fail_deterministic "Deployment $DID is FAILED although repo1 serves its files."
    fi
    echo "Deployment $DID is confirmed via repo1 while Portal still said $lag_state: all ${REPO1_CHECKED} expected file(s) are served there."
    break
  elif [ -n "$REPO1_UNANSWERED" ]; then
    echo "  repo1 did not answer for $REPO1_UNANSWERED; that says nothing about the file."
    if [ -n "$REPO1_RETRY_AFTER" ]; then
      pause=$(repo1_pause 0)
      repo1_resume=$(( $(now) + 10#$pause ))
    fi
  fi
  publication_time_left
  sleep "$(( left < PUBLISH_POLL_SECONDS ? left : PUBLISH_POLL_SECONDS ))"
done

# ---------------------------------------------------------------------------
# 6. Verify Maven Central serves every file of the deployment
#    (a green publish alone is not "done" — consumers resolve from repo1)
# ---------------------------------------------------------------------------
# Every file, not only the poms: Central copies a version directory file by file, and this is
# the last check before the tag and the registration. Registration inside the release run relies
# on it — there is no second check after the release any more (octopus-base#273, #236).
#
# Skipped when phase 5 already confirmed every file through repo1. A coordinate whose packaging has
# no known file set is checked by its pom alone — what this phase checked before, so a release that
# worked does not start failing — while every other coordinate is still checked in full; the
# warning names the ones checked by pom only.
echo "::group::Verifying the files on Maven Central"
deadline=$(( $(now) + CENTRAL_DEADLINE ))
if [ "$REPO1_CHECKED" -gt 0 ]; then
  echo "  every expected file was already confirmed on repo1 above"
else
  # shellcheck disable=SC2034  # read by repo1-files.sh
  REPO1_POM_FOR_UNKNOWN=1
  # PUBLISHED can arrive while repo1 is still rate-limiting this runner.
  remaining=$(( repo1_resume - $(now) ))
  if (( remaining > 0 )); then
    if (( remaining > CENTRAL_DEADLINE )); then remaining=$CENTRAL_DEADLINE; fi
    echo "  waiting ${remaining}s for repo1 Retry-After after PUBLISHED"
    sleep "$remaining"
  fi
  while :; do
    if [ "$(now)" -lt "$deadline" ] && repo1_serves_all "$deadline"; then
      echo "  OK   all ${REPO1_CHECKED} expected file(s)"
      break
    elif [ -n "$REPO1_UNANSWERED" ]; then
      echo "  wait: repo1 did not answer for $REPO1_UNANSWERED"
    else
      echo "  wait: $REPO1_MISSING is not served yet"
    fi
    if [ "$(now)" -ge "$deadline" ]; then
      echo "::endgroup::"
      if [ -n "$REPO1_UNANSWERED" ]; then
        fail_resumable "Published, but Maven Central did not answer for ${REPO1_UNANSWERED} until the ${CENTRAL_DEADLINE}s limit, so whether it serves every file of ${BUILD_VERSION} is unknown. If that is HTTP 429, Central is rate-limiting this runner; the publish itself is fine."
      fi
      fail_resumable "Published, but Maven Central did not serve ${REPO1_MISSING} of ${BUILD_VERSION} within ${CENTRAL_DEADLINE}s."
    fi
    sleep "$(repo1_pause "$CENTRAL_POLL_SECONDS")"
  done
  if [ -n "$REPO1_POM_ONLY" ]; then
    echo "::warning title=Only the pom checked on Maven Central::${REPO1_POM_ONLY}: no known set of files, so only the pom is checked on Maven Central, not its other files. Every other coordinate of ${BUILD_VERSION} was checked in full."
  fi
fi
echo "::endgroup::"

echo "RELEASE_PUBLISH_CLASS=published"
echo "RELEASE_PUBLISH_RETRYABLE=false"
echo "All ${#MAVEN_COORDS[@]} artifact(s) of $BUILD_VERSION are published and resolvable on Maven Central."
