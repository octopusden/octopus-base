#!/usr/bin/env bash
# Print the general advice first, even if Gradle or the registry is unavailable.
if [[ ${1:-} == diagnose ]]; then
  if [[ $HAS_CENTRAL != true ]]; then
    advice="Fix the GitHub Packages error above. Retry the same version and commit. Manual uploads must set scm/tag in each POM to the original commit."
  elif [[ $RELEASE_FLOW == hybrid && -n ${RESUME_ID:-} ]]; then
    advice="$BUILD_VERSION is on Maven Central. Fix the error above and restart with the same version and commit. Leave resume-deployment-id empty."
  elif [[ $RELEASE_FLOW == hybrid ]]; then
    advice="$BUILD_VERSION is on Maven Central. Fix the error above and re-run failed jobs or restart with the same version and commit. Without a tag, release or newer version, the run can finish without uploading to Central again. Do not bump the version."
  else
    advice="$BUILD_VERSION is on Maven Central. Repair GitHub Packages manually, then run recover-release.sh for the original commit. It does not publish packages. Do not restart the public release."
  fi
  echo "::warning title=GitHub Packages publish failed::$advice Check the registry manually if the inspection below fails."
fi
# A Central POM cannot identify the contents of a separately repaired package.
export VERIFY_PACKAGES_SHA=true
set -euo pipefail
. .octopus-base-helper/.github/scripts/export-signing-env.sh
rm -f "$ROUTED_FILE"
# A listing that fails leaves no file, and the check below refuses to guess.
OCTOPUS_ROUTED_FILE="$ROUTED_FILE" ./gradlew octopusListRoutedFiles -q \
  --init-script "$RUNNER_TEMP/publication-routing.init.gradle" \
  --init-script .octopus-base-helper/.github/scripts/list-routed-files.init.gradle \
  -Dorg.gradle.configureondemand=false -Dorg.gradle.configuration-cache=false \
  -PbuildVersion="$BUILD_VERSION" -Pversion="$BUILD_VERSION" || {
  echo '::warning::Cannot list routed files. Inspect GitHub Packages before retrying.'
  exit 1
}
bash .octopus-base-helper/.github/scripts/github-packages-presence.sh
