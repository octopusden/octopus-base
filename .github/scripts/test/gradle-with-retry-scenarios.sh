#!/usr/bin/env bash
#
# Scenario tests for .github/scripts/gradle-with-retry.sh and gradle-download-retries.sh.
#
# The Gradle command is a stub whose per-attempt behaviour comes from ATTEMPT_SCRIPT: one line
# per attempt, `<exit-code> <log text>`, where a literal \n in the text is a newline. The
# property under test is the same pair as the Maven retry's:
#   - a lost download costs a second attempt, says so, and the second one runs with --info;
#   - anything else costs exactly one, because rerunning a compile error or a failing test buys
#     nothing and hides the cause.
#
# Usage: bash .github/scripts/test/gradle-with-retry-scenarios.sh   (from the repo root)

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../gradle-with-retry.sh"
[ -f "$script" ] || { echo "script not found: $script"; exit 1; }

# What a GitHub runner execs for `shell: bash`: errexit is ON in the calling step, so the
# script must be invoked as its own process and set its own options.
RUNNER_SHELL=(bash --noprofile --norc -eo pipefail -c)

pass=0; fail=0

# Gradle's failure report, in the shape it prints it.
report() { printf 'FAILURE: Build failed with an exception.\\n\\n* What went wrong:\\n%s\\n\\n* Try:\\n> Run with --info option to get more log output.\\n\\nBUILD FAILED in 9s' "$1"; }

# run <name> <expected-rc> <expected-attempts> <must-match> [<must-not-match>]
run() {
  local name="$1" erc="$2" eattempts="$3" want="$4" nowant="${5:-}"
  local dir out rc attempts ok=true
  dir="$(mktemp -d)"; out="$dir/out.txt"
  mkdir -p "$dir/ws" "$dir/gradle-home" "$dir/runner-temp"
  printf '%s\n' "${ATTEMPT_SCRIPT}" > "$dir/attempts"
  [ -n "${EXISTING_PROPS:-}" ] && printf '%s' "$EXISTING_PROPS" > "$dir/gradle-home/gradle.properties"

  cat > "$dir/ws/gradlew" <<'STUB'
#!/usr/bin/env bash
n=$(( $(cat "$COUNTER" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$COUNTER"
printf '%s\n' "$*" >> "$ARGV"
line="$(sed -n "${n}p" "$ATTEMPTS")"
[ -n "$line" ] || { echo "stub gradlew: no behaviour defined for attempt $n" >&2; exit 99; }
printf '%b\n' "${line#* }"
exit "${line%% *}"
STUB
  chmod +x "$dir/ws/gradlew"

  mkdir -p "$dir/bin"
  printf '%s\n' '#!/bin/bash' 'echo "$1" >> "$COUNTER.sleep"' > "$dir/bin/sleep"
  chmod +x "$dir/bin/sleep"
  ( cd "$dir/ws" && PATH="$dir/bin:$PATH" COUNTER="$dir/counter" ATTEMPTS="$dir/attempts" ARGV="$dir/argv" \
      GRADLE_USER_HOME="$dir/gradle-home" RUNNER_TEMP="$dir/runner-temp" \
      "${RUNNER_SHELL[@]}" "bash '$script' ./gradlew ${GRADLE_ARGS:-build}" ) >"$out" 2>&1
  rc=$?
  attempts="$(cat "$dir/counter" 2>/dev/null || echo 0)"

  if [ "$eattempts" = 2 ]; then
    local expected=download_failure
    if [ "$erc" = 0 ]; then expected=success; elif [ "$erc" = 7 ]; then expected=other_failure; fi
    if [ -n "${OCTOPUS_RETRY_DELAY_SECONDS:-}" ]; then
      [ "$(cat "$dir/counter.sleep")" = "$OCTOPUS_RETRY_DELAY_SECONDS" ] || ok=false
    else
      [[ "$(cat "$dir/counter.sleep")" =~ ^(1[2-7][0-9]|180)$ ]] || ok=false
    fi
    [ "$(grep '^DOWNLOAD_RETRY ' "$out")" = "DOWNLOAD_RETRY tool=gradle result=started
DOWNLOAD_RETRY tool=gradle result=$expected" ] || ok=false
  elif [ -e "$dir/counter.sleep" ] || grep -q '^DOWNLOAD_RETRY ' "$out"; then
    ok=false
  fi
  [ "$rc" = "$erc" ] || { ok=false; echo "  rc: want $erc, got $rc"; }
  [ "$attempts" = "$eattempts" ] || { ok=false; echo "  gradle attempts: want $eattempts, got $attempts"; }
  grep -qE "$want" "$out" || { ok=false; echo "  missing: $want"; }
  if [ -n "$nowant" ] && grep -qE "$nowant" "$out"; then ok=false; echo "  unexpected: $nowant"; fi
  if [ -n "${EXPECT_ARGV:-}" ] && ! grep -qE "$EXPECT_ARGV" "$dir/argv"; then
    ok=false; echo "  argv missing: $EXPECT_ARGV"; echo "  argv was: $(cat "$dir/argv" 2>/dev/null)"
  fi
  if [ -n "${EXPECT_PROPS:-}" ] && ! diff <(printf '%s\n' "$EXPECT_PROPS") "$dir/gradle-home/gradle.properties" >/dev/null; then
    ok=false; echo "  gradle.properties differs:"; sed 's/^/     > /' "$dir/gradle-home/gradle.properties"
  fi
  if find "$dir/ws" "$dir/runner-temp" -type f ! -name gradlew | grep -q .; then
    ok=false; echo "  left files behind: $(find "$dir/ws" "$dir/runner-temp" -type f ! -name gradlew | tr '\n' ' ')"
  fi

  if $ok; then pass=$((pass+1)); echo "ok   $name"
  else fail=$((fail+1)); echo "FAIL $name"; sed 's/^/     | /' "$out"; fi
  rm -rf "$dir"
}

plugin_lost="Plugin [id: 'org.octopusden.octopus-quality', version: '3.3.0'] was not found in any of the following sources:\\n\\n- Gradle Core Plugins (plugin is not in 'org.gradle' namespace)\\n- Plugin Repositories (could not resolve plugin artifact 'org.octopusden.octopus-quality:org.octopusden.octopus-quality.gradle.plugin:3.3.0')"

# --- the failure that motivated the change --------------------------------
ATTEMPT_SCRIPT="1 $(report "$plugin_lost")
7 $(report "Compilation error")" OCTOPUS_RETRY_DELAY_SECONDS=0 \
run "a second attempt can fail on compilation after a download recovers" 7 2 'result=other_failure'

ATTEMPT_SCRIPT="1 $(report "$plugin_lost")
9 $(report "Received status code 429. Compilation failed")" OCTOPUS_RETRY_DELAY_SECONDS=0 \
run "a mixed second failure still counts as a download failure" 9 2 'result=download_failure' 'result=other_failure'

ATTEMPT_SCRIPT="1 $(report "$plugin_lost")
0 BUILD SUCCESSFUL" EXPECT_ARGV='^build --info$' \
run "a plugin lost on a cold cache is retried once, with --info" 0 2 '::warning title=Gradle download retried::'

ATTEMPT_SCRIPT="1 $(report "$plugin_lost")
1 $(report "$plugin_lost")" \
run "a lost download on every attempt fails the step, as an outage" 1 2 '::error title=Gradle download failed on every attempt::'

# --- the other lost-download signatures ---------------------------------------------------
for sig in "Could not GET 'https://repo.maven.apache.org/maven2/x.pom'. Received status code 502 from server: Bad Gateway" \
           "Could not GET 'https://plugins.gradle.org/m2/x.pom'. Received status code 429 from server: Too Many Requests" \
           'Read timed out' 'Connect timed out' 'Connection timed out' 'Connection reset' \
           'Remote host terminated the handshake' 'javax.net.ssl.SSLException: bad_record_mac'; do
  ATTEMPT_SCRIPT="1 $(report "Could not resolve all files for configuration ':compileClasspath'.\\n   > Could not resolve x:y:1.0.\\n      > $sig")
0 BUILD SUCCESSFUL" \
  run "retried: $sig" 0 2 '::warning title=Gradle download retried::'
done

# --- the half that must NOT retry ---------------------------------------------------------
ATTEMPT_SCRIPT="1 $(report "Execution failed for task ':compileKotlin'.\\n> Compilation error. See log for more details")" \
run "a compile error costs one build" 1 1 'Compilation error' '::warning'

ATTEMPT_SCRIPT="1 $(report "Execution failed for task ':test'.\\n> There were failing tests. See the report at: file:///x")" \
run "a failing test costs one build" 1 1 'failing tests' '::warning'

ATTEMPT_SCRIPT="1 $(report "Could not resolve all files for configuration ':runtimeClasspath'.\\n   > Could not find org.octopusden:missing:9.9.9.")" \
run "a missing dependency is deterministic and is not retried" 1 1 'Could not find' '::warning'

ATTEMPT_SCRIPT="1 $(report "Could not GET 'https://maven.pkg.github.com/octopusden/x.pom'. Received status code 401 from server: Unauthorized")" \
run "an authentication failure is not retried" 1 1 '401' '::warning'

ATTEMPT_SCRIPT='0 BUILD SUCCESSFUL' EXPECT_ARGV='^build$' \
run "a passing build runs Gradle exactly once and warns about nothing" 0 1 'BUILD SUCCESSFUL' '::warning|::error'

# --- only the failure report decides ------------------------------------------------------
ATTEMPT_SCRIPT="1 > Task :test\\nFooTest > talksToServer STANDARD_OUT\\n    java.net.SocketException: Connection reset\\n$(report "Execution failed for task ':detekt'.\\n> Analysis failed with 3 weighted issues.")" \
run "a test that logs Connection reset does not buy a rerun" 1 1 'Analysis failed' '::warning'

ATTEMPT_SCRIPT="1 $(report "Could not resolve all files for configuration ':compileClasspath'.\\n   > Connection reset\\n\\n* What went wrong:\\nExecution failed for task ':compileKotlin'.\\n> Compilation error. See log for more details")" \
run "a compile error vetoes the rerun even beside a lost download" 1 1 'not retrying' '::warning'

# --- the mechanics that are easy to break silently ----------------------------------------
ATTEMPT_SCRIPT="3 $(report "Execution failed for task ':ktlintCheck'.")" \
run "Gradle's exit code survives the pipe to tee" 3 1 'ktlintCheck'

GRADLE_ARGS='qualityCoverage --no-daemon --stacktrace -x :ft:test' ATTEMPT_SCRIPT='0 BUILD SUCCESSFUL' \
EXPECT_ARGV='^qualityCoverage --no-daemon --stacktrace -x :ft:test$' \
run "the caller's arguments reach Gradle as separate words, in order" 0 1 'BUILD SUCCESSFUL'

ATTEMPT_SCRIPT='0 BUILD SUCCESSFUL' \
EXPECT_PROPS=$'\nsystemProp.org.gradle.internal.repository.max.tentatives=5\nsystemProp.org.gradle.internal.repository.initial.backoff=2000' \
run "Gradle's own retry is raised in the Gradle user home" 0 1 'BUILD SUCCESSFUL'

EXISTING_PROPS='org.gradle.caching=true' ATTEMPT_SCRIPT='0 BUILD SUCCESSFUL' \
EXPECT_PROPS=$'org.gradle.caching=true\nsystemProp.org.gradle.internal.repository.max.tentatives=5\nsystemProp.org.gradle.internal.repository.initial.backoff=2000' \
run "an existing gradle.properties without a final newline keeps its last key intact" 0 1 'BUILD SUCCESSFUL'

EXISTING_PROPS=$'systemProp.org.gradle.internal.repository.max.tentatives=9\n' ATTEMPT_SCRIPT='0 BUILD SUCCESSFUL' \
EXPECT_PROPS='systemProp.org.gradle.internal.repository.max.tentatives=9' \
run "an attempt count already set is left alone" 0 1 'BUILD SUCCESSFUL'

echo
echo "passed: $pass, failed: $fail"
[ "$fail" -eq 0 ]
