#!/usr/bin/env bash
# Real Gradle publishing to file repositories only. Exercise a supplied and a missing SCM block.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export OCTOPUS_BUILT_SHA=0123456789abcdef0123456789abcdef01234567
cd "$tmp"
echo "rootProject.name = 'commit-probe'" > settings.gradle
cat > build.gradle <<'EOF'
plugins { id 'maven-publish' }
group = 'org.example'
version = '1.0'
publishing {
    repositories { maven { url = uri('out') } }
    publications {
        first(MavenPublication) {
            artifactId = 'first'
            pom.scm { url = 'https://example.org/source'; tag = 'HEAD' }
        }
        second(MavenPublication) { artifactId = 'second' }
    }
}
EOF
"$here/fixture-plugin/gradlew" -q --offline --no-configuration-cache --init-script "$here/../release-commit.init.gradle" publish
for name in first second; do
  grep -Fq "<tag>$OCTOPUS_BUILT_SHA</tag>" "out/org/example/$name/1.0/$name-1.0.pom"
done
grep -Fq '<url>https://example.org/source</url>' out/org/example/first/1.0/first-1.0.pom
echo 'PASS Gradle SCM tag fixture'
