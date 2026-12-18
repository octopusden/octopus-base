#!/usr/bin/env bash
#
# Runs .github/scripts/central-mirror.init.gradle against REAL Gradle builds and checks the
# repository lists it leaves behind, in every scope a build declares them in. Only local fixture dependencies are
# resolved, so no request reaches the mirror or Central; only the wrapper's distribution is
# downloaded.
#
#   - OCTOPUS_CENTRAL_MIRROR unset, or anything but "true": no list changes
#   - the mirror goes immediately before the first Maven Central or Plugin Portal repository,
#     and every repository the build declared stays, in its order
#   - an empty pluginManagement list becomes mirror + Plugin Portal (Gradle's default), and goes
#     back to the build's own list when the build declares one
#   - a list with no upstream repository is left alone
#   - FAIL_ON_PROJECT_REPOS builds still configure: the mirror goes into the settings list only
#   - from the Gradle user home's init.d, where CodeQL's autobuild finds it
#
# Usage: bash .github/scripts/test/central-mirror-fixture.sh   (from the repo root)
#   CENTRAL_MIRROR_FIXTURE_GRADLE_VERSIONS="7.6.4 8.14.3 9.8.0" to choose the Gradle versions.

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
INIT="$root/.github/scripts/central-mirror.init.gradle"
INSTALLER="$root/.github/scripts/central-mirror-gradle.sh"
WRAPPER_DIR="$here/fixture-plugin"
# The same versions as central-checksum-fixture.sh, so the job downloads no extra distribution.
VERSIONS="${CENTRAL_MIRROR_FIXTURE_GRADLE_VERSIONS:-8.14.3 9.8.0}"
for f in "$INIT" "$INSTALLER" "$WRAPPER_DIR/gradlew"; do
  [ -f "$f" ] || { echo "not found: $f"; exit 1; }
done

M=OctopusCentralMirror
C=MavenRepo
P='Gradle Central Plugin Repository'

real_guh="${GRADLE_USER_HOME:-$HOME/.gradle}"
mkdir -p "$real_guh/wrapper"

pass=0; fail=0
tmp="$(mktemp -d)"
cleanup() {
  for d in "$tmp"/*/; do
    [ -x "$d/gradlew" ] && for g in "$tmp"/guh-*; do
      (cd "$d" && GRADLE_USER_HOME="$g" ./gradlew --stop >/dev/null 2>&1)
    done
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

# Prints every repository list as "<scope>=<name>,<name>,..." once the build is configured.
PRINT="$tmp/print-repos.init.gradle"
cat > "$PRINT" <<'G'
def names = { repos -> repos.collect { it.name }.join(',') }
gradle.settingsEvaluated { s ->
    println "SBS=" + names(s.buildscript.repositories)
    println "PM=" + names(s.pluginManagement.repositories)
    println "DRM=" + names(s.dependencyResolutionManagement.repositories)
}
gradle.afterProject { p ->
    println "BS${p.path}=" + names(p.buildscript.repositories)
    println "PR${p.path}=" + names(p.repositories)
    p.repositories.withType(MavenArtifactRepository).each { r ->
        if (r.name == 'OctopusCentralMirror') {
            println "MIRROR_URL=${r.url}"
        }
    }
}
G

# project <name> -- a build directory with the fixture's wrapper; settings/build files are
# written by the caller.
project() {
  local d="$tmp/$1"
  mkdir -p "$d/gradle/wrapper"
  cp "$WRAPPER_DIR/gradlew" "$d/gradlew"
  cp "$WRAPPER_DIR/gradle/wrapper/gradle-wrapper.jar" "$d/gradle/wrapper/"
  printf 'distributionUrl=https\\://services.gradle.org/distributions/gradle-%s-bin.zip\n' "$version" \
    > "$d/gradle/wrapper/gradle-wrapper.properties"
  mkdir -p "$d/.github"
  for scope in plugins settings settings-buildscript project: project:sub buildscript: buildscript:sub; do
    echo "$scope org.public"
  done > "$d/.github/central-mirror-groups.txt"
  : > "$d/build.gradle"
  echo "$d"
}

# run <dir> <OCTOPUS_CENTRAL_MIRROR value or -> [gradle args...] -> output in $tmp/log
run() {
  local d="$1" env="$2"; shift 2
  local envs=()
  [ "$env" != "-" ] && envs=(OCTOPUS_CENTRAL_MIRROR="$env")
  ( cd "$d" && env -u OCTOPUS_CENTRAL_MIRROR GRADLE_USER_HOME="$guh" ${envs[@]+"${envs[@]}"} ./gradlew help --init-script "$INIT" \
      --init-script "$PRINT" -Dorg.gradle.configuration-cache=false "$@" ) > "$tmp/log" 2>&1
}

# has <scope> <expected comma-separated list>
has() { grep -qxF "$1=$2" "$tmp/log"; }

check() {
  local rc=$?
  if [ "$rc" = "0" ]; then echo "PASS  $1"; pass=$((pass+1)); else
    echo "FAIL  $1 ($2)"; fail=$((fail+1))
    echo "--- lists:"; grep -E '^[A-Z]+[:A-Za-z]*=' "$tmp/log" | sed 's/^/    /'
    echo "--- log tail:"; tail -n 25 "$tmp/log" | sed 's/^/    /'
  fi
}

for version in $VERSIONS; do
  echo "-- Gradle $version -----------------------------------------------------"
  # A private Gradle user home, sharing only the downloaded distributions: init scripts in the
  # caller's own user home must not take part.
  guh="$tmp/guh-$version"
  mkdir -p "$guh"
  ln -sfn "$real_guh/wrapper" "$guh/wrapper"

  # The common consumer: no pluginManagement, Central in buildscript and in the project, behind
  # private sources and ahead of the Plugin Portal.
  d="$(project "default-$version")"
  echo "rootProject.name = 'fixture'" > "$d/settings.gradle"
  cat > "$d/build.gradle" <<'G'
buildscript { repositories { mavenCentral() } }
repositories {
    mavenLocal()
    maven { name = 'GitHubPackages'; url = 'https://maven.pkg.github.com/octopusden/octopus-maven-packages' }
    mavenCentral()
    gradlePluginPortal()
}
G
  run "$d" -
  has PM "" && has "BS:" "$C" && has "PR:" "MavenLocal,GitHubPackages,$C,$P" && ! grep -q "$M\|Central mirror:" "$tmp/log"; check \
    "switch off (variable unset): every list is the build's own" "the init script acted without OCTOPUS_CENTRAL_MIRROR=true"
  run "$d" 1
  has PM "" && has "PR:" "MavenLocal,GitHubPackages,$C,$P" && ! grep -q "$M" "$tmp/log"; check \
    "switch off (variable not 'true'): every list is the build's own" "the init script acted on a value other than 'true'"

  run "$d" true
  has "PR:" "MavenLocal,GitHubPackages,$M,$C,$P"; check \
    "project: mirror right before Central, private sources first, Plugin Portal kept" "wrong project list"
  has "BS:" "$M,$C"; check "buildscript: mirror before Central" "wrong buildscript list"
  has PM "$M,$P"; check \
    "empty pluginManagement: mirror, then the Plugin Portal Gradle would have used" "wrong pluginManagement list"
  has SBS "" && has DRM ""; check \
    "lists the build left empty and that need no default stay empty" "a list gained a repository"
  grep -qxF "MIRROR_URL=https://maven-central.storage-download.googleapis.com/maven2/" "$tmp/log"; check \
    "the mirror is Google's, over HTTPS" "wrong mirror URL"
  grep -q "Central mirror: .* before $C in repositories of :" "$tmp/log" \
    && grep -q "Central mirror: .* before $P in pluginManagement" "$tmp/log"; check \
    "it says where it put the mirror" "no lifecycle line"

  # A pluginManagement list of the build's own, with the portal in it; another with no upstream.
  d="$(project "pm-$version")"
  cat > "$d/settings.gradle" <<'G'
pluginManagement { repositories { mavenLocal(); gradlePluginPortal() } }
rootProject.name = 'fixture'
G
  run "$d" true
  has PM "MavenLocal,$M,$P"; check \
    "declared pluginManagement: the stand-ins go, the mirror goes before the portal" "wrong pluginManagement list"
  cat > "$d/settings.gradle" <<'G'
pluginManagement { repositories { maven { name = 'Internal'; url = 'https://example.org/m2' } } }
rootProject.name = 'fixture'
G
  echo "repositories { maven { name = 'Internal'; url = 'https://example.org/m2' } }" > "$d/build.gradle"
  run "$d" true
  has PM "Internal" && has "PR:" "Internal"; check \
    "a list with no upstream repository is left alone" "the mirror was added to a list without Central"

  # Central by its URL rather than mavenCentral(); a subproject with lists of its own.
  d="$(project "multi-$version")"
  printf "rootProject.name = 'fixture'\ninclude 'sub'\n" > "$d/settings.gradle"
  mkdir -p "$d/sub"
  echo "repositories { maven { name = 'Repo1'; url = 'https://repo1.maven.org/maven2/' } }" > "$d/build.gradle"
  echo "repositories { mavenLocal(); mavenCentral() }" > "$d/sub/build.gradle"
  run "$d" true
  has "PR:" "$M,Repo1" && has "PR:sub" "MavenLocal,$M,$C"; check \
    "Central by URL, and every project of a multi-project build" "wrong project lists"

  # Settings-level repositories under FAIL_ON_PROJECT_REPOS: one project repository would fail
  # the build, so the mirror must go into the settings list only.
  d="$(project "drm-$version")"
  cat > "$d/settings.gradle" <<'G'
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories { google(); mavenCentral() }
}
rootProject.name = 'fixture'
include 'sub'
G
  mkdir -p "$d/sub"; : > "$d/sub/build.gradle"
  echo "plugins { id 'java' }" > "$d/build.gradle"
  run "$d" true
  rc=$?
  [ "$rc" = 0 ] && has DRM "Google,$M,$C" && has "PR:" "" && has "PR:sub" ""; check \
    "FAIL_ON_PROJECT_REPOS: mirror in the settings list, none in a project, build configures" \
    "a project repository was added, or the settings list is wrong"

  d="$(project "filters-$version")"
  echo "rootProject.name = 'filters'" > "$d/settings.gradle"
  echo "repositories { mavenCentral() }" > "$d/build.gradle"
  : > "$d/.github/central-mirror-groups.txt"
  run "$d" true && has "PR:" "$C" && has PM ""; check "no policy leaves repositories alone" "unexpected mirror"
  printf 'project: org.public\nplugins org.example\n' > "$d/.github/central-mirror-groups.txt"
  for group in public example; do
    dir="$d/mirror/org/$group/lib/1"
    mkdir -p "$dir"
    echo "<project><modelVersion>4.0.0</modelVersion><groupId>org.$group</groupId><artifactId>lib</artifactId><version>1</version></project>" > "$dir/lib-1.pom"
    : > "$dir/lib-1.jar"
  done
  cat > "$d/build.gradle" <<'G'
repositories { mavenCentral { content { excludeGroup 'org.example' } } }
repositories.getByName('OctopusCentralMirror').url = uri('mirror')
configurations { permitted; blocked }
dependencies { permitted 'org.public:lib:1'; blocked 'org.example:lib:1' }
tasks.register('verifyFilter') {
    doLast {
        assert configurations.permitted.singleFile == file('mirror/org/public/lib/1/lib-1.jar')
        assert configurations.blocked.incoming.artifactView { lenient true }.files.files.empty
    }
}
G
  run "$d" true --offline verifyFilter; check "excluded group stays out of project mirror" "filter failed"

  # The way the workflows install it: into the Gradle user home's init.d, which is also where
  # the Gradle that CodeQL's autobuild starts reads it.
  d="$tmp/default-$version"
  : > "$tmp/github_env"
  GRADLE_USER_HOME="$guh" GITHUB_ENV="$tmp/github_env" bash "$INSTALLER" > /dev/null
  ( cd "$d" && GRADLE_USER_HOME="$guh" OCTOPUS_CENTRAL_MIRROR=true ./gradlew help --init-script "$PRINT" \
      -Dorg.gradle.configuration-cache=false ) > "$tmp/log" 2>&1
  has "PR:" "MavenLocal,GitHubPackages,$M,$C,$P" && has PM "$M,$P"; check \
    "installed into init.d, it applies with no --init-script" "init.d was not read"
  ( cd "$d" && GRADLE_USER_HOME="$guh" ./gradlew --stop >/dev/null 2>&1 )
done

echo
echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
