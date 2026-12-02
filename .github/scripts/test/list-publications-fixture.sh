#!/usr/bin/env bash
#
# Runs .github/scripts/list-publications.init.gradle against a REAL Gradle build and checks
# what it lists. The bash side of the preflight is covered by stubs; this is the half that
# cannot be stubbed, and it is the half that decides whether the check does anything at all —
# a silently empty coordinate file disables the preflight without failing anything.
#
# The fixture is the minimal plugin build in fixture-plugin/: it applies java-gradle-plugin,
# which creates its plugin MARKER publication inside its own `afterEvaluate`. That is the
# case a hook running any earlier would miss, and the marker is a real Central coordinate.
#
# Usage: bash .github/scripts/test/list-publications-fixture.sh   (from the repo root)

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
INIT="$root/.github/scripts/list-publications.init.gradle"
FIXTURE="$here/fixture-plugin"
[ -f "$INIT" ] || { echo "list-publications.init.gradle not found"; exit 1; }
[ -x "$FIXTURE/gradlew" ] || { echo "fixture build not found at $FIXTURE"; exit 1; }

pass=0; fail=0
tmp="$(mktemp -d)"

# list <wanted-version> <version-the-build-is-at> [extra gradle args...]
#   -> coordinates in $tmp/coords, Gradle output in $tmp/log
#
# The two versions are separate arguments because the interesting case is when they DIFFER:
# a subproject whose build script pins its own version ignores the release's -Pversion, and
# its publication must not be checked against Central under the release version. Passing one
# version for both would make that case untestable — the publications would always match.
list() {
  local want="$1" built="$2"; shift 2
  : > "$tmp/coords"
  ( cd "$FIXTURE" && OCTOPUS_COORDS_FILE="$tmp/coords" OCTOPUS_RELEASE_VERSION="$want" \
      ./gradlew help -q --init-script "$INIT" \
      -Dorg.gradle.configureondemand=false -Dorg.gradle.configuration-cache=false \
      -Pnexus=true -PbuildVersion="$built" -Pversion="$built" "$@" ) > "$tmp/log" 2>&1
}

# check <name> <what-it-means-if-it-failed>
# Reads the exit status of the command that ran immediately before the call, so a check
# reads as `<condition>; check "name" "meaning"` with no status threading at the call site.
check() {
  local rc=$?
  if [ "$rc" = "0" ]; then echo "PASS  $1"; pass=$((pass+1)); else
    echo "FAIL  $1 ($2)"; fail=$((fail+1))
    echo "--- coords:"; sed 's/^/    /' "$tmp/coords"
    echo "--- log tail:"; tail -n 25 "$tmp/log" | sed 's/^/    /'
  fi
}

echo "-- publications at the release version ------------------------------------"
list 9.9.9-fixture 9.9.9-fixture
grep -qxF 'org.fixture:fixture-plugin' "$tmp/coords"; check \
  "lists the library publication" "main publication missing"
grep -qxF 'org.fixture.demo:org.fixture.demo.gradle.plugin' "$tmp/coords"; check \
  "lists the plugin marker publication" "marker publication missing — a hook that runs before java-gradle-plugin's afterEvaluate would do this"
! grep -q ':.*:' "$tmp/coords"; check \
  "writes group:artifact, with no version attached" "a line carries a version, which central-preflight.sh would refuse"
[ "$(sort -u "$tmp/coords" | wc -l)" = "$(wc -l < "$tmp/coords")" ]; check \
  "writes no duplicates" "the coordinate set is not deduplicated"

echo "-- a multi-project build --------------------------------------------------"
# Generated rather than reusing fixture-plugin/, which is single-project: with only a root
# project, `allprojects` and `[rootProject]` are the same thing, so the traversal the release
# workflow depends on is untested. On a real consumer that difference means every subproject's
# publications go unchecked — silently, because the check fails open.
multi="$tmp/multi"
mkdir -p "$multi/sub"
cat > "$multi/settings.gradle" <<'G'
rootProject.name = 'fixture-root'
include 'sub'
G
cat > "$multi/build.gradle" <<'G'
allprojects {
    apply plugin: 'maven-publish'
    apply plugin: 'ivy-publish'
    group = "org.fixture.${project.name}"
    version = project.property('fixtureVersion')
    publishing {
        publications {
            register(project.name, MavenPublication) { }
            // Same coordinates as the one above. The listing must collapse them, or the
            // "writes no duplicates" assertion is describing an input that never occurs.
            register("${project.name}Twin", MavenPublication) {
                groupId = "org.fixture.${project.name}"
                artifactId = project.name
            }
            // Pinned to another version, so it is NOT part of what this release uploads.
            // Filtering on the PROJECT's version instead of the PUBLICATION's would list it.
            register("${project.name}Pinned", MavenPublication) {
                artifactId = "${project.name}-pinned"
                version = '0.0.1-pinned'
            }
            // Not a Maven publication at all: it has no groupId, so a listing that does not
            // check the type reaches for one and dies, taking the whole check with it.
            register("${project.name}Ivy", IvyPublication) { }
        }
    }
}
G
: > "$tmp/coords"
( cd "$FIXTURE" && OCTOPUS_COORDS_FILE="$tmp/coords" OCTOPUS_RELEASE_VERSION=7.7.7 \
    ./gradlew --project-dir "$multi" help -q --init-script "$INIT" \
    -Dorg.gradle.configureondemand=false -Dorg.gradle.configuration-cache=false \
    -PfixtureVersion=7.7.7 ) > "$tmp/log" 2>&1

grep -qxF 'org.fixture.fixture-root:fixture-root' "$tmp/coords"; check \
  "lists the root project's publication" "root publication missing"
grep -qxF 'org.fixture.sub:sub' "$tmp/coords"; check \
  "lists a SUBPROJECT's publication" "subproject publication missing — a hook that walks only the root project would do this, and every subproject of every consumer would go unchecked"
! grep -q 'pinned' "$tmp/coords"; check \
  "excludes a publication pinned to another version" "a publication carrying its own version was listed under the release version — this is the direction that can produce a false 'all published' and stop a valid release"
[ "$(wc -l < "$tmp/coords" | tr -d ' ')" = "2" ]; check \
  "lists exactly the two coordinates this release would upload" "the line count is not 2, so a duplicate, the pinned publication or the Ivy publication leaked in"

echo "-- publications routed to GitHub Packages ---------------------------------"
# Same multi-project build. `:sub:subFat` is routed and shares group:artifact with the CENTRAL
# publication `:sub:sub`, as a thin and a fat jar do; `:sub:subExtra` is routed and has a
# coordinate of its own. The routed-only coordinate must go, the shared one must stay.
# The GitHubPackages repository is declared only in the projects named by -PghRepoIn, because
# whether a project declares one decides whether its selector routes anything at all.
cat >> "$multi/build.gradle" <<'G'
allprojects {
    if ((findProperty('ghRepoIn') ?: '').toString().split(',').contains(project.path)) {
        publishing.repositories { maven { name = 'GitHubPackages'; url = uri("${rootDir}/gh-packages") } }
    }
}
project(':sub') {
    publishing {
        publications {
            register('subFat', MavenPublication) { artifactId = 'sub' }
            register('subExtra', MavenPublication) { artifactId = 'sub-extra' }
        }
    }
}
G
routed_list() { # <selectors> [<projects declaring GitHubPackages>, default :sub]
  : > "$tmp/coords"; rm -f "$tmp/routed"
  ( cd "$FIXTURE" && OCTOPUS_COORDS_FILE="$tmp/coords" OCTOPUS_RELEASE_VERSION="${RV:-7.7.7}" \
      OCTOPUS_GITHUB_PACKAGES_PUBLICATIONS="$1" OCTOPUS_ROUTED_FILE="$tmp/routed" \
      ./gradlew --project-dir "$multi" help -q --init-script "$INIT" \
      -Dorg.gradle.configureondemand=false -Dorg.gradle.configuration-cache=false \
      -PfixtureVersion=7.7.7 -PghRepoIn="${2-:sub}" ) > "$tmp/log" 2>&1
}

routed_list ''
grep -qxF 'org.fixture.sub:sub-extra' "$tmp/coords"; check \
  "lists a routable publication when nothing is routed" "the fixture's extra publication is missing, so the routed cases below prove nothing"

routed_list ' :sub:subFat , :sub:subExtra '
! grep -qxF 'org.fixture.sub:sub-extra' "$tmp/coords"; check \
  "leaves out a publication routed to GitHub Packages" "a routed publication was listed — it never reaches Central, so every repeat release reads as a partial overlap and runs a full build"
grep -qxF 'org.fixture.sub:sub' "$tmp/coords"; check \
  "keeps a coordinate that a Central publication still uploads" "a coordinate shared by a routed and a Central publication was dropped — this direction can produce a false 'all published' and stop a valid release"
grep -qxF 'org.fixture.fixture-root:fixture-root' "$tmp/coords"; check \
  "keeps the other projects' publications" "routing in one project removed publications elsewhere"
grep -qF "org.fixture.sub:sub-extra:7.7.7 (:sub:subExtra) - routed to GitHub Packages" "$tmp/log"; check \
  "names the selector of each publication it dropped as routed" "the skip line lacks the selector — with a thin and a fat jar on one coordinate, the log cannot say which publication was routed"
grep -qF "org.fixture.sub:sub:7.7.7 (:sub:subFat) - routed to GitHub Packages" "$tmp/log"; check \
  "names a routed publication whose coordinate stays listed" "the routed fat jar sharing the Central coordinate was not named"
! grep -q "routing step rejects" "$tmp/log"; check \
  "a routing list that the routing step accepts is applied without a warning" "a valid list was reported as rejected"

# What a finishing release asks GitHub Packages about: every routed publication at the release
# version, with the URL its project declares. Both routed publications are there — the one
# sharing a coordinate with a Central publication too, since it is published separately.
printf 'org.fixture.sub:sub:7.7.7\t%s\n' "$(cd "$multi" && pwd -P)/gh-packages" > "$tmp/want-routed"
printf 'org.fixture.sub:sub-extra:7.7.7\t%s\n' "$(cd "$multi" && pwd -P)/gh-packages" >> "$tmp/want-routed"
sed 's#\tfile:\(/[^/]\)#\t\1#; s#/$##' "$tmp/routed" 2>/dev/null | sort > "$tmp/got-routed"
sort -o "$tmp/want-routed" "$tmp/want-routed"
cmp -s "$tmp/want-routed" "$tmp/got-routed"; check \
  "writes each routed publication with its declared repository URL" "the routed file is not what a finishing release needs: $(tr '\t\n' '  ' < "$tmp/routed" 2>/dev/null)"

RV=8.8.8 routed_list ' :sub:subFat , :sub:subExtra '
[ -f "$tmp/routed" ] && [ ! -s "$tmp/routed" ]; check \
  "writes no routed publication at another version" "a routed publication at a version other than the release was written — finishing would ask about, or publish, the wrong version"

routed_list ''
[ -f "$tmp/routed" ] && [ ! -s "$tmp/routed" ]; check \
  "writes an empty routed file when nothing is routed" "the routed file is missing or not empty with no routing"

# A typo next to valid selectors. Ignoring only the typo lets the valid ones drop their
# publications, and the coordinates left over can all be on Central: the preflight then stops
# with "already published" before the routing step can report the typo.
routed_list ':sub:subFat,:sub:subExtra,:sub:subExtar'
grep -qxF 'org.fixture.sub:sub-extra' "$tmp/coords"; check \
  "a rejected selector switches the routed filter off for every selector" "a valid selector dropped its publication next to a typo — the preflight can then stop on 'already published' instead of the routing step reporting the typo"
grep -q "has :sub:subExtar, which the routing step rejects" "$tmp/log"; check \
  "names the selector that switched the filter off" "the listing did not say why nothing was left out as routed"
! grep -q "routed to GitHub Packages" "$tmp/log"; check \
  "reports nothing as routed when the filter is off" "a publication was reported as routed although it was listed"
[ -f "$tmp/routed" ] && [ ! -s "$tmp/routed" ]; check \
  "writes no routed publication when the filter is off" "a routed publication was written although the listing kept it — finishing would skip or publish on a list the routing step rejects"

routed_list 'subExtra,:sub:,:nope:subExtra'
grep -qxF 'org.fixture.sub:sub-extra' "$tmp/coords"; check \
  "acts on no selector that is not project-qualified or names another project" "a malformed or foreign selector dropped a publication — the routing step rejects those, this listing must not act on them"
grep -qF "has subExtra, :sub:, :nope:subExtra, which the routing step rejects" "$tmp/log"; check \
  "names every rejected selector" "a malformed or foreign selector was not named"
[ -s "$tmp/coords" ]; check \
  "a malformed selector does not break the listing" "the listing wrote nothing — the preflight would silently do nothing"

routed_list ':sub:subExtra' ''
grep -qxF 'org.fixture.sub:sub-extra' "$tmp/coords"; check \
  "keeps a publication whose project declares no GitHubPackages repository" "a selector the routing step rejects dropped a publication — the preflight would then say 'already on Central' instead of the real configuration error"

# Valid in :sub, but the root project declares no GitHubPackages repository: the whole list is off.
routed_list ':sub:subExtra,:fixture-root'
grep -qxF 'org.fixture.sub:sub-extra' "$tmp/coords"; check \
  "a selector in a project without GitHubPackages switches the filter off for the valid ones too" "the valid selector still dropped its publication"

# The root project's selectors have no path before the colon (cut == 0). Both of its publications
# share one coordinate, so the coordinate goes only when both are routed.
routed_list ':fixture-root,:fixture-rootTwin' ':'
! grep -qxF 'org.fixture.fixture-root:fixture-root' "$tmp/coords"; check \
  "routes the root project's publications" "a ':name' selector did not match the root project"
grep -qxF 'org.fixture.sub:sub-extra' "$tmp/coords"; check \
  "a root selector leaves subprojects alone" "a root-project selector dropped a subproject's publication"
grep -qF "(:fixture-root) - routed to GitHub Packages" "$tmp/log"; check \
  "names a root project's publication by its ':name' selector" "the root selector was printed with a doubled colon or not at all"

# The routing step reads `::name` as the root project too (path before the last colon is `:`).
routed_list '::fixture-root,::fixture-rootTwin' ':'
! grep -qxF 'org.fixture.fixture-root:fixture-root' "$tmp/coords"; check \
  "routes a '::name' selector as the routing step does" "a selector the routing step accepts and routes was kept — the filter compared raw strings instead of the parsed project and name"

echo "-- publications at another version ----------------------------------------"
# The build is at 9.9.9-fixture; the release claims to be releasing 1.2.3. Nothing matches.
list 1.2.3 9.9.9-fixture
[ ! -s "$tmp/coords" ]; check \
  "lists nothing when no publication is at that version" "coordinates were written for a version this build is not at"
grep -q "not the version being released" "$tmp/log"; check \
  "says which publications it dropped and why" "the skipped publications were not reported"

echo
echo "passed=$pass failed=$fail"
rm -rf "$tmp"
[ "$fail" -eq 0 ]
