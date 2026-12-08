#!/usr/bin/env bash
#
# Runs the release workflow's publication-routing init script against a REAL Gradle build.
#
# The script is read out of common-java-gradle-release.yml rather than kept beside this test, so
# what runs here is the same text the workflow writes — a copy would drift.
#
# The fixture publishes to file:// repositories, so the routing tasks execute for real instead of
# being inspected. That is the only way to catch the failure this test exists for: disabling a
# publish task does NOT drop its dependencies, so an aggregate over ALL publications still pulls
# the signing task of a publication it will not publish, and that task dies for want of a key.
# A --dry-run or an `enabled` check passes straight through that.
#
# Usage: bash .github/scripts/test/publication-routing-fixture.sh   (from the repo root)

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
WORKFLOW="$root/.github/workflows/common-java-gradle-release.yml"
GRADLEW="$here/fixture-plugin/gradlew"
[ -f "$WORKFLOW" ] || { echo "common-java-gradle-release.yml not found"; exit 1; }
[ -x "$GRADLEW" ] || { echo "no gradle wrapper at $GRADLEW"; exit 1; }

pass=0; fail=0
tmp="$(mktemp -d)"
INIT="$tmp/publication-routing.init.gradle"

# The heredoc body of the routing step. Groovy ignores leading whitespace, so the YAML block
# indentation is left in place rather than guessed at. The opening marker is matched exactly once
# and anchored on <<'GRADLE': `<<` is also a Groovy operator, so a looser match eats body lines.
awk '
  /- name: Prepare publication routing init script/ { instep = 1; next }
  instep && !inbody && /<<.GRADLE./ { inbody = 1; next }
  inbody && $1 == "GRADLE" { exit }
  inbody { print }
' "$WORKFLOW" > "$INIT"
[ -s "$INIT" ]; rc=$?
if [ "$rc" != 0 ]; then
  echo "FAIL  could not extract the init script from $WORKFLOW (step renamed, or the heredoc changed)"
  exit 1
fi
# Braces must balance. A generic completeness check, rather than markers pinned to the current
# implementation: the extractor once matched `<<` loosely and silently ate a body line containing
# the Groovy left-shift operator, and the script still parsed.
opens="$(tr -cd '{' < "$INIT" | wc -c | tr -d ' ')"
closes="$(tr -cd '}' < "$INIT" | wc -c | tr -d ' ')"
if [ "$opens" != "$closes" ] || ! grep -qF 'publishSelectedPublicationsToGitHubPackages' "$INIT"; then
  echo "FAIL  extracted init script looks incomplete (braces $opens/$closes) — the extractor dropped a line or read the wrong heredoc"
  sed 's/^/    /' "$INIT"
  exit 1
fi

# Two publications and two repositories, so all four routing pairings exist. libJava is signed,
# because that is what puts a signing task on the graph of anything depending on its publish task
# — the regression being guarded against. `required = false` keeps it from failing the runs where
# libJava is SUPPOSED to publish; the GitHub Packages assertions check the task never appears at
# all, which is the condition that actually broke.
#
# The fixture also carries a buildSrc, because an init script applies to that build too and it
# publishes nothing: without a guard the routing check fails there before the real build runs.
# Every assertion below therefore exercises that path.
fixture="$tmp/fixture"
mkdir -p "$fixture/sub" "$fixture/buildSrc/src/main/groovy"
cat > "$fixture/buildSrc/build.gradle" <<'G'
plugins { id 'groovy-gradle-plugin' }
G
cat > "$fixture/settings.gradle" <<'G'
rootProject.name = 'routing-root'
include 'sub'
G
cat > "$fixture/build.gradle" <<'G'
allprojects {
    apply plugin: 'java'
    apply plugin: 'maven-publish'
    apply plugin: 'signing'
    group = "org.fixture.${project.name}"
    version = '9.9.9-fixture'
    publishing {
        publications {
            register('libJava', MavenPublication) { from components.java }
            register('fatJava', MavenPublication) {
                artifactId = "${project.name}-fat"
                artifact(tasks.jar) { classifier = 'all' }
            }
        }
        repositories {
            maven { name = 'GitHubPackages'; url = uri("${rootDir}/out-github") }
            maven { name = 'sonatype';       url = uri("${rootDir}/out-sonatype") }
        }
    }
    signing {
        required = false
        sign(publishing.publications['libJava'])
    }
}
G

# The workflow supplies the override as a URL, so a case can point it at a file:// destination
# and watch where the artifacts actually land.
HUB_URL=""

# route <publications> <task> [extra args] -> Gradle output in $tmp/log
route() {
  local pubs="$1" task="$2"; shift 2
  rm -rf "$fixture/out-github" "$fixture/out-sonatype" "$fixture/out-hub"
  ( cd "$here/fixture-plugin" && OCTOPUS_GITHUB_PACKAGES_PUBLICATIONS="$pubs" \
      OCTOPUS_GITHUB_PACKAGES_URL="$HUB_URL" \
      ./gradlew --project-dir "$fixture" "$task" --init-script "$INIT" \
      -Dorg.gradle.configureondemand=false -Dorg.gradle.configuration-cache=false "$@" \
  ) > "$tmp/log" 2>&1
}

# check <name> <what-it-means-if-it-failed> — reads the status of the preceding command.
check() {
  local rc=$?
  if [ "$rc" = "0" ]; then echo "PASS  $1"; pass=$((pass+1)); else
    echo "FAIL  $1 ($2)"; fail=$((fail+1))
    echo "--- github repo:";   (cd "$fixture" && find out-github -type f 2>/dev/null | sort | sed 's/^/    /')
    echo "--- sonatype repo:"; (cd "$fixture" && find out-sonatype -type f 2>/dev/null | sort | sed 's/^/    /')
    echo "--- hub repo:";      (cd "$fixture" && find out-hub -type f 2>/dev/null | sort | sed 's/^/    /')
    echo "--- log tail:"; tail -n 25 "$tmp/log" | sed 's/^/    /'
  fi
}

echo "-- the selected publication, and only it, reaches GitHub Packages ---------"
route ":fatJava, :sub:fatJava" publishSelectedPublicationsToGitHubPackages
check "publishes without touching the unselected publication" \
  "this is the signing regression: an aggregate over ALL publications pulls libJava's sign task, which has no key"

[ -f "$fixture/out-github/org/fixture/routing-root/routing-root-fat/9.9.9-fixture/routing-root-fat-9.9.9-fixture-all.jar" ]; check \
  "uploads the selected publication's artifact" "the fat jar did not reach the GitHub Packages repository"
[ -f "$fixture/out-github/org/fixture/sub/sub-fat/9.9.9-fixture/sub-fat-9.9.9-fixture-all.jar" ]; check \
  "covers SUBPROJECTS too" "a subproject's publication was not routed — a hook walking only the root project would do this"
! find "$fixture/out-github" -name 'routing-root-9.9.9-fixture*' | grep -q .; check \
  "does not upload the unselected publication" "libJava reached GitHub Packages, where two publications sharing a coordinate collide on the POM"
! grep -q 'Task :signLibJavaPublication' "$tmp/log"; check \
  "never puts the unselected publication's signing task on the graph" \
  "signLibJavaPublication entered the graph — disabling a publish task does not drop its dependencies, and that task has no key in the release step"

echo "-- the selected publication is blocked from every other repository --------"
route ":fatJava, :sub:fatJava" publishAllPublicationsToSonatypeRepository
check "publishes to Sonatype with the fat publication disabled" "the Sonatype side failed outright"
! find "$fixture/out-sonatype" -name '*-all.jar' | grep -q .; check \
  "keeps the fat jar off Sonatype" "the fat jar reached the Sonatype repository — the one thing the routing exists to prevent"
[ -f "$fixture/out-sonatype/org/fixture/routing-root/routing-root/9.9.9-fixture/routing-root-9.9.9-fixture.jar" ]; check \
  "still publishes the thin jar to Sonatype" "the ordinary publication stopped working"

echo "-- a shared registry redirects the routed publication --------------------"
# The assertion that matters is not that the artifact reached the override, but that it STOPPED
# reaching the declared URL: written to both, a migrating repository publishes one version twice.
HUB_URL="$fixture/out-hub"
route ":fatJava, :sub:fatJava" publishSelectedPublicationsToGitHubPackages
check "publishes with the destination overridden" "the override broke the publish outright"
[ -f "$fixture/out-hub/org/fixture/routing-root/routing-root-fat/9.9.9-fixture/routing-root-fat-9.9.9-fixture-all.jar" ]; check \
  "sends the routed artifact to the shared registry" "the fat jar did not reach the overridden destination"
[ -f "$fixture/out-hub/org/fixture/sub/sub-fat/9.9.9-fixture/sub-fat-9.9.9-fixture-all.jar" ]; check \
  "redirects SUBPROJECTS too" "a subproject kept publishing to the URL its build script declared"
[ ! -d "$fixture/out-github" ] || ! find "$fixture/out-github" -type f | grep -q .; check \
  "writes nothing to the URL the build script declared" \
  "the artifact reached both destinations — a migrating repository would publish the same version twice"
! find "$fixture/out-hub" -name 'routing-root-9.9.9-fixture.jar' 2>/dev/null | grep -q .; check \
  "still routes only the selected publication" "an unselected publication followed the override to the shared registry"
HUB_URL=""

route ":fatJava, :sub:fatJava" publishSelectedPublicationsToGitHubPackages
[ -f "$fixture/out-github/org/fixture/routing-root/routing-root-fat/9.9.9-fixture/routing-root-fat-9.9.9-fixture-all.jar" ]; check \
  "falls back to the declared URL when no shared registry is named" \
  "a blank override changed the destination, so every repository that has not migrated would break"

echo "-- every mismatch in a selector is a named error --------------------------"
route ":fatJvaTypo" publishSelectedPublicationsToGitHubPackages
[ $? -ne 0 ] && grep -q "declares no publication named" "$tmp/log"; check \
  "rejects an unknown publication name" "an unmatched name published nothing and said nothing, which is the silent failure this replaced"
route "fatJava" publishSelectedPublicationsToGitHubPackages
[ $? -ne 0 ] && grep -q 'is not project-qualified' "$tmp/log"; check \
  "rejects a bare, unqualified name" \
  "a bare name was accepted, so the project is inferred again and the silence qualification removes is back"
route ":nosuch:fatJava" publishSelectedPublicationsToGitHubPackages
[ $? -ne 0 ] && grep -q 'does not have' "$tmp/log"; check \
  "rejects an unknown project path" "a selector naming a project this build does not have was accepted"
route ":sub:nosuch" publishSelectedPublicationsToGitHubPackages
[ $? -ne 0 ] && grep -q "declares no publication named" "$tmp/log"; check \
  "rejects a publication the named project does not declare" "the publication name went unchecked against the named project"
route ":" publishSelectedPublicationsToGitHubPackages
[ $? -ne 0 ] && grep -q 'names no publication' "$tmp/log"; check \
  "rejects a selector naming only a project" "a selector with nothing after the last colon was accepted"

echo "-- a blank input is a no-op ----------------------------------------------"
# Every repository that does not use this input gets the init script anyway, so it must change
# nothing for them.
route "" publishAllPublicationsToSonatypeRepository
check "leaves an unrelated build alone" "the init script broke a build that names no publications"
[ -f "$fixture/out-sonatype/org/fixture/routing-root/routing-root-fat/9.9.9-fixture/routing-root-fat-9.9.9-fixture-all.jar" ]; check \
  "disables nothing when no publications are named" "a publication was disabled despite a blank input"

echo "-- the Central guard does not see a routed publication --------------------"
# The guard publishes to mavenLocal and inspects what lands there, so a publication bound for
# GitHub Packages must not appear — otherwise it needs a fat-jar-publication-allowlist entry, and
# that list is keyed by artifactId, which the thin and fat publications of one module share.
guard="$tmp/guard-m2"
rm -rf "$guard"
( cd "$here/fixture-plugin" && OCTOPUS_GITHUB_PACKAGES_PUBLICATIONS=":fatJava, :sub:fatJava" \
    ./gradlew --project-dir "$fixture" publishToMavenLocal -Dmaven.repo.local="$guard" \
    --init-script "$INIT" \
    -Dorg.gradle.configureondemand=false -Dorg.gradle.configuration-cache=false \
) > "$tmp/log" 2>&1
check "publishes to mavenLocal with a publication routed away" "the guard's own invocation broke"
! find "$guard" -name '*-all.jar' 2>/dev/null | grep -q .; check \
  "keeps a routed publication out of the guard's view" \
  "the fat jar reached mavenLocal, so the guard counts it against Central and demands an allowlist entry"
find "$guard" -name 'routing-root-9.9.9-fixture.jar' 2>/dev/null | grep -q .; check \
  "still shows the Central-bound publication to the guard" \
  "the thin jar vanished too, so the guard would inspect nothing and pass everything"

echo "-- a project without a GitHubPackages repository keeps its own targets ----"
# A publication name is not unique across a multi-project build — every ORMS module declares one
# called `maven`. Matching a name globally disabled the namesake in a project with no GitHub
# target, which published it NOWHERE and reported nothing. The fixture above is symmetric, so it
# cannot see that; this one gives the subproject no GitHubPackages repository.
asym="$tmp/asym"
mkdir -p "$asym/sub"
cat > "$asym/settings.gradle" <<'G'
rootProject.name = 'asym-root'
include 'sub'
G
cat > "$asym/build.gradle" <<'G'
allprojects {
    apply plugin: 'java'
    apply plugin: 'maven-publish'
    group = "org.asym.${project.name}"
    version = '9.9.9-fixture'
    publishing {
        publications {
            register('libJava', MavenPublication) { from components.java }
            register('fatJava', MavenPublication) {
                artifactId = "${project.name}-fat"
                artifact(tasks.jar) { classifier = 'all' }
            }
        }
        repositories { maven { name = 'sonatype'; url = uri("${rootDir}/out-sonatype") } }
    }
}
// Only the ROOT can publish to GitHub Packages.
publishing.repositories {
    maven { name = 'GitHubPackages'; url = uri("${rootDir}/out-github") }
}
G

asym_run() {
  rm -rf "$asym/out-github" "$asym/out-sonatype"
  ( cd "$here/fixture-plugin" && OCTOPUS_GITHUB_PACKAGES_PUBLICATIONS=":fatJava" \
      ./gradlew --project-dir "$asym" "$1" --init-script "$INIT" \
      -Dorg.gradle.configureondemand=false -Dorg.gradle.configuration-cache=false \
  ) > "$tmp/log" 2>&1
}

asym_run publishAllPublicationsToSonatypeRepository
check "publishes to Sonatype in an asymmetric build" "the Sonatype side failed outright"
[ -f "$asym/out-sonatype/org/asym/sub/sub-fat/9.9.9-fixture/sub-fat-9.9.9-fixture-all.jar" ]; check \
  "leaves a namesake publication alone where it has no GitHub target" \
  "the subproject's fatJava was disabled for Sonatype and has no GitHub target either, so it publishes NOWHERE"
! find "$asym/out-sonatype" -path '*asym-root*' -name '*-all.jar' 2>/dev/null | grep -q .; check \
  "still keeps the routed project's fat jar off Sonatype" "the root fat jar reached Sonatype"

asym_run publishSelectedPublicationsToGitHubPackages
check "publishes to GitHub Packages in an asymmetric build" "the aggregate task failed"

# The case qualification exists for. Under the old inference this selector matched nothing and
# said nothing; the subproject then published to neither registry.
( cd "$here/fixture-plugin" && OCTOPUS_GITHUB_PACKAGES_PUBLICATIONS=":sub:fatJava" \
    ./gradlew --project-dir "$asym" publishSelectedPublicationsToGitHubPackages --init-script "$INIT" \
    -Dorg.gradle.configureondemand=false -Dorg.gradle.configuration-cache=false \
) > "$tmp/log" 2>&1
[ $? -ne 0 ] && grep -q "declares no repository named" "$tmp/log"; check \
  "rejects a project that declares no GitHubPackages repository" \
  "the selector was accepted for a project with nowhere to publish to, which is the silence qualification removes"
[ -f "$asym/out-github/org/asym/asym-root/asym-root-fat/9.9.9-fixture/asym-root-fat-9.9.9-fixture-all.jar" ]; check \
  "routes the fat jar of the project that has a GitHub target" "the root fat jar did not reach GitHub Packages"
[ "$(find "$asym/out-github" -name '*-all.jar' 2>/dev/null | wc -l | tr -d ' ')" = "1" ]; check \
  "routes only that project's fat jar" "more than one fat jar reached GitHub Packages"

echo "-- a routed publication that is signed needs the signing key -------------"
# Signing a publication puts a Sign task on its publish task's graph, and signing is required by
# default for a non-SNAPSHOT version. So the release step must supply the GPG key exactly as the
# Sonatype step does; without it the publish dies on "no configured signatory" AFTER the routing
# has done everything right. The main fixture cannot see this: it signs the publication that is
# NOT routed, with required = false.
signed="$tmp/signed"
mkdir -p "$signed"
cat > "$signed/settings.gradle" <<'G'
rootProject.name = 'signed-fat'
G
cat > "$signed/build.gradle" <<'G'
apply plugin: 'java'
apply plugin: 'maven-publish'
apply plugin: 'signing'
group = 'org.signed'
version = '9.9.9-fixture'
publishing {
    publications {
        register('fatJava', MavenPublication) {
            artifactId = 'signed-fat'
            artifact(tasks.jar) { classifier = 'all' }
        }
    }
    repositories { maven { name = 'GitHubPackages'; url = uri("${rootDir}/out-github") } }
}
// No `required = false`: this is the ordinary shape of a signed release publication.
signing { sign(publishing.publications['fatJava']) }
G
# --dry-run, because the point is which tasks reach the graph. Executing would need a real key,
# which is exactly what the workflow supplies and this fixture cannot.
( cd "$here/fixture-plugin" && OCTOPUS_GITHUB_PACKAGES_PUBLICATIONS=":fatJava" \
    ./gradlew --project-dir "$signed" publishSelectedPublicationsToGitHubPackages --dry-run \
    --init-script "$INIT" \
    -Dorg.gradle.configureondemand=false -Dorg.gradle.configuration-cache=false \
) > "$tmp/log" 2>&1
grep -q ':signFatJavaPublication' "$tmp/log"; check \
  "puts the Sign task on a routed publication's graph" \
  "the signing task did not appear, so this fixture is no longer testing the case it was written for"

# It is therefore the workflow step's job to pass the key. Read from the workflow, since that is
# the thing that runs.
awk '/- name: Publish to GitHub Packages/ { s = 1 }
     s && /^      - name:/ && !/Publish to GitHub Packages/ { exit }
     s { print }' "$WORKFLOW" > "$tmp/ghp-step"
# The step supplies the secrets under neutral names and sources export-signing-env.sh, which
# exports the Gradle-facing pair only when both are non-blank — an unset secret must NOT define
# them. So assert the mechanism, not the variable names.
grep -q 'SIGNING_KEY' "$tmp/ghp-step" && grep -q 'SIGNING_PASSPHRASE' "$tmp/ghp-step"; check \
  "passes the signing secrets to the GitHub Packages step" \
  "the step supplies neither secret, so a signed routed publication fails on 'no configured signatory'"
grep -q 'export-signing-env.sh' "$tmp/ghp-step"; check \
  "sources the signing environment script" \
  "without it the secrets never reach Gradle, whatever they are named"
! grep -q 'ORG_GRADLE_PROJECT_signing' "$tmp/ghp-step"; check \
  "does not map the secrets straight onto ORG_GRADLE_PROJECT_" \
  "an unset GitHub secret still creates the env entry, empty, and consumers read it with containsKey"

echo "-- the routing is validated even when nothing else runs Gradle -----------"
# With dry-run and publish-to-nexus=false, the preflight, the guard and both publishes are all
# skipped, so no other step loads the routing script and a misspelled name survives a green run.
# The validation step must therefore be gated on the input ALONE.
awk '/- name: Validate publication routing/ { s = 1 }
     s && /^      - name:/ && !/Validate publication routing/ { exit }
     s { print }' "$WORKFLOW" > "$tmp/validate-step"
[ -s "$tmp/validate-step" ]; check \
  "has a step that validates the routing" \
  "no 'Validate publication routing' step: a typo then survives a dry run with Central off"
grep -q 'publication-routing.init.gradle' "$tmp/validate-step"; check \
  "loads the routing script in that step" "the step exists but never applies the init script, so it checks nothing"
! grep -E '^        if:' "$tmp/validate-step" | grep -qE 'dry-run|publish-to-nexus'; check \
  "gates it on the input alone" \
  "the condition also depends on dry-run or publish-to-nexus, which are exactly the cases that skipped every other Gradle invocation"

# Validation must precede every step with an external side effect. It ran after the ghcr push
# once, so a typo in the input published an image and only then failed — which contradicts the
# guarantee the docs make. Line order in the file is the only thing that decides this.
validate_at=$(grep -n '^      - name: Validate publication routing' "$WORKFLOW" | cut -d: -f1)
for step in 'Log in to Docker Registry' 'Push to docker registry' 'Publish to Sonatype Nexus' \
            'Publish deployment via Central Portal' 'Publish to GitHub Packages'; do
  at=$(grep -n "^      - name: $step" "$WORKFLOW" | cut -d: -f1)
  [ -n "$at" ] && [ "$validate_at" -lt "$at" ]; check \
    "validates the routing before '$step'" \
    "validation is at line $validate_at, after '$step' at line ${at:-?}: a typo in the input reaches that side effect first"
done

echo "-- a finishing release lists exactly the files the routed publish uploads --"
# list-routed-files.init.gradle tells github-packages-presence.sh which files make a routed
# publication complete. The oracle is a real publish with the same environment: whatever Gradle
# writes into the version directory, minus the checksums the registry computes itself, is what
# the list must name — a classified jar, the Gradle module, sources, and a signature per file.
# The fat publication's group follows OCTOPUS_GITHUB_PACKAGES_URL, as octopus-test's does, so the
# list must be taken with the publish step's environment, not the preflight's.
LIST_INIT="$root/.github/scripts/list-routed-files.init.gradle"
oracle="$tmp/oracle"
mkdir -p "$oracle"
cat > "$oracle/settings.gradle" <<'G'
rootProject.name = 'oracle'
G
cat > "$oracle/build.gradle" <<'G'
apply plugin: 'java'
apply plugin: 'maven-publish'
apply plugin: 'signing'
group = 'org.oracle'
version = '9.9.9-fixture'
java { withSourcesJar() }
// Its own jar task, as a boot jar has: two publications signing one file collide on its .asc.
tasks.register('fatJar', Jar) { archiveClassifier = 'all'; from sourceSets.main.output }
publishing {
    publications {
        register('libJava', MavenPublication) { from components.java }
        register('fatJava', MavenPublication) {
            artifactId = 'oracle-fat'
            if (System.getenv('OCTOPUS_GITHUB_PACKAGES_URL')) { groupId = 'org.oracle.shared' }
            artifact(tasks.fatJar)
        }
    }
    repositories { maven { name = 'GitHubPackages'; url = uri("${rootDir}/out-github") } }
}
// Added once every project is evaluated, by the build's own callback, which runs after an init
// script's: a listing taken in a configuration callback would miss this jar.
gradle.projectsEvaluated {
    def late = tasks.create('lateJar', Jar) { archiveClassifier = 'late'; from sourceSets.main.output }
    publishing.publications.libJava.artifact(late)
}
// Signed whenever a key is given, as consumers do: with none, the Sign tasks exist but skip.
signing {
    required = false
    def key = findProperty('signingKey')
    if (key) { useInMemoryPgpKeys(key, findProperty('signingPassword')) }
    sign publishing.publications
}
G
export GNUPGHOME="$tmp/gnupg"; mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
gpg --batch --pinentry-mode loopback --passphrase fixture --quick-gen-key 'fixture <fixture@example.invalid>' rsa2048 sign never > "$tmp/gpg.log" 2>&1
SIGNING_KEY="$(gpg --batch --pinentry-mode loopback --passphrase fixture --armor --export-secret-keys 2>>"$tmp/gpg.log")"
[ -n "$SIGNING_KEY" ]; check "generates a signing key for the oracle" "gpg could not make a key: $(tail -n 3 "$tmp/gpg.log" | tr '\n' ' ')"

# oracle_run <hub url or ''> [nokey]: lists, then publishes, with the same environment.
oracle_run() {
  rm -rf "$oracle/out-github" "$oracle/out-hub" "$oracle/build"; : > "$tmp/routed"
  local -a envs=(OCTOPUS_GITHUB_PACKAGES_PUBLICATIONS=":libJava,:fatJava" OCTOPUS_GITHUB_PACKAGES_URL="$1")
  [ "${2:-}" = nokey ] || envs+=(ORG_GRADLE_PROJECT_signingKey="$SIGNING_KEY" ORG_GRADLE_PROJECT_signingPassword=fixture)
  ( cd "$here/fixture-plugin" && env "${envs[@]}" OCTOPUS_ROUTED_FILE="$tmp/routed" \
      ./gradlew --project-dir "$oracle" octopusListRoutedFiles -q --init-script "$INIT" --init-script "$LIST_INIT" \
      -Dorg.gradle.configureondemand=false -Dorg.gradle.configuration-cache=false \
    && env "${envs[@]}" ./gradlew --project-dir "$oracle" publishSelectedPublicationsToGitHubPackages \
      --init-script "$INIT" -Dorg.gradle.configureondemand=false -Dorg.gradle.configuration-cache=false \
  ) > "$tmp/log" 2>&1
}
# same_files <repo dir> <g:a:v>: the list's files for that coordinate == the files written there.
same_files() {
  local dir="$1" gav="$2" g a v
  IFS=: read -r g a v <<<"$gav"
  awk -F'\t' -v k="$gav" '$1 == k { n = split($3, f, " "); for (i = 1; i <= n; i++) print f[i] }' "$tmp/routed" | sort > "$tmp/listed"
  ( cd "$dir/$(printf '%s' "$g" | tr . /)/$a/$v" 2>/dev/null && ls ) | grep -vE '\.(md5|sha1|sha256|sha512)$' | sort > "$tmp/written"
  [ -s "$tmp/written" ] && cmp -s "$tmp/listed" "$tmp/written" || {
    echo "    listed:  $(tr '\n' ' ' < "$tmp/listed")"; echo "    written: $(tr '\n' ' ' < "$tmp/written")"; false; }
}

oracle_run ""
check "lists and publishes the routed publications" "the listing or the publish failed outright"
same_files "$oracle/out-github" org.oracle:oracle:9.9.9-fixture; check \
  "lists every file of a component publication: jar, pom, module, sources, signatures, and a jar the build adds late" \
  "the list differs from what Gradle uploaded, so a publish that died part-way could read as complete"
same_files "$oracle/out-github" org.oracle:oracle-fat:9.9.9-fixture; check \
  "lists every file of a classified publication" "the classified jar or its signature is missing from the list"
grep -q "^org.oracle:oracle-fat:9.9.9-fixture	file:.*/out-github/*	" "$tmp/routed"; check \
  "names the declared repository when no shared registry is set" "the URL column is not the declared GitHubPackages repository"
grep -q '	.* oracle-9.9.9-fixture-late.jar' "$tmp/routed"; check \
  "lists an artifact the build adds in its own projectsEvaluated" "the late jar is missing: the list was taken before the build finished configuring"
! grep -q '^!' "$tmp/routed"; check "reads every routed publication" "a publication was marked unreadable"

oracle_run "$oracle/out-hub"
same_files "$oracle/out-hub" org.oracle.shared:oracle-fat:9.9.9-fixture; check \
  "lists the coordinate the publish step's environment produces" \
  "the list used the group the build has without OCTOPUS_GITHUB_PACKAGES_URL, so the presence check would ask about the wrong coordinate"
grep -q "^org.oracle.shared:oracle-fat:9.9.9-fixture	file:.*/out-hub/*	" "$tmp/routed"; check \
  "names the shared registry the routing script points at" "the URL column is still the declared repository"

# Signing configured but no key: the Sign tasks skip, nothing is signed, and listing a signature
# anyway would make a complete publication read as partial.
oracle_run "" nokey
check "lists and publishes with signing configured but no key" "the unsigned run failed outright"
same_files "$oracle/out-github" org.oracle:oracle:9.9.9-fixture; check \
  "lists no signature when nothing is signed" "a .asc was listed that the publish never uploads"
unset GNUPGHOME

echo
echo "passed=$pass failed=$fail"
rm -rf "$tmp"
[ "$fail" -eq 0 ]
