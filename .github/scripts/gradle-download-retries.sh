#!/usr/bin/env bash
#
# Raises Gradle's own retry of repository downloads for every Gradle build later in the job.
#
# Gradle's default — 3 attempts, 125 ms initial backoff — is spent within a second, which a
# Maven Central hiccup outlasts on a runner whose Gradle cache is cold. With these values the
# retries wait 2, 4, 8 and 16 s. Gradle only retries what it classifies as transient (socket
# errors, timeouts, server errors), so a genuinely missing artifact still fails at once.
#
# Written to the Gradle user home rather than the project: the consumer's gradle.properties
# stays untouched, and setup-gradle caches only caches/ and notifications/, so the setting
# never outlives the job.
#
# Usage: bash gradle-download-retries.sh

set -euo pipefail

props="${GRADLE_USER_HOME:-$HOME/.gradle}/gradle.properties"
mkdir -p "$(dirname "$props")"

if ! grep -qs '^systemProp\.org\.gradle\.internal\.repository\.max\.retries=' "$props"; then
  # Leading newline: an existing file may not end with one, and the first key would be glued
  # onto its last line.
  printf '\n%s\n%s\n' \
    'systemProp.org.gradle.internal.repository.max.retries=5' \
    'systemProp.org.gradle.internal.repository.initial.backoff=2000' >>"$props"
fi
