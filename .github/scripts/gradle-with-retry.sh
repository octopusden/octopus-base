#!/usr/bin/env bash
#
# Runs a Gradle command line, and runs it once more when it failed on a lost download of a
# plugin or dependency rather than on the code under test.
#
# Gradle's own retry is raised first (gradle-download-retries.sh); this is what is left when a
# blip outlasts it. The Gradle counterpart of the Maven build retry — see TD-002.
#
# The second attempt adds --info: the plugin resolver reports a lost download only as
# "Plugin [...] was not found in any of the following sources" and keeps the HTTP error behind
# it to the info log, so without --info a repeat failure would not say what went wrong.
#
# Usage: bash gradle-with-retry.sh <command> [args...]
#   e.g. bash gradle-with-retry.sh ./gradlew qualityStatic --no-daemon --stacktrace

set -uo pipefail

if [ "$#" -eq 0 ]; then
  echo "Usage: $0 <command> [args...]" >&2
  exit 2
fi

bash "$(dirname "${BASH_SOURCE[0]}")/gradle-download-retries.sh" || exit

# Matched only inside Gradle's failure report ("* What went wrong:" up to "* Try:"), so a test
# that logs "Connection reset" cannot buy a rerun. A plugin that is genuinely absent matches the
# first signature too; that costs one rerun at configuration time, and its --info log says which
# it was.
transient='was not found in any of the following sources|Read timed out|Connect(ion)? timed out|Connection reset|Remote host terminated the handshake|SSLException|bad_record_mac|status code (429|5[0-9][0-9])'
# A rerun cannot fix these, even beside a lost download.
deterministic='Compilation error|Compilation failed|There were failing tests'

log="$(mktemp "${RUNNER_TEMP:-/tmp}/gradle-build.XXXXXX")"
trap 'rm -f "$log"' EXIT

retry_result() {
  if [ "$attempt" -eq 2 ]; then
    echo "DOWNLOAD_RETRY tool=gradle result=$1"
  fi
}

max_attempts=2
attempt=1
extra_args=()

while :; do
  if [ "$attempt" -eq 2 ]; then
    mirror=false
    if [ "${OCTOPUS_CENTRAL_MIRROR:-}" = true ]; then
      mirror=true
      set -- env OCTOPUS_CENTRAL_MIRROR=false "$@"
    fi
    echo "DOWNLOAD_RETRY_CONTEXT tool=gradle initial_mirror=$mirror"
  fi
  # The `+` expansion keeps an empty array from tripping `set -u` on bash < 4.4.
  "$@" ${extra_args[@]+"${extra_args[@]}"} 2>&1 | tee "$log"
  rc=${PIPESTATUS[0]}
  if [ "$rc" -eq 0 ]; then
    retry_result success
    exit 0
  fi

  report="$(sed -n '/^\* What went wrong:/,/^\* Try:/p' "$log")"
  if ! grep -qE "$transient" <<<"$report"; then
    retry_result other_failure
    exit "$rc"
  fi
  # Veto the retry on attempt one. A repeated transfer error still counts on attempt two.
  if [ "$attempt" -eq 1 ] && grep -qE "$deterministic" <<<"$report"; then
    echo "Gradle failed on the code under test as well as on a download; not retrying." >&2
    retry_result other_failure
    exit "$rc"
  fi

  if [ "$attempt" -ge "$max_attempts" ]; then
    echo "::error title=Gradle download failed on every attempt::A lost download survived ${max_attempts} attempt(s); this is an outage rather than a blip. The --info log above has the HTTP error." >&2
    retry_result download_failure
    exit "$rc"
  fi

  cause="$(grep -m1 -oE "$transient" <<<"$report")"
  echo "::warning title=Gradle download retried::Attempt ${attempt} failed on a lost download (${cause}), not on the code under test; retrying once with --info. Recurrence is a cost, not a fix — see TD-002."
  delay=${OCTOPUS_RETRY_DELAY_SECONDS:-$((120 + RANDOM % 61))}
  if [[ ! "$delay" =~ ^[0-9]{1,3}$ ]] || (( 10#$delay > 180 )); then
    echo "Invalid retry delay" >&2
    exit "$rc"
  fi
  echo "Waiting ${delay}s before the second attempt."
  sleep "$delay" || exit "$rc"
  echo "DOWNLOAD_RETRY tool=gradle result=started"
  attempt=$((attempt + 1))
  extra_args=(--info)
done
