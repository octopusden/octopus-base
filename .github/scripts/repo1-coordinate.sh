#!/usr/bin/env bash
#
# One question, asked the same way by everyone who asks it: does Maven Central hold
# <group>:<artifact> at <version>?
#
# Sourced, not executed. It exists because two callers need the probe and their VERDICTS are
# opposites: the release preflight fails open, because it can only ever save a build that was
# going to fail anyway, while the #189 recovery fails closed, because it writes tags and
# release-log entries. Sharing the verdict would be wrong; sharing the request is not, and the
# URL construction below has a subtlety that must not be re-derived in a second copy.
#
# repo1_coordinate_state <group:artifact> <version> [remaining seconds]
#   prints: present | absent | unknown <http-code>
#
# `unknown` is not a soft `absent`. A 5xx, a rate limit, a proxy error and a dropped connection
# are none of them evidence about the version. The code (000 for no response at all) is there
# for the log and for a caller that retries what is worth retrying; what a caller does with
# `unknown` is the caller's decision.
#
REPO1_BASE="https://repo1.maven.org/maven2"

repo1_coordinate_state() {
  local ga="$1" version="$2" grp art url code
  grp="${ga%%:*}"; art="${ga##*:}"
  # ${grp//.//} rather than ${grp//./\/}: a backslash-escaped replacement is stripped by bash 5
  # but kept literally by bash 3.2, which would build .../org\/octopusden/... and 404 every
  # coordinate. This form means the same thing to every bash.
  url="$REPO1_BASE/${grp//.//}/$art/$version/$art-$version.pom"
  # The recovery script uses the full timeout. Preflight shares a budget across all probes.
  local timeout="${3:-20}"
  if (( timeout <= 0 )); then echo 'unknown 000'; return; fi
  if (( timeout > 20 )); then timeout=20; fi
  if ! code=$(curl -sS --head --connect-timeout 10 --max-time "$timeout" -o /dev/null -w '%{http_code}' "$url" 2>/dev/null); then
    echo 'unknown 000'
    return
  fi
  case "$code" in
    200) printf 'present\n' ;;
    404) printf 'absent\n' ;;
    *)   printf 'unknown %s\n' "${code:-000}" ;;
  esac
}
