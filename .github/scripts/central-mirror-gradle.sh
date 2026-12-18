#!/usr/bin/env bash
#
# Makes every Gradle build later in the job resolve from Google's mirror of Maven Central before
# Central itself (resolve-from-central-mirror). See central-mirror.init.gradle for what the init
# script does to each repository list.
#
# The init script goes into the Gradle user home's init.d rather than onto a command line, so it
# also reaches the Gradle that CodeQL's autobuild starts, and the one dependency-submission starts.
# It acts only while OCTOPUS_CENTRAL_MIRROR=true, which this writes to GITHUB_ENV: the variable
# ends with the job, so a file left in init.d on a reused self-hosted runner does nothing in a
# later job that did not ask for the mirror, a release in particular.
#
# Usage: bash central-mirror-gradle.sh

set -euo pipefail

: "${GITHUB_ENV:?GITHUB_ENV is not set; this runs as a workflow step}"
src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/central-mirror.init.gradle"
dir="${GRADLE_USER_HOME:-$HOME/.gradle}/init.d"
mkdir -p "$dir"
cp "$src" "$dir/octopus-central-mirror.init.gradle"

echo "OCTOPUS_CENTRAL_MIRROR=true" >> "$GITHUB_ENV"
echo "Central mirror: Gradle init script installed in $dir; later steps resolve from the mirror before Maven Central."
