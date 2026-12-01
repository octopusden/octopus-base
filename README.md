# octopus-base
Octopus project basic stuff - workflow templates, documentation, etc

---
## Documents

- [Octopus Administrator Guide](docs/Octopus%20Administrator%20Guide.md)
- [Octopus Developer Guide](docs/Octopus%20Developer%20Guide.md)
- [Octopus GitHub Actions Guide](docs/Octopus%20GitHub%20Actions%20Guide.md)
- [Octopus Infrastructure Administrator Guide](docs/Octopus%20Infrastructure%20Administrator%20Guide.md)
- [Octopus JVM Style Guidelines](docs/Octopus%20JVM%20Style%20Guidelines.md)
- [Octopus Kotlin Style Guide](docs/Octopus%20Kotlin%20Style%20Guide.md)
- [Octopus Release Pipeline](docs/Octopus%20Release%20Pipeline.md)
- [Octopus Tech Debt Register](docs/Octopus%20Tech%20Debt%20Register.md)
- [Architecture Decision Records](docs/adr/) — why things work the way they do

## Release octopus-base

Use GitHub Actions workflow `Release octopus-base`.

1. Open `Actions` -> `Release octopus-base` -> `Run workflow`.
2. Select `increment-version-level` (`patch`, `minor`, or `major`).
3. Select `target-ref` (default is `main`).
4. Optionally enable `dry-run=true` to only validate and calculate the next version.
5. Run the workflow.

The workflow:
1. **calculate-version** — finds latest `vX.Y.Z` tag, bumps by selected level (e.g. `v2.1.10` + `patch` → `v2.1.11`).
2. **create-release** — creates GitHub Release + tag.
3. **register-release-in-log** — registers in `octopus-release-log`.

Steps 2–3 are skipped when `dry-run=true`.

Required secret: `OCTOPUS_GITHUB_TOKEN`, in the `Prod` environment — `register-release-in-log` reads it
through `common-register-release.yml`, whose job runs in `Prod`.

The `org.octopusden.octopus-quality` Gradle plugin is no longer released from here: it moved to
[octopus-quality-gates](https://github.com/octopusden/octopus-quality-gates), which publishes it to
Maven Central. Change the plugin there; the publication fixtures under `.github/scripts/test/` run
against a minimal plugin build of their own (`fixture-plugin/`).

To use automated `octopus-test` consumer verification (`Merge Gate` on PRs and optional `verify_octopus_test` in release workflow), configure repository secret `OCTOPUS_TEST_PUSH_TOKEN`.
Note: `Prod` environment secrets are not available to `pull_request` checks unless a job explicitly uses that environment.

## PR Merge Gate

Every PR runs the `Merge Gate` workflow with the following jobs:

| Job | Always runs | What it checks |
|-----|:-----------:|----------------|
| `build` | yes | Release fixtures against a real Gradle build (`.github/scripts/test/fixture-plugin`): publication listing, routing, Central checksum check, signing environment |
| `workflow-lint` | yes | `actionlint` on all workflow YAML + `bash -n` on helper scripts + `shellcheck` (warning and above) on `teamcity/scripts/*.sh` |
| `security` | yes | External `uses@ref` validation for resolvable refs |
| `consumer-verify` | scope-driven | `octopus-test` canary (only when workflow/action files change) |
| `gate/merge` | yes | Aggregates all above — must be green to merge |

Consumers can also use the shared [workflow lint and Gradle dependency submission](docs/consumer-quality-workflows.md) workflows.

## Consumer verification in octopus-test

`consumer-verify` validates reusable workflow changes against `octopus-test` (real consumer repo):
- Creates branch `verify/octopus-base-pr-<N>` in `octopus-test`, rewrites workflow refs to PR SHA
- Waits for `octopus-test` Merge Gate to pass
- Deletes the branch when it passes (only the generated name, never a custom `verify_branch`, and only if no newer run moved it); a failed run's branch is kept for investigation
- Runs only when PR changes touch `.github/workflows/**`, `.github/actions/**`, or `update-octopus-test-refs.sh`

Manual trigger: `Actions` → `Merge Gate` → provide `octopus_base_ref`, `verify_branch`.
Release trigger: `Release octopus-base` with `verify_octopus_test=true`.

Required secret:
- repository secret `OCTOPUS_TEST_PUSH_TOKEN`: fine-grained token of `octopusden`, only `octopus-test`,
  with Contents and Workflows read-write and Actions read

## Manual fallback: consumer verification in octopus-test

Use this only for debugging or emergency verification when automation cannot be used.

1. Get the PR head SHA from `octopus-base`:
```bash
gh pr view <PR_NUMBER> --repo octopusden/octopus-base --json headRefOid -q .headRefOid
```
2. Prepare a temporary branch in `octopus-test` from `main` and rewrite refs to that SHA:
```bash
repo=/tmp/octopus-test-repo
script=/path/to/octopus-base/.github/scripts/update-octopus-test-refs.sh
branch=test/verify-octopus-base-pr<PR_NUMBER>-$(date -u +%Y%m%d-%H%M%S)
sha=<PR_HEAD_SHA>

git -C "$repo" fetch origin main
git -C "$repo" checkout -B "$branch" origin/main
bash "$script" "$repo" "$sha"
git -C "$repo" add .github/workflows
git -C "$repo" commit -m "ci: verify octopus-base PR<PR_NUMBER> $sha"
git -C "$repo" push -u origin "$branch"
```
3. Wait for required `octopus-test` workflows and check all are `success`:
```bash
gh run list -R octopusden/octopus-test --branch "$branch" --limit 20 \
  --json workflowName,status,conclusion,url
```

4. Delete the branch when done: `git -C "$repo" push origin ":$branch"`

Required workflows:
- `Merge Gate`

Optional workflows (checked when present in `octopus-test`):
- `Quality Gates`
- `Security Reports`
