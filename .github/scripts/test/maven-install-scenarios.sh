#!/usr/bin/env bash
#
# Scenario tests for the "Install Maven" step, which every job that runs `mvn` in a reusable
# workflow carries a copy of. Without it the job runs whatever Maven the runner image ships, and
# the image changes that under the same label (#246).
#
# These scenarios pin what the copies must keep in common, then EXTRACT one body and execute it
# against a stubbed curl, so there is no second copy here to drift.
#
#   - every common-*.yml that runs mvn has a maven-version input defaulting to DEFAULT_VERSION
#   - every job in it that runs mvn carries exactly one copy, after its JDK and before its first mvn,
#     and runs on a pinned runner label rather than ubuntu-latest
#   - every copy is identical
#   - the archive comes from Maven Central, retried through its 429s, else from archive.apache.org,
#     and is put on PATH only when it matches the sha512 from Central, else from archive.apache.org
#   - every download keeps the retry, stall and time limits that bound it (asserted on curl's argv)
#   - a maven-version that is not a version is refused before anything is downloaded
#
# Usage: bash .github/scripts/test/maven-install-scenarios.sh   (from the repo root)

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../.." && pwd)"

pass=0; fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
body="$tmp/body.sh"

echo "-- the copies, against the workflow files ----------------------------------"
python3 - "$root/.github/workflows" "$body" <<'PY'
import glob, io, os, re, sys
wf_dir, out = sys.argv[1], sys.argv[2]

STEP = "- name: Install Maven"
DEFAULT_VERSION = "3.10.0"
RUNNER = "ubuntu-24.04"
# A command line that starts Maven. Comments and descriptions mention `mvn` in backticks, which
# this does not match.
MVN = re.compile(r"(^|[\s|;&(\"'])mvn(\s|$)")
JDK = re.compile(r"uses: actions/setup-java@")
# The workflows that run Maven. Pinned, so a new one fails here until it is added on purpose.
EXPECTED = {
    "common-java-maven-build.yml",
    "common-java-maven-release.yml",
    "common-java-maven-sonar.yml",
}

problems, copies, found = [], [], set()

def jobs_of(lines):
    start = next((i for i, l in enumerate(lines) if l.rstrip() == "jobs:"), None)
    if start is None:
        return []
    heads = [i for i in range(start + 1, len(lines)) if re.match(r"^  [A-Za-z0-9_-]+:\s*$", lines[i])]
    return [(lines[h].strip()[:-1], h, heads[k + 1] if k + 1 < len(heads) else len(lines))
            for k, h in enumerate(heads)]

def step_block(lines, at):
    indent = len(lines[at]) - len(lines[at].lstrip())
    end = at + 1
    while end < len(lines):
        l = lines[end]
        if l.strip() and len(l) - len(l.lstrip()) <= indent:
            break
        end += 1
    while end > at and not lines[end - 1].strip():
        end -= 1
    return [l[indent:] for l in lines[at:end]]

def input_default(lines, name):
    at = next((i for i, l in enumerate(lines) if l.strip() == name + ":"), None)
    if at is None:
        return None
    indent = len(lines[at]) - len(lines[at].lstrip())
    for l in lines[at + 1:]:
        if l.strip() and len(l) - len(l.lstrip()) <= indent:
            break
        if l.strip().startswith("default:"):
            return l.split(":", 1)[1].strip().strip("'\"")
    return None

for path in sorted(glob.glob(os.path.join(wf_dir, "common-*.yml"))):
    name = os.path.basename(path)
    lines = io.open(path, encoding="utf-8").read().splitlines()
    code = [i for i, l in enumerate(lines) if not l.lstrip().startswith("#") and MVN.search(l)]
    if not code:
        continue
    found.add(name)
    default = input_default(lines, "maven-version")
    if default != DEFAULT_VERSION:
        problems.append("%s: maven-version input defaults to %r, expected %r" % (name, default, DEFAULT_VERSION))
    for job, first, end in jobs_of(lines):
        mvn_at = [i for i in code if first < i < end]
        if not mvn_at:
            continue
        where = "%s/%s" % (name, job)
        runs_on = next((lines[i].split(":", 1)[1].strip() for i in range(first, end)
                        if lines[i].strip().startswith("runs-on:")), None)
        if runs_on == "${{ inputs.runs-on }}":
            runs_on = input_default(lines, "runs-on")
        if runs_on != RUNNER:
            problems.append("%s: runs Maven on %r, expected %r" % (where, runs_on, RUNNER))
        step_at = [i for i in range(first, end) if lines[i].strip() == STEP]
        if len(step_at) != 1:
            problems.append("%s: runs mvn but has %d copies of the step" % (where, len(step_at)))
            continue
        if step_at[0] > mvn_at[0]:
            problems.append("%s: the step (line %d) comes after mvn (line %d)" % (where, step_at[0] + 1, mvn_at[0] + 1))
        jdk_at = [i for i in range(first, end) if JDK.search(lines[i])]
        if not jdk_at or jdk_at[-1] > step_at[0]:
            problems.append("%s: the step does not come after the job's last setup-java" % where)
        install = step_at[0]
        pin = lines.index("      - name: Select Maven distribution checksum", first, install)
        restore = lines.index("      - name: Restore Maven distribution", pin, install)
        save = lines.index("      - name: Save verified Maven distribution", install, end)
        before = "\n".join(lines[pin:restore])
        read = "\n".join(step_block(lines, restore))
        write = "\n".join(step_block(lines, save))
        assert "inputs.maven-version == '3.10.0'" in before and "runner.environment == 'github-hosted'" in before
        assert re.search(r"sha512=[0-9a-f]{128}'", before)
        assert "maven-dist-v1-3.10.0-${{ steps.maven-pin.outputs.sha512 }}" in read and "restore-keys" not in read
        assert "steps.maven-dist.outputs.cache-primary-key" in write
        for part in (read, write):
            assert "steps.maven-pin.outputs.sha512 != ''" in part
            assert "path: ${{ runner.temp }}/maven-3.10.0/maven.tar.gz" in part
        if name == "common-java-maven-release.yml":
            guard = "if: steps.built-commit.outputs.sha == github.sha && "
            assert guard in write
            write = write.replace(guard, "if: ")
        assert "if: steps.maven-pin.outputs.sha512 != '' && steps.maven-dist.outputs.cache-hit != 'true' && github.ref == format('refs/heads/{0}', github.event.repository.default_branch) && (github.event_name == 'push' || github.event_name == 'schedule' || github.event_name == 'workflow_dispatch')" in [l.strip() for l in write.splitlines()]
        copies.append((where, step_block(lines, install)))
        if len(copies) == 1:
            contract = (before, read, write)
        assert contract == (before, read, write), where

if found != EXPECTED:
    problems.append("workflows running mvn changed: missing %s, unexpected %s"
                    % (sorted(EXPECTED - found) or "none", sorted(found - EXPECTED) or "none"))
if not copies:
    problems.append("no copy of the step found")
else:
    ref_where, ref = copies[0]
    for where, block in copies[1:]:
        if block != ref:
            problems.append("%s differs from %s" % (where, ref_where))
    stripped = [l.strip() for l in ref]
    if "MAVEN_VERSION: ${{ inputs.maven-version }}" not in stripped:
        problems.append("the step does not take MAVEN_VERSION from the maven-version input")
    assert "PINNED_SHA512: ${{ steps.maven-pin.outputs.sha512 }}" in stripped
    assert "DIST_CACHE_HIT: ${{ steps.maven-dist.outputs.cache-hit }}" in stripped
    if "shell: bash" not in stripped:
        problems.append("the scenarios model 'shell: bash'; the step declares something else")
    if "timeout-minutes: 10" not in stripped:
        problems.append("the step no longer has timeout-minutes: 10, its hard bound inside Sonar's default 20-minute job")

for p in problems:
    print("FAIL  " + p)
if problems:
    sys.exit(1)
print("PASS  %d copies across %d workflows are identical, after the JDK, ahead of mvn, on %s"
      % (len(copies), len(found), RUNNER))

run = stripped.index("run: |")
indent = len(ref[run]) - len(ref[run].lstrip()) + 2
script = [l[indent:] if l.startswith(" " * indent) else l.strip() for l in ref[run + 1:]]
io.open(out, "w", encoding="utf-8").write("\n".join(script) + "\n")
PY
[ $? = 0 ] && pass=$((pass+1)) || { echo; echo "0 passed, 1 failed"; exit 1; }
[ -s "$body" ] || { echo "FAIL  could not extract the step body"; exit 1; }

# What a GitHub runner execs for `shell: bash`.
RUNNER_SHELL=(bash --noprofile --norc -eo pipefail)
VERSION=9.9.9
NAME="apache-maven-$VERSION-bin.tar.gz"
CENTRAL="https://repo.maven.apache.org/maven2/org/apache/maven/apache-maven/$VERSION/$NAME"
ARCHIVE="https://archive.apache.org/dist/maven/maven-9/$VERSION/binaries/$NAME"

# The archive the stub curl serves: a Maven whose `mvn -v` says it is the stub.
fixtures="$tmp/fixtures"
mkdir -p "$fixtures/src/apache-maven-$VERSION/bin" "$tmp/bin"
printf '#!/usr/bin/env bash\necho "Apache Maven %s (stub) $*"\n' "$VERSION" > "$fixtures/src/apache-maven-$VERSION/bin/mvn"
chmod +x "$fixtures/src/apache-maven-$VERSION/bin/mvn"
tar -czf "$fixtures/archive.tar.gz" -C "$fixtures/src" "apache-maven-$VERSION"
good_sum="$(python3 -c 'import hashlib,sys; print(hashlib.sha512(open(sys.argv[1],"rb").read()).hexdigest())' "$fixtures/archive.tar.gz")"
bad_sum="$(printf '0%.0s' $(seq 128))"

# Stub curl. Each curl process is one call here, so it models `--retry N` itself: up to N+1
# attempts at the URL, the first FAIL_<host>_<kind> of them (counted across calls) answered with
# 429, then $SERVE_ARCHIVE or $SERVE_SUM is served, or 404 when that is empty (host: central or
# archive, kind: tgz or sum). It logs to $CURL_LOG one "call" line per invocation with the limits
# it was given, then one line per attempt:
#   call <url> fail=<-f> all-errors=<--retry-all-errors> retry=<N> delay=<s> window=<s> limit=<s>
#        stall=<--speed-limit B/s>/<--speed-time s> connect=<s>
#   <url> <status>
cat > "$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
out=""; url=""; retry=-; delay=-; window=-; limit=-; speed=-; speed_time=-; connect=-; f=no; all=no
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --retry) retry="$2"; shift 2 ;;
    --retry-delay) delay="$2"; shift 2 ;;
    --retry-max-time) window="$2"; shift 2 ;;
    --max-time) limit="$2"; shift 2 ;;
    --speed-limit) speed="$2"; shift 2 ;;
    --speed-time) speed_time="$2"; shift 2 ;;
    --connect-timeout) connect="$2"; shift 2 ;;
    --retry-all-errors) all=yes; shift ;;
    -*) case "$1" in -f*) f=yes ;; esac; shift ;;
    *) url="$1"; shift ;;
  esac
done
echo "call $url fail=$f all-errors=$all retry=$retry delay=$delay window=$window limit=$limit stall=$speed/$speed_time connect=$connect" >> "$CURL_LOG"
case "$url" in
  https://repo.maven.apache.org/*) host=central ;;
  https://archive.apache.org/*) host=archive ;;
  *) echo "curl: (6) unexpected host in $url" >&2; exit 6 ;;
esac
case "$url" in *.sha512) kind=sum; src="$SERVE_SUM" ;; *) kind=tgz; src="$SERVE_ARCHIVE" ;; esac
fails_var="FAIL_${host}_${kind}"; fails="${!fails_var:-0}"
count="$STATE/$host-$kind"
[ "$retry" = - ] && retry=0
for ((attempt = 0; attempt <= retry; attempt++)); do
  n="$(cat "$count" 2>/dev/null || echo 0)"
  if [ "$n" -lt "$fails" ]; then
    echo "$((n + 1))" > "$count"; echo "$url 429" >> "$CURL_LOG"
    err="curl: (22) The requested URL returned error: 429"
  elif [ -z "$src" ]; then
    echo "$url 404" >> "$CURL_LOG"
    err="curl: (22) The requested URL returned error: 404"
  else
    echo "$url 200" >> "$CURL_LOG"; cp "$src" "$out"; exit 0
  fi
done
echo "$err" >&2
exit 22
STUB
chmod +x "$tmp/bin/curl"

# run <name> <expected-rc: 0 or nonzero> <check>
#   MAVEN_VERSION, SUM (content of the .sha512 on both hosts; empty = 404, EMPTY = a 0-byte 200
#   body), TGZ (1 = served on
#   both hosts, empty = 404), FAIL_<host>_<kind> as for the stub curl.
run() {
  local name="$1" erc="$2" check="$3"
  local dir="$tmp/case-$pass-$fail" rc ok=true
  mkdir -p "$dir/rt" "$dir/ws" "$dir/state"
  if [ -n "${CACHED:-}" ]; then
    mkdir -p "$dir/rt/maven-$VERSION"
    cp "$CACHED" "$dir/rt/maven-$VERSION/maven.tar.gz"
  fi
  : > "$dir/github_path"; : > "$dir/curl.log"
  local sum_file=""
  if [ "${SUM-}" = EMPTY ]; then : > "$dir/sum"; sum_file="$dir/sum"
  elif [ -n "${SUM-}" ]; then printf '%s' "$SUM" > "$dir/sum"; sum_file="$dir/sum"; fi
  ( cd "$dir/ws" && PATH="$tmp/bin:$PATH" MAVEN_VERSION="$MAVEN_VERSION" \
      PINNED_SHA512="${PIN:-}" DIST_CACHE_HIT="${HIT:-}" \
      RUNNER_TEMP="$dir/rt" GITHUB_PATH="$dir/github_path" CURL_LOG="$dir/curl.log" STATE="$dir/state" \
      SERVE_SUM="$sum_file" SERVE_ARCHIVE="${TGZ:+$fixtures/archive.tar.gz}" \
      FAIL_central_tgz="${FAIL_central_tgz:-0}" FAIL_central_sum="${FAIL_central_sum:-0}" \
      FAIL_archive_tgz="${FAIL_archive_tgz:-0}" FAIL_archive_sum="${FAIL_archive_sum:-0}" \
      "${RUNNER_SHELL[@]}" "$body" ) >"$dir/out.txt" 2>&1
  rc=$?
  if [ "$erc" = 0 ]; then [ "$rc" = 0 ] || { ok=false; echo "  rc=$rc, expected 0"; }
  else [ "$rc" != 0 ] || { ok=false; echo "  rc=0, expected a failure"; }; fi
  ( cd "$dir" && eval "$check" ) || { ok=false; echo "  check failed: $check"; }
  if $ok; then echo "PASS  $name"; pass=$((pass+1)); else
    echo "FAIL  $name"; fail=$((fail+1))
    sed 's/^/    | out: /' "$dir/out.txt"; sed 's/^/    | path: /' "$dir/github_path"; sed 's/^/    | curl: /' "$dir/curl.log"
  fi
}

echo "-- the body, executed ------------------------------------------------------"
bin_dir='rt/maven-'"$VERSION"'/apache-maven-'"$VERSION"'/bin'
installed='[ "$(cat github_path)" = "$PWD/'"$bin_dir"'" ]'
nothing='[ ! -s github_path ] && ! grep -q "(stub)" out.txt'
tries() { echo '"$(grep -c "^'"$1"' [0-9]" curl.log)"'; }
# The limits each fetch must be called with: they are what bounds the step (see its comment). The
# archives are cut off by stall detection, not by a fixed time a throttled transfer could exceed.
# Without --retry-all-errors curl retries only timeouts and HTTP 408/429/5xx, not the TLS and
# connection-reset failures Central has actually produced (TD-002).
limits() { echo "call $1 fail=yes all-errors=yes $2 connect=10"; }
L_CENTRAL="$(limits "$CENTRAL" "retry=4 delay=30 window=120 limit=- stall=102400/30")"
L_ARCHIVE="$(limits "$ARCHIVE" "retry=2 delay=10 window=30 limit=- stall=102400/30")"
L_CENTRAL_SUM="$(limits "$CENTRAL.sha512" "retry=2 delay=5 window=15 limit=10 stall=-/-")"
L_ARCHIVE_SUM="$(limits "$ARCHIVE.sha512" "retry=2 delay=5 window=15 limit=10 stall=-/-")"
called() { echo 'grep -qxF -- "'"$1"'" curl.log'; }

MAVEN_VERSION=$VERSION PIN=$good_sum HIT=true CACHED="$fixtures/archive.tar.gz" \
run "a verified cache hit needs no network" 0 "$installed"' && [ ! -s curl.log ] && grep -q "archive from Actions cache" out.txt'
MAVEN_VERSION=$VERSION PIN=$good_sum TGZ=1 \
run "cold cache verifies the download against the pin" 0 "$installed"' && [ "$(grep -c "^call" curl.log)" = 1 ]'
MAVEN_VERSION=$VERSION PIN=$good_sum HIT=true TGZ=1 \
run "missing file on a reported hit downloads again" 0 "$installed"' && grep -q "Missing or corrupt" out.txt'
MAVEN_VERSION=$VERSION PIN=$good_sum HIT=true CACHED="$body" TGZ=1 FAIL_central_tgz=5 \
run "corrupt cache and Central 429 recover through Apache" 0 "$installed"' && grep -q "archive from archive.apache.org" out.txt'
MAVEN_VERSION=$VERSION PIN=$bad_sum HIT=true CACHED="$fixtures/archive.tar.gz" TGZ=1 SUM=$good_sum \
run "a mismatching pin blocks both cached and fresh binaries" 1 "$nothing"' && grep -q "checksum mismatch" out.txt'
MAVEN_VERSION=$VERSION HIT=true CACHED="$fixtures/archive.tar.gz" TGZ=1 SUM=$good_sum \
run "an unpinned version ignores the cache" 0 "$installed"' && [ "$(grep -c "^call" curl.log)" = 2 ]'

# One run, every property of the happy path; each failed assertion names itself.
MAVEN_VERSION=$VERSION SUM="$good_sum" TGZ=1 \
run "a matching checksum installs that Maven from Central, first on PATH, and prints its version" 0 \
  'rc=0
   '"$installed"' || { echo "  not exactly that Maven on PATH"; rc=1; }
   grep -q "^Apache Maven '"$VERSION"' (stub) -v$" out.txt || { echo "  installed mvn -v not in the log"; rc=1; }
   grep -q "^Maven '"$VERSION"': archive from Maven Central, sha512 from Maven Central.$" out.txt || { echo "  the sources are not logged"; rc=1; }
   [ "$(grep -c "^call" curl.log)" = 2 ] || { echo "  not exactly two downloads"; rc=1; }
   '"$(called "$L_CENTRAL")"' || { echo "  the Central archive fetch lost its limits"; rc=1; }
   '"$(called "$L_CENTRAL_SUM")"' || { echo "  the Central .sha512 fetch lost its limits"; rc=1; }
   exit "$rc"'
MAVEN_VERSION=$VERSION SUM="$good_sum  $NAME" TGZ=1 \
run "a checksum file that also names the archive is accepted" 0 \
  "$installed"

MAVEN_VERSION=$VERSION SUM="$good_sum" TGZ=1 FAIL_central_tgz=3 \
run "Central answering 429 three times, then serving: installed from Central" 0 \
  "$installed"' && [ '"$(tries "$CENTRAL")"' = 4 ] && ! grep -q archive.apache.org curl.log && grep -q "archive from Maven Central" out.txt'
MAVEN_VERSION=$VERSION SUM="$good_sum" TGZ=1 FAIL_central_tgz=99 \
run "Central refusing the archive past its retries: archive.apache.org's, checked against Central's sha512" 0 \
  'rc=0
   '"$installed"' || { echo "  not installed"; rc=1; }
   [ '"$(tries "$CENTRAL")"' = 5 ] || { echo "  Central not tried 5 times"; rc=1; }
   '"$(called "$L_ARCHIVE")"' || { echo "  the archive.apache.org fetch lost its limits"; rc=1; }
   grep -q "::warning title=Maven download from Central failed::.*see the curl errors above" out.txt || { echo "  no warning"; rc=1; }
   grep -q "archive from archive.apache.org, sha512 from Maven Central" out.txt || { echo "  the sources are not logged"; rc=1; }
   exit "$rc"'
MAVEN_VERSION=$VERSION SUM="$good_sum" TGZ=1 FAIL_central_tgz=99 FAIL_central_sum=99 \
run "Central refusing everything: archive and sha512 both from archive.apache.org" 0 \
  "$installed"' && '"$(called "$L_ARCHIVE_SUM")"' && [ '"$(tries "$CENTRAL.sha512")"' = 3 ] \
   && grep -q "archive from archive.apache.org, sha512 from archive.apache.org" out.txt'
MAVEN_VERSION=$VERSION SUM="$good_sum" TGZ=1 FAIL_central_tgz=99 FAIL_archive_tgz=99 \
run "neither host serving the archive fails and puts nothing on PATH" 1 \
  "$nothing"' && grep -q "::error title=Maven download failed::" out.txt && ! grep -q "sha512 " curl.log'
MAVEN_VERSION=$VERSION SUM="$good_sum" TGZ='' \
run "a missing archive fails and puts nothing on PATH" 1 \
  "$nothing"

MAVEN_VERSION=$VERSION SUM="$bad_sum" TGZ=1 \
run "a checksum mismatch fails and puts nothing on PATH" 1 \
  "$nothing"' && grep -q "::error title=Maven checksum mismatch::" out.txt'
MAVEN_VERSION=$VERSION SUM="$bad_sum" TGZ=1 FAIL_central_tgz=99 \
run "an archive.apache.org archive that does not match Central's sha512 fails" 1 \
  "$nothing"' && grep -q "::error title=Maven checksum mismatch::.* from archive.apache.org .* Maven Central publishes" out.txt'
MAVEN_VERSION=$VERSION SUM="" TGZ=1 \
run "a missing checksum file fails and puts nothing on PATH" 1 \
  "$nothing"' && grep -q "::error title=Maven checksum unavailable::" out.txt'
MAVEN_VERSION=$VERSION SUM=EMPTY TGZ=1 \
run "an empty (0-byte) checksum file fails and puts nothing on PATH" 1 \
  "$nothing"' && grep -q "::error title=Maven checksum mismatch::" out.txt'

for bad in '' 'latest' '3.9' '4.0.0-rc-7' '../../x' '3.9.16/../../evil' '3.9.16 -o /tmp/x'; do
  MAVEN_VERSION="$bad" SUM="$good_sum" TGZ=1 \
  run "maven-version '$bad' is refused before any download" 1 \
    '[ ! -s curl.log ] && [ ! -s github_path ] && grep -q "::error title=Invalid maven-version::" out.txt'
done

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
