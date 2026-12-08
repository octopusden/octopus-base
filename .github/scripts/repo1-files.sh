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
# miss. It leaves the reason in REPO1_MISSING (the first file not served) or REPO1_UNKNOWN (a
# coordinate whose packaging has no known file set, so nothing can be concluded from files).
# The REPO1_* results are read by the sourcing script.
# shellcheck disable=SC2034

# Central copies a version directory file by file, so one served file proves nothing. Portal's
# purls carry no qualifiers, so the files awaited per GAV come from its pom (the only GET here;
# every other check is a HEAD, as a jar cannot be downloaded inside the curl timeout).
declare -A GAV_PKG=() GAV_MODULE=() GAV_WARNED=()
PKG_POM="$TMP/repo1-pom"
REPO1_CHECKED=0
REPO1_LISTED=""
REPO1_MISSING=""
REPO1_UNKNOWN=""
# The direct child <packaging> of the root <project> (namespace-aware, comments ignored), jar when
# absent, empty or when the root is not <project>. Exits non-zero when the pom does not parse.
pom_packaging() { # pom file -> packaging
  python3 -I -c 'import sys, xml.etree.ElementTree as E; r = E.parse(sys.argv[1]).getroot(); print((next(((c.text or "").strip() for c in r if c.tag.rpartition("}")[2] == "packaging"), "") if r.tag.rpartition("}")[2] == "project" else "") or "jar")' "$1"
}
repo1_head() { # path under repo1 -> 0 when it answers 200
  local code
  code=$(curl -sS -I --connect-timeout 5 --max-time 10 -o /dev/null -w '%{http_code}' "$REPO1/$1" 2>/dev/null)
  [ "$code" = "200" ]
}
repo1_serves_all() { # 0 only when every expected file answers 200; stops at the first miss
  local c grp rest art ver base code pkg f
  local -a files=() all=()
  REPO1_MISSING=""; REPO1_UNKNOWN=""
  # Defence in depth: phase 3 already refuses an empty list, and an empty one must never pass.
  [ "${#MAVEN_COORDS[@]}" -gt 0 ] || return 1
  for c in "${MAVEN_COORDS[@]}"; do
    grp="${c%%:*}"; rest="${c#*:}"; art="${rest%%:*}"; ver="${rest##*:}"
    base="${grp//.//}/$art/$ver/$art-$ver"
    if [ -z "${GAV_PKG[$c]:-}" ]; then
      # A cut-off transfer can leave a truncated body with 200: require curl's exit 0 as well.
      code=$(curl -sS --connect-timeout 5 --max-time 10 -o "$PKG_POM" -w '%{http_code}' "$REPO1/$base.pom" 2>/dev/null) || { REPO1_MISSING="$base.pom"; return 1; }
      [ "$code" = "200" ] || { REPO1_MISSING="$base.pom"; return 1; }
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
        REPO1_UNKNOWN="$c (packaging '${GAV_PKG[$c]}')"
        return 1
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
  for f in "${all[@]}"; do repo1_head "$f" || { REPO1_MISSING="$f"; return 1; }; done
  REPO1_CHECKED=${#all[@]}
}
