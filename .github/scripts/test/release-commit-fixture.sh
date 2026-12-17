#!/usr/bin/env bash
# Real Gradle publishing to file repositories only. Exercise a supplied and a missing SCM block.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export OCTOPUS_BUILT_SHA=0123456789abcdef0123456789abcdef01234567
cd "$tmp"
printf "rootProject.name = 'commit-probe'\ninclude 'child'\n" > settings.gradle
mkdir child
cat > child/build.gradle <<'EOF'
plugins { id 'maven-publish' }
group = 'org.example'
version = '1.0'
publishing {
    repositories {
        maven { name = 'sonatype'; url = rootProject.uri('out-sonatype') }
        maven { name = 'GitHubPackages'; url = rootProject.uri('out-GitHubPackages') }
    }
    publications {
        child(MavenPublication) {
            artifactId = 'child'
            if (project.findProperty('corrupt') == 'child') {
                pom.withXml { asNode().scm[0].tag[0].setValue('HEAD') }
            }
        }
    }
}
EOF
cat > build.gradle <<'EOF'
plugins { id 'maven-publish' }
group = 'org.example'
version = '1.0'
publishing {
    repositories {
        maven { name = 'sonatype'; url = uri('out-sonatype') }
        maven { name = 'GitHubPackages'; url = uri('out-GitHubPackages') }
    }
    publications {
        first(MavenPublication) {
            artifactId = 'first'
            pom.scm { url = 'https://example.org/source'; tag = 'HEAD' }
        }
        second(MavenPublication) { artifactId = 'second' }
    }
}
gradle.projectsEvaluated {
    publishing.publications.first.pom.scm.tag.set('late-consumer-tag')
}
if (project.findProperty('corrupt') in ['first', 'second']) {
    publishing.publications.getByName(project.property('corrupt')).pom.withXml {
        asNode().scm[0].tag[0].setValue('HEAD')
    }
}
EOF
publish() {
  "$here/fixture-plugin/gradlew" -q --offline --no-configuration-cache --parallel \
    --init-script "$here/../release-commit.init.gradle" "publishAllPublicationsTo${1}Repository" "${@:2}"
}
for target in Sonatype GitHubPackages; do
  export OCTOPUS_UPLOAD_TARGET="$target"
  if [[ "$target" == Sonatype ]]; then OCTOPUS_UPLOAD_TARGET=sonatype; fi
  dest="out-$OCTOPUS_UPLOAD_TARGET"
  for corrupt in child second first; do
    if publish "$target" "-Pcorrupt=$corrupt" > result 2>&1; then echo "Unexpected upload"; exit 1; fi
    grep -q 'Generated POM verification failed' result || { cat result; exit 1; }
    [[ ! -d "$dest" || -z "$(find "$dest" -type f -print -quit)" ]]
    echo "PASS $target rejects overwritten $corrupt POM before any upload"
  done
  "$here/fixture-plugin/gradlew" -q --offline --no-configuration-cache \
    --init-script "$here/../release-commit.init.gradle" ":publishFirstPublicationTo${target}Repository"
  [[ -f "$dest/org/example/first/1.0/first-1.0.pom" && ! -d "$dest/org/example/second" ]]
  echo "PASS $target validates only selected publication tasks"
  publish "$target"
  for name in first second child; do
    grep -Fq "<tag>$OCTOPUS_BUILT_SHA</tag>" "$dest/org/example/$name/1.0/$name-1.0.pom"
  done
  grep -Fq '<url>https://example.org/source</url>' "$dest/org/example/first/1.0/first-1.0.pom"
  echo "PASS $target accepts late consumer configuration and preserves SCM URL"
done
