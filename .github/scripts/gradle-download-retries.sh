#!/usr/bin/env bash
#
# Raises Gradle's own retry of repository downloads for every Gradle build later in the job.
#
# Gradle's default — 3 attempts, 1 s initial backoff — gives up after 3 s, which a Maven
# Central hiccup outlasts on a runner whose Gradle cache is cold. With these values the
# retries wait 2, 4, 8 and 16 s. Gradle only retries what it classifies as transient (socket
# errors, timeouts, 408, 429, 5xx), so a genuinely missing artifact still fails at once.
#
# Property names as ErrorHandlingModuleComponentRepository reads them; Gradle ignores an
# unknown one without a word.
#
# Written to the Gradle user home rather than the project: the consumer's gradle.properties
# stays untouched, and setup-gradle caches only caches/ and notifications/. On a GitHub-hosted
# runner the setting therefore ends with the job; a reused self-hosted runner keeps it for
# later jobs, which only makes their downloads retry harder too.
#
# Usage: bash gradle-download-retries.sh

set -euo pipefail

props="${GRADLE_USER_HOME:-$HOME/.gradle}/gradle.properties"
mkdir -p "$(dirname "$props")"

if ! grep -qs '^systemProp\.org\.gradle\.internal\.repository\.max\.tentatives=' "$props"; then
  # Leading newline: an existing file may not end with one, and the first key would be glued
  # onto its last line.
  printf '\n%s\n%s\n' \
    'systemProp.org.gradle.internal.repository.max.tentatives=5' \
    'systemProp.org.gradle.internal.repository.initial.backoff=2000' >>"$props"
fi
