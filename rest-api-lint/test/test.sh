#!/usr/bin/env bash
# good.yaml must lint clean; bad.yaml must trigger every rule the ruleset declares.
set -euo pipefail
cd "$(dirname "$0")"
ruleset=../octopus-rest.spectral.yaml
spectral=(npx --yes @stoplight/spectral-cli@6.17.1 lint --ruleset "$ruleset" --fail-severity=hint)

"${spectral[@]}" good.yaml

out=$(mktemp)
trap 'rm -f "$out"' EXIT
if "${spectral[@]}" --format json --output "$out" bad.yaml; then
  echo "FAIL: bad.yaml linted clean" >&2
  exit 1
fi

status=0
for rule in $(sed -n 's/^  \(octopus-[a-z-]*\):$/\1/p' "$ruleset"); do
  if grep -q "\"code\": *\"$rule\"" "$out"; then
    echo "ok: $rule"
  else
    echo "FAIL: bad.yaml did not trigger $rule" >&2
    status=1
  fi
done
exit "$status"
