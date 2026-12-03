#!/usr/bin/env bash
# good.yaml must lint clean; bad.yaml must produce exactly the findings in expected.txt
# ("<rule> <json path>" per line), so a rule that stops firing or fires elsewhere fails.
set -euo pipefail
cd "$(dirname "$0")"
spectral=(npx --yes @stoplight/spectral-cli@6.17.1 lint --ruleset ../octopus-rest.spectral.yaml --fail-severity=hint)

"${spectral[@]}" good.yaml

out=$(mktemp)
trap 'rm -f "$out"' EXIT
"${spectral[@]}" --format json --output "$out" bad.yaml || true

node -e '
const fs = require("fs");
const [out, expectedFile] = process.argv.slice(1);
const actual = [...new Set(JSON.parse(fs.readFileSync(out, "utf8")).map(r => `${r.code} ${r.path.join(".")}`))].sort();
const expected = fs.readFileSync(expectedFile, "utf8").split("\n").filter(l => l && !l.startsWith("#")).sort();
const missing = expected.filter(l => !actual.includes(l));
const extra = actual.filter(l => !expected.includes(l));
for (const l of missing) console.error("MISSING: " + l);
for (const l of extra) console.error("UNEXPECTED: " + l);
if (missing.length || extra.length) process.exit(1);
console.log(`ok: ${actual.length} findings match expected.txt`);
' "$out" expected.txt
