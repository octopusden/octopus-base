#!/usr/bin/env bash
#
# Is every file of a set of Maven coordinates served by repo1? Sourced, not run: by
# portal-publish.sh, which takes it as proof of a publish when the Portal lags, and by
# central-files-served.sh, which requires it before a release finishes an earlier one.
#
# Expects, set by the caller: REPO1 (the repository base URL), TMP (a writable directory) and
# MAVEN_COORDS (an array of group:artifact:version). Needs bash >= 4.
#
# repo1_serves_all returns 0 only when every expected file answers 200, and stops at the first
# miss. It leaves the reason in exactly one of:
#   REPO1_MISSING     the first file repo1 answered 404 for: not copied there yet;
#   REPO1_UNANSWERED  the first file repo1 gave no answer about — a 429, a 5xx, a dropped
#                     connection — as "<path> (HTTP <code>)". That is not evidence the file is
#                     missing, and a log that calls it so sends the reader after the wrong
#                     problem (octopus-base#273: 90 minutes of 429s reported as "not found");
#   REPO1_UNKNOWN     a coordinate whose packaging has no known file set, so nothing can be
#                     concluded from files.
# With REPO1_POM_FOR_UNKNOWN=1 set by the caller, a coordinate with no known file set is not a
# REPO1_UNKNOWN stop: only its pom is awaited, it is named in REPO1_POM_ONLY, and every other
# coordinate is still checked in full. portal-publish.sh sets it after PUBLISHED, where refusing
# would fail a release that worked before; the shortcut before PUBLISHED and finish mode leave it
# unset, as a guess there would release something nothing has confirmed.
# REPO1_RETRY_AFTER holds the seconds of a Retry-After header that came with the last answer, when
# it gave one in seconds; empty otherwise. The REPO1_* results are read by the sourcing script.
# shellcheck disable=SC2034

# Central copies a version directory file by file, so one served file proves nothing. Portal's
# purls carry no qualifiers, so the files awaited per GAV come from its pom (the only GET here;
# every other check is a HEAD, as a jar cannot be downloaded inside the curl timeout).
# A file repo1 has served stays served — Central versions are immutable — so REPO1_SERVED keeps
# the repeated polls of a waiting caller from asking again: each poll costs one request for the
# first file still awaited instead of one per file, which matters when Central is rate-limiting.
declare -A GAV_PKG=() GAV_MODULE=() GAV_WARNED=() REPO1_SERVED=()
PKG_POM="$TMP/repo1-pom"
REPO1_HDR="$TMP/repo1-headers"
REPO1_CHECKED=0
REPO1_LISTED=""
REPO1_MISSING=""
REPO1_UNANSWERED=""
REPO1_UNKNOWN=""
REPO1_POM_ONLY=""
REPO1_POM_FOR_UNKNOWN=""
REPO1_RETRY_AFTER=""
# The direct child <packaging> of the root <project> (namespace-aware, comments ignored), jar when
# absent, empty or when the root is not <project>. Exits non-zero when the pom does not parse.
pom_packaging() { # pom file -> packaging
  python3 -I -c 'import sys, xml.etree.ElementTree as E; r = E.parse(sys.argv[1]).getroot(); print((next(((c.text or "").strip() for c in r if c.tag.rpartition("}")[2] == "packaging"), "") if r.tag.rpartition("}")[2] == "project" else "") or "jar")' "$1"
}
# Only the seconds form of Retry-After is read; the HTTP-date form leaves it empty, and the caller
# then waits its own interval.
repo1_retry_after() {
  REPO1_RETRY_AFTER=$(awk 'tolower($0) ~ /^retry-after:/ {gsub(/\r/,""); print $2; exit}' "$REPO1_HDR" 2>/dev/null)
  case "$REPO1_RETRY_AFTER" in ''|*[!0-9]*) REPO1_RETRY_AFTER="" ;; esac
}
# Records why a file is not confirmed: 404 is missing, anything else is no answer.
repo1_miss() { # path code
  if [ "$2" = "404" ]; then REPO1_MISSING="$1"; else REPO1_UNANSWERED="$1 (HTTP ${2:-000})"; fi
}
# The two Portal waits each supply an absolute cutoff. Finish mode has its
# own retry policy and keeps the original per-request limit.
repo1_budget() {
  REPO1_TIMEOUT=10
  [ -n "${repo1_cutoff:-}" ] || return 0
  local remaining=$(( repo1_cutoff - $(date +%s) ))
  if (( remaining <= 0 )); then
    REPO1_UNANSWERED="$1 (verification deadline reached)"
    return 1
  fi
  if (( remaining < REPO1_TIMEOUT )); then REPO1_TIMEOUT=$remaining; fi
}
repo1_head() { # path under repo1 -> 0 when it answers 200; otherwise records the miss
  local code
  [ -z "${REPO1_SERVED[$1]:-}" ] || return 0
  : > "$REPO1_HDR"
  repo1_budget "$1" || return 1
  if ! code=$(curl -sS -I --connect-timeout 5 --max-time "$REPO1_TIMEOUT" -o /dev/null -D "$REPO1_HDR" -w '%{http_code}' "$REPO1/$1" 2>/dev/null); then
    repo1_retry_after
    REPO1_UNANSWERED="$1 (HTTP ${code:-000}, transfer cut off)"
    return 1
  fi
  repo1_retry_after
  if [ "$code" = "200" ]; then REPO1_SERVED[$1]=1; return 0; fi
  repo1_miss "$1" "$code"
  return 1
}
repo1_serves_all() { # 0 only when every expected file answers 200; stops at the first miss
  local c grp rest art ver base code pkg f repo1_cutoff="${1:-}"
  repo1_budget "repo1" || return 1
  local -a files=() all=()
  REPO1_MISSING=""; REPO1_UNANSWERED=""; REPO1_UNKNOWN=""; REPO1_POM_ONLY=""; REPO1_RETRY_AFTER=""
  # Defence in depth: phase 3 already refuses an empty list, and an empty one must never pass.
  [ "${#MAVEN_COORDS[@]}" -gt 0 ] || return 1
  for c in "${MAVEN_COORDS[@]}"; do
    grp="${c%%:*}"; rest="${c#*:}"; art="${rest%%:*}"; ver="${rest##*:}"
    base="${grp//.//}/$art/$ver/$art-$ver"
    if [ -z "${GAV_PKG[$c]:-}" ]; then
      # A cut-off transfer can leave a truncated body with 200: require curl's exit 0 as well.
      : > "$REPO1_HDR"
      # Nothing is believed from a transfer that did not complete, not even a 404.
      repo1_budget "$base.pom" || return 1
      if ! code=$(curl -sS --connect-timeout 5 --max-time "$REPO1_TIMEOUT" -o "$PKG_POM" -D "$REPO1_HDR" -w '%{http_code}' "$REPO1/$base.pom" 2>/dev/null); then
        repo1_retry_after
        REPO1_UNANSWERED="$base.pom (HTTP ${code:-000}, transfer cut off)"
        return 1
      fi
      repo1_retry_after
      [ "$code" = "200" ] || { repo1_miss "$base.pom" "$code"; return 1; }
      # Check the exact deployment POM already downloaded for the file sweep.
      # Do this before caching its packaging, on both fresh and resumed releases.
      if [[ -n "${REPO1_VERIFY_SHA+x}" ]]; then
        python3 "$(dirname "${BASH_SOURCE[0]}")/verify-release-commit.py" --pom "$c" "$REPO1_VERIFY_SHA" < "$PKG_POM" ||
          fail_deterministic "Published POM for $c does not confirm the original commit. Verify the release manually before recovery."
      fi
      pkg=$(pom_packaging "$PKG_POM" 2>/dev/null) || { pkg=jar; echo "  $c: pom not parsable - assuming jar"; }
      # The text comes from repo1 and reaches the log: only plain tokens are echoed.
      case "$pkg" in *[!A-Za-z0-9._-]*) pkg=unknown ;; esac
      GAV_PKG[$c]="$pkg"
      # Gradle writes this marker into the pom of a module that also publishes a .module file.
      grep -q published-with-gradle-metadata "$PKG_POM" && GAV_MODULE[$c]=1
      echo "  $c: packaging '$pkg'${GAV_MODULE[$c]:+, Gradle module metadata}"
    fi
    case "${GAV_PKG[$c]}" in
      pom) files+=("$base.pom") ;;
      jar) files+=("$base.pom" "$base.jar" "$base-sources.jar" "$base-javadoc.jar") ;;
      # Packagings whose main artifact is the .jar; Central accepted octopus-jira-api-plugin 2.1.2
      # (atlassian-plugin) without a javadoc jar. Add one only with a confirmed .jar main artifact:
      # org.apache.felix.scr 2.2.6 (bundle), maven-compiler-plugin 3.13.0 (maven-plugin) on repo1.
      atlassian-plugin|bundle|maven-plugin) files+=("$base.pom" "$base.jar" "$base-sources.jar") ;;
      *)
        [ -n "${GAV_WARNED[$c]:-}" ] || echo "  $c: no known file set for packaging '${GAV_PKG[$c]}'"
        GAV_WARNED[$c]=1
        if [ -n "$REPO1_POM_FOR_UNKNOWN" ]; then
          # Only the POM is known. Skip signature and module expansion for this coordinate.
          all+=("$base.pom")
          REPO1_POM_ONLY="${REPO1_POM_ONLY:+$REPO1_POM_ONLY, }$c (packaging '${GAV_PKG[$c]}')"
          continue
        else
          REPO1_UNKNOWN="$c (packaging '${GAV_PKG[$c]}')"
          return 1
        fi
        ;;
    esac
    [ -z "${GAV_MODULE[$c]:-}" ] || files+=("$base.module")
  done
  for f in "${files[@]}"; do all+=("$f" "$f.asc"); done
  mapfile -t all < <(printf '%s\n' "${all[@]}" | sort -u)
  if [ -z "$REPO1_LISTED" ]; then
    REPO1_LISTED=1
    echo "::group::Files awaited on repo1 (${#all[@]})"; printf '  %s\n' "${all[@]}"; echo "::endgroup::"
  fi
  for f in "${all[@]}"; do repo1_head "$f" || return 1; done
  repo1_budget "final file" || return 1
  REPO1_CHECKED=${#all[@]}
}
