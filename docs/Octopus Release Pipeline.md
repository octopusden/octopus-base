# Octopus Release Pipeline

What runs when a component is released, in what order, what each part guarantees, and what state
a failure leaves behind — for the **shared** pipeline, the `common-*` reusable workflows a consumer
repository calls. Task-oriented recipes live in the
[Developer Guide](Octopus%20Developer%20Guide.md) (what to publish to Maven Central, how to keep a
repository or a module off it, which commit a hybrid release can be cut from) and failure runbooks
in [Administrator Troubleshooting](Octopus%20Administrator%20Troubleshooting.md).

> **Gradle and Maven are not the same pipeline.** Everything below describes
> `common-java-gradle-release.yml` unless stated otherwise. `common-java-maven-release.yml`
> shares the shape but has none of: the Central Portal publish path, the Central preflight, the
> publication guard, `publish-to-nexus`, `resume-deployment-id`,
> `docker-image`, or `skip-extra-tasks`. Differences are called out as **Maven:** notes. Its own
> way off Central is `release-artifact`, which publishes a file on the GitHub Release instead —
> see [Tag and GitHub Release](#tag-and-github-release).

---

## The short version

If you have never touched this pipeline, this section is the whole thing.

Releasing a component means doing **two** separate things, in two different places:

1. **Put the artifacts on Maven Central**, so other projects can depend on them.
2. **Write down that you did**, so the rest of the org knows: a git tag, a GitHub Release, and a
   line in a shared list called `octopus-release-log`.

A publication can be sent to **GitHub Packages instead of Central** — see
[Routing](#routing-which-registry-each-publication-goes-to). It sits between the two halves:
a version cannot be re-published there either, but unlike Central it can be **deleted**, so a
failure there is repairable by hand.

The catch is that these two are not one operation, and they behave differently when something
goes wrong. Maven Central has **no undo** — a version that lands there stays there forever, and
the same version can never be uploaded twice. The bookkeeping, by contrast, can be redone as many
times as you like — with one caveat: once a repository turns on GitHub's immutable releases, a
published Release and its tag stop being freely deletable either.

```mermaid
flowchart LR
    PF["ask Central:<br/>is this version<br/>already there?"]
    subgraph publish ["IRREVERSIBLE - Maven Central"]
        direction LR
        B["build<br/>+ sign"] --> S["staging"] --> C["close<br/>validate"] --> P["publish<br/>wait for PUBLISHED"]
    end
    subgraph record ["REPAIRABLE - record of the release"]
        direction LR
        T["tag<br/>vX.Y.Z"] --> R["GitHub<br/>Release"] --> L["registration<br/>repository_dispatch"]
    end
    PF -->|"unless every coordinate<br/>is already published"| B
    P -->|"only if green"| T
```

The second half runs **only if the first half finished green**. That one gate causes the failure
this pipeline is known for: if the upload succeeds and the run dies a minute later, the version is
on Central, nothing records it, and the next release computes the same version and is refused —
since #198 before it builds anything, but only when the preflight finds *every* coordinate that
attempt would publish already present; a partial answer warns and lets the build run on to the
close step, as it did before (see [Build, guard, stage, close](#build-guard-stage-close)). Nothing in the
pipeline can repair that on its own.

So when a release goes red, the first question is never "what broke" but **which side of the line
it broke on**. Everything else in this document follows from that; if you only need to know what a
given failure left behind, skip to [Failure shapes](#failure-shapes).

---

## Vocabulary

These words are used precisely throughout. Several of them are routinely confused, and the
confusion is the source of most of the pipeline's surprising behaviour.

**Component**
: One repository that produces one release at a time. Its name is the repository name without
the owner — `octopus-dms-service`, not `octopusden/octopus-dms-service`.
_Avoid_: module, project, artifact.

**Publication**
: One set of Maven coordinates the build publishes — a `MavenPublication` in Gradle terms. One
component can have many; `octopus-external-systems-client` has eleven.
_Avoid_: artifact, module.

**Staging repository**
: A temporary, per-run bucket on Sonatype's OSSRH-compatibility host that receives the upload
before anything is public. Identified by a key like `org.octopusden--831c4beb-…`. Exactly one
per release run; the flow refuses to continue if the build creates more.
_Avoid_: staging area, repo.

**Deployment**
: Sonatype's Central Portal object that the staging repository becomes, identified by a UUID.
This is what has a *deployment state* — `PENDING`, `VALIDATING`, `VALIDATED`, `PUBLISHING`,
`PUBLISHED`, `FAILED`. It belongs to Sonatype, not to us.
_Avoid_: publication, upload.

**Release state**
: Ours, and — unlike a deployment state — not a single value. It is four independent facts in four
systems: the version is on Maven Central; a `vX.Y.Z` tag exists; a GitHub Release exists; a line
exists in the release log. Any combination is reachable, the pipeline cannot always reconcile
them, and a deployment can reach `PUBLISHED` while the release is recorded nowhere.

**Publish classification**
: The pipeline's own verdict on a failed publish — `published`, `deterministic`, `transient`,
`resumable`, `unknown` — emitted as the log marker `RELEASE_PUBLISH_CLASS`. It classifies *our*
options, not Sonatype's state.

**Release log**
: The repository `octopusden/octopus-release-log`. One plain-text file per component, named
`<component>.txt`, holding one version per line, newest first. Downstream bookkeeping reads it.
_Avoid_: registry, release list.

**Registration**
: Adding a version to the release log. It is not a write — it is a `repository_dispatch` event
of type `register-release` sent to that repository, whose own workflow creates the file if it
does not exist and prepends the version.
_Avoid_: logging, recording to the log.

**Flow type**
: `public` — the release computes its own next version from the latest tag and runs the tests.
`hybrid` — the caller supplies both the commit and the version, and tests are skipped.

**Release line**
: The `major.minor` a component currently releases under, declared on the first line of
`.release-line` in its repository. Tags on the line give the patch; the line itself changes only
by a commit. See [Developer Guide, Release lines](Octopus%20Developer%20Guide.md#release-lines).
_Avoid_: version prefix, base version, next version.

---

## Entry points

A consumer repository has two workflows that reach this pipeline.

**`release.yml`** — triggered by `repository_dispatch: types: [release]`, normally sent by the
TeamCity metarunner. It calls `common-java-gradle-release.yml` (or the Maven equivalent) pinned
to an `octopus-base` tag.

**`check-and-register.yml`** — triggered by `workflow_run` on the *completed* release workflow.
It calls `common-check-and-register-release.yml`, which polls Maven Central for the artifact and
then registers the release. **Deprecated**: set `register-release-immediately: true` in
`release.yml` and delete this workflow (see *Registration*, route B).

Both funnel into `common-register-release.yml`, the shared tail that fires the dispatch.

```mermaid
flowchart TD
    D["repository_dispatch: release<br/>sent by the TeamCity metarunner"] --> RY["consumer<br/>release.yml"]
    RY --> GR["octopus-base<br/>common-java-gradle-release.yml"]
    GR --> J1["prepare-build-publish-release<br/>build, publish to Central"]
    J1 --> J2["tag-and-release<br/>tag + GitHub Release"]
    J2 -.->|"route A: only when<br/>register-release-immediately"| RR
    GR -.->|"when the run completes,<br/>whatever the outcome"| WR["workflow_run"]
    WR --> CY["consumer<br/>check-and-register.yml"]
    CY -->|"route B: only on<br/>conclusion == success"| CR["octopus-base<br/>common-check-and-register-release.yml"]
    CR --> POLL["poll repo1 for the artifact<br/>45 attempts x 120s"]
    POLL --> RR["common-register-release.yml<br/>the shared tail"]
    RR --> LOG["repository_dispatch: register-release<br/>to octopus-release-log"]
```

Route A is off by default but is the route to use. Route B is how most components still register,
which is why a release that fails **after** publishing never registers: route B is gated on the
release run succeeding.

> `common-check-and-register-release.yml` reads `github.event.workflow_run.*` but declares no
> `workflow_run` trigger of its own. It is silently coupled to being called from a
> `workflow_run`-triggered caller; calling it any other way leaves those fields empty.

---

## Phase A — publish to Maven Central

### Routing: which registry each publication goes to

By default every Maven publication a build declares goes to Maven Central and nowhere else. A
publication can be sent to **GitHub Packages instead** by naming it in
`github-packages-publications`, as a project-qualified selector — `":module:shadow"` for a
subproject, `":shadow"` for the root, split at the last colon exactly as a Gradle task path reads.

This exists for a **distribution artifact that must remain resolvable by Maven coordinates** — a
shadow jar, a Spring Boot executable jar. Such an artifact is fetched by a build tool rather than
depended on by a project, so it spends Central quota that nothing consumes as a dependency; but it
cannot simply move to a GitHub release asset either, because the tool that fetches it resolves
coordinates, not URLs.

Each selector is resolved at configuration time, and every mismatch is an error rather than a
silent no-op:

```mermaid
flowchart TD
    S["selector :project:publication"] --> Q1{"project-qualified?"}
    Q1 -->|no| E1["fails: bare names are rejected"]
    Q1 -->|yes| Q0{"names a publication<br/>after the last colon?"}
    Q0 -->|no| E0["fails: nothing named"]
    Q0 -->|yes| Q2{"does that project exist?"}
    Q2 -->|no| E2["fails, listing the paths that do"]
    Q2 -->|yes| Q3{"does it declare<br/>that publication?"}
    Q3 -->|no| E3["fails, listing the ones it declares"]
    Q3 -->|yes| Q4{"does it declare a repository<br/>named GitHubPackages?"}
    Q4 -->|no| E4["fails: nowhere to publish to"]
    Q4 -->|yes| GHP["GitHubPackages — and the same<br/>publication is disabled everywhere else"]
```

A publication nobody names keeps its existing destinations. Selectors are qualified because **a
publication name is not unique across a multi-project build**: a repository whose modules all name
their publication the same way — a common shape — would otherwise have the project inferred from
whichever one happened to declare a `GitHubPackages` repository. That made two things silent: a
named publication in a project without that repository routed nowhere and said nothing, and adding
the repository to a second module started routing it without the input changing.

> A publication routed to GitHub Packages is disabled for **every** other target, including
> `publishToMavenLocal`. That last one matters: the publication guard below inspects mavenLocal as
> a proxy for what Central would receive, so a routed publication must not appear there or the
> guard would demand a `fat-jar-publication-allowlist` entry for an artifact Central never sees.

Routing is derived from the input by a generated init script, applied wherever the release runs
Gradle: the validation step, the guard, the Sonatype upload and the GitHub Packages publish.
Nothing in a consumer's build script names publish tasks, so a renamed publication cannot silently
start publishing to the wrong registry. Covered by
`.github/scripts/test/publication-routing-fixture.sh`.

> `nexusPublishing` binds every publication to the `sonatype` repository, and the upload runs the
> aggregate `publishToSonatype`. That is why the routing has to be applied to the Sonatype step as
> well — without it a routed publication still reaches Central.

### What runs when

| step | runs when |
|---|---|
| Central preflight | `publish-to-nexus` and no `resume-deployment-id` |
| Validate publication routing | `github-packages-publications` non-blank — **nothing else** |
| Gradle build, docker build and push | fresh build or dry run. Skip on finish, Portal resume or verified complete Packages-only retry |
| Publication guard | `publish-to-nexus`, no `resume-deployment-id`, not finish mode — **including dry-run** |
| Central checksum check | `publish-to-nexus`, no `resume-deployment-id`, not finish mode — **including dry-run** |
| Publish to Sonatype | not dry-run, `publish-to-nexus`, no `resume-deployment-id`, not finish mode |
| Publish via Central Portal | not dry-run, `publish-to-nexus`, not finish mode |
| Check Central serves every file before finishing | finish mode |
| Check GitHub Packages before finishing | routed files on a real finish, Portal resume or Packages-only release |
| Publish to GitHub Packages | not dry-run and `github-packages-publications` non-blank — when checked, only if every file is absent |

*Finish mode* is set by the preflight; see
[Finishing a half-published release](#finishing-a-half-published-release). It is never set in a
dry run.

So `publish-to-nexus: false` with a non-blank `github-packages-publications` makes GitHub Packages
a repository's **only** Maven target. That combination is also why the validation step is gated on
the input alone: every other Gradle invocation is skipped, so a misspelled publication name would
otherwise survive a green dry run.

**Validation runs before the build**, and therefore before the docker push and both publishes. It
executes no tasks and needs only the version, so it can afford to be first — and it has to be: it
once ran after the ghcr push, where a typo in the input published an image and only then failed
the release. The fixture asserts that order against the workflow file.

The GitHub Packages step runs **after** the Central publish has fully succeeded — not because the
two registries are equally permanent. They are not: Central is immutable, while a GitHub package
version can be deleted, for a public package until it passes 5,000 downloads. The order buys the
**failure state we would rather be in**. Central fails in far more ways, so putting it first means
the common failure happens before anything is written to GitHub Packages and leaves nothing to
clean up; if Packages fails next, inspect the files before retrying. Keep complete versions.

> Publishing needs no PAT: the ambient `GITHUB_TOKEN` suffices. **Reading does** — that registry
> authenticates every read, so a routed artifact is not reachable the way a Central one is. How
> that credential is provisioned is a rollout concern and is maintained outside this repository.

### Build, guard, stage, close

The job checks out (the default ref for `public`, `commit-hash` for `hybrid`), verifies the
built commit can be tagged **before** building anything, sets up Java, asks Maven Central whether
this version is already published, and only then runs `./gradlew build`.

> **The order matters and is not what the irreversible/reversible split suggests.** For a
> `docker-image` component the image is pushed *before* the publication guard runs, so a guard
> rejection — or any later failure — leaves a pushed image behind that nothing removes. The
> tables below track Central, the tag, the Release and the log; the container registry is a fifth
> piece of state they do not cover. That ordering is #190.

**The Central preflight** stops the release on exactly one verdict: **every** coordinate the
upload would send is already published, which means the close step provably cannot succeed.
Everything else warns and proceeds — a partial overlap, an unanswered repo1, an unlistable
publication set, either ceiling running out, a missing helper. The asymmetry is deliberate: the
check can only ever save a build that was going to fail, so it must never become a new reason a
valid release does not run. It is the exact opposite of the taggability check beside it, which
fails closed.

These scripts work together. An inconclusive preflight allows the build to proceed.

| File | Does |
|---|---|
| `central-preflight-step.sh` | Runs the listing under a **300s** ceiling, passing `-Pnexus=true` and the version properties so the set matches what the real upload sends, then hands the result over. |
| `list-publications.init.gradle` | Produces the coordinates from Gradle's publication model — no compilation — in a task, `octopusListPublications`, so after every configuration callback of the build, including a publication it adds in its own `projectsEvaluated`; and filters them to the release version. Leaves out the publications named in `github-packages-publications`, which never reach Central, and names each one with its selector in the step's output; the filter is per publication, so a coordinate that a Central publication still uploads stays listed. The filter applies only when the routing step would accept the whole list: one entry it would reject — unparseable, an unknown project or publication, or a project without a `GitHubPackages` repository — switches it off for every entry, with a *Routing list not applied* warning. Ignoring just that entry would let the valid ones drop their publications, and the coordinates left over could all be on Central, so a typo would surface as "already published" instead of at `Validate publication routing`. |
| `central-files-served.sh` | Finish mode checks every expected file before tagging. For a 429, 5xx or connection failure it retries twice, waiting up to 30 seconds per retry. If a file is missing or Central remains unreachable, dispatch the release again later. For unknown packaging, inspect the files manually before using `recover-release.sh`. |
| `repo1-files.sh` | Sourced by `portal-publish.sh` and `central-files-served.sh`: the files a coordinate must have on repo1 (pom; for a jar packaging also jar, sources and javadoc, for `atlassian-plugin`, `bundle` and `maven-plugin` jar and sources; the Gradle module when the pom announces one; an `.asc` each), read from the coordinate's pom. |
| `list-routed-files.init.gradle` | Lists the files "Publish to GitHub Packages" would upload for each routed publication, with the repository URL, from the publish tasks the routing script selected, in a task of its own so that it reads them after every configuration callback of the build. Run with exactly that step's environment, so a build that shapes its routed publication on `OCTOPUS_GITHUB_PACKAGES_URL`, or signs it, is listed as it will be published. Compared with a real publish in `publication-routing-fixture.sh`. |
| `github-packages-presence.sh` | Asks GitHub Packages, with the publish step's token, for every listed file of every routed publication. Publish when no file of any is there, skip when all files of all are, fail on anything else — a publish that died part-way leaves the first files. |
| `central-preflight.sh` | Checks each coordinate on repo1 with a HEAD request. All requests and retry delays share a **90 s** budget by default. Each request gets at most 20 s or the remaining budget, whichever is shorter. After HTTP 429 or 5xx, the script retries up to twice, after 5 s and 10 s, only if the delay leaves time for another request. It logs the HTTP code for inconclusive checks and does not retry dropped connections. |

The listing is essentially the whole cost: on the canary the repo1 sweep measured **0.09s** and
**0.07s** in two runs, against step totals of 9s and 13s (octopus-test runs 33390083635 and
33393050098, one publication each). Which is why it gets the larger ceiling.

Both ceilings fall open: exceeding either is a warning, never a failure.

> When it does stop, it separates the two situations Sonatype's identical error string conflates.
> It checks two of the four release-state facts — the `v<version>` tag and its GitHub release —
> and nothing else; the release-log entry is the fact it cannot see, which is why the
> release-the-next-version message still tells you to go and check it. Both present: release the
> next version. Either one confirmed missing — a tag whose GitHub release never appeared included
> — that is [#189](https://github.com/octopusden/octopus-base/issues/189), a recovery rather than
> a re-dispatch, so a tag alone routes to the recovery. The state stays unknown — and the
> message says so, listing all three facts to check by hand — when either lookup fails for a
> reason other than a 404, and also when it cannot look at all: no `GITHUB_REPOSITORY`, or no
> `gh` on the runner. In dry-run every stop degrades to a warning.

> Skipped entirely by `publish-to-nexus: false` and by `resume-deployment-id`.

Before the upload, the **publication guard** inspects what would reach Central by publishing to a
throwaway local repository first. It refuses two independent things.

**A publication carrying a version other than the one being released** — most often Gradle's
`unspecified`. That refusal also fires for a publication with no archive at all, a BOM or a plugin
marker, because the set is enumerated from the generated POMs.

**An artifact unfit for Central as a dependency**, on either of two complaints: *not a library* —
an `-all` classifier or a `BOOT-INF/` entry — and *too big*, over `max-central-artifact-mb`.

The target policy is a size ceiling with **no exception**. It is 8 MB organisation-wide, because
the quota is shared: an artifact over it is routed elsewhere whether or not it is a genuine
dependency. A repository may set a *lower* `max-central-artifact-mb` as a stricter local
threshold; a higher value is rejected outright rather than honoured, and no input exists whose
purpose is to grant a size exemption.

**One temporary bypass stands in the way of that being literally true.**
`fat-jar-publication-allowlist` is keyed by artifactId, so it waives size as well as the name
rules — for a plain oversized library too, not only for a fat jar. That is a side effect nobody
wants and one more reason the input is going; it survives only for the staged migration, is
**deprecated**, and warns on every use. TD-006 removes it, and the ceiling is exception-free at
that point rather than today. See the Developer Guide for which remedy fits which complaint.

> The guard runs in dry-run too, deliberately, so a dry run rehearses it. It is skipped by
> `publish-to-nexus: false` **and** by `resume-deployment-id` — a resumed publish is never
> re-inspected.

**Checksum files.** Central counts every uploaded file against the org's monthly File Count, and
needs only `.md5` and `.sha1` of each. So the upload passes
`-Dorg.gradle.internal.publish.checksums.insecure=true`, which stops Gradle writing `.sha256` and
`.sha512`. Each artifact file then goes up with `.md5`, `.sha1`, `.asc`, and the `.asc`'s own `.md5`
and `.sha1`. Gradle 9.7 and later write no checksums of signatures, which leaves `.md5`, `.sha1` and
`.asc`. The property is internal: a Gradle that ignores it writes `.sha256` and `.sha512` without any
error. The **Central checksum check** makes that an error. It publishes the same Central publications
again, with the flag and unsigned, into a throwaway `file://` repository (mavenLocal writes no
checksums), and refuses every **extra file** there. A file is allowed only if it is one of:
- an artifact file in the guard's view;
- that file's `.md5`, `.sha1`, `.asc`, `.asc.md5` or `.asc.sha1`;
- `maven-metadata.xml`, or its `.md5` or `.sha1`.

Anything else is refused, most often a `.sha256`/`.sha512` or a publication routed away from
Central. Every artifact file in the guard's view must also be in that repository, which proves the
check ran for it; if one is not (for example, the build skips publish tasks by repository name), the
check fails, classified `unknown`. What Central needs beside each artifact file is not checked here:
the Central Portal validates that, and the Portal publish step classifies its refusal.

An extra file is classified `deterministic`: nothing was staged, so a re-dispatch after the fix is
safe. Covered by
`.github/scripts/test/central-checksum-fixture.sh` (a real build on two Gradle versions) and
`.github/scripts/test/central-checksum-scenarios.sh` (the rule and the wiring).

The upload itself is `./gradlew publishToSonatype closeSonatypeStagingRepository`.

> The Nexus2-compatibility `release` transition — `closeAndReleaseSonatypeStagingRepository` — is
> deliberately **not** used. It leaves the deployment `closed` and nothing ever reaches Maven
> Central. Publication is driven through the Portal API instead, below.

`staging-profile-id` (default `org.octopusden`) is bound to the publishing plugin through an
injected init script. It has two further, undocumented effects: it is the namespace the
coordinate guard checks, and it filters the Portal deployment search (`portal-publish.sh:135`
appends `&profile_id=` only when it is set; blank leaves the search unfiltered, which is benign
because the key-suffix match still pins the deployment). **Leaving it blank disables the namespace half of that guard** — the
version comparison and the "no coordinates at all" check still run, and the script says so with a
`::warning::` annotation rather than failing.

### Publishing through the Central Portal

`.github/scripts/portal-publish.sh` takes over after the upload and runs six phases:

| # | Phase | Poll | Deadline | Default |
|---|---|---|---|---|
| 1 | Locate the Portal deployment for our staging repository | 15 s | `SEARCH_DEADLINE` | 600 s |
| 2 | Wait for `VALIDATED` | 15 s | `VALIDATE_DEADLINE` | 1800 s |
| 3 | Coordinate guard — the deployment must be the one we built | — | — | — |
| 4 | Publish (**irreversible**) | — | max 5 attempts | — |
| 5 | Wait for `PUBLISHED`, or for every required file of each GAV to resolve on repo1 | 20 s | `PUBLISH_DEADLINE` | 2700 s |
| 6 | Verify every coordinate resolves on repo1 | 30 s | `CENTRAL_DEADLINE` | 1800 s |

All deadlines are environment-overridable, which is how the offline scenario suite runs them in
seconds.

The states being waited on are Sonatype's, not ours. Which wait a run dies in decides how the
failure is classified, and therefore what an operator may do next:

```mermaid
stateDiagram-v2
    direction LR
    [*] --> PENDING: upload, then close
    PENDING --> VALIDATING
    VALIDATING --> VALIDATED
    VALIDATING --> FAILED
    VALIDATED --> PUBLISHING: our publish call - irreversible
    PUBLISHING --> PUBLISHED
    PUBLISHED --> [*]: resolvable on repo1

    note right of VALIDATING
        VALIDATE_DEADLINE 1800s
        giving up here = resumable
    end note
    note right of PUBLISHING
        PUBLISH_DEADLINE 2700s
        every required file on repo1 = done,
        whatever Portal still says;
        giving up here = resumable
    end note
    note right of FAILED
        deterministic: a FAILED deployment
        can be neither published nor resumed
    end note
```

**Phase 3** parses `.purls[]` from the deployment status and refuses to publish if the version
does not match `BUILD_VERSION`, if any group falls outside the staging profile's namespace, or if
there are no Maven coordinates at all. It exists to stop a wrong `resume-deployment-id` from
publishing someone else's work.

**Phase 4** never re-POSTs blindly. An inconclusive response (400/404/409/422) is reconciled
against the deployment state after a settling window, because a late 400 usually means "no longer
`VALIDATED`" — i.e. the publish already went through. Only a deployment still sitting in
`VALIDATED` is treated as a genuine refusal.

**Phase 5** polls `/status` and, once per poll, also asks repo1 for the files of the deployment.
Portal can say `PUBLISHING` long after repo1 serves everything, and Central copies a version
directory file by file, so one served file proves nothing. Portal's purls carry no qualifiers (one
entry per GAV), so the files come from each GAV's pom, read once from repo1 (the only GET in
phase 5; every other check is a HEAD). The packaging is the direct child `<packaging>` of the root
`<project>`, read with an XML parser, so comments and `<packaging>` elements nested elsewhere do not
count. A pom that does not parse counts as `jar` (more files required); a transfer that does not
complete means "not yet". A packaging that is not a plain token counts as unknown.

| Packaging | Files awaited, each also with its `.asc` |
|---|---|
| `pom` | `.pom` |
| `jar` (also when `<packaging>` is absent) | `.pom`, `.jar`, `-sources.jar`, `-javadoc.jar` |
| `atlassian-plugin`, `bundle`, `maven-plugin` | `.pom`, `.jar`, `-sources.jar` (no javadoc: Central accepted `octopus-jira-api-plugin` 2.1.2 without one) |
| anything else (`war`, `ear`, `aar`, unknown) | no known file set: the shortcut stays off for the deployment and the wait is for `PUBLISHED`; phase 6 checks that coordinate by its pom only (every other coordinate in full), with an *Only the pom checked on Maven Central* warning naming it |

A pom that carries Gradle's `published-with-gradle-metadata` marker adds its `.module` file. The
`.md5`/`.sha1` checksums, other classifier artifacts (for example `-tests.jar`, `-all.jar`) and the
attached artifacts of pom-packaged GAVs are not awaited, and phase 6 does not check them either.

Only a 404 means a file is missing. A 429, a 5xx or a transfer that did not complete is logged as
"repo1 did not answer for <file> (HTTP <code>)" and still means "not yet" — never "not found", which
sent the reader of octopus-base#273 after the wrong problem. Both phases respect a numeric `Retry-After` from repo1 up to 300 seconds or the
phase deadline. Phase 5 continues polling the Portal during that pause. If the Portal reports
PUBLISHED, phase 6 waits out the remaining pause before contacting repo1. A file once served is not asked
about again, so a poll costs one request for the first file still awaited.

**Phase 6** requires repo1 to serve every one of those files, also when the Portal reported
`PUBLISHED` first and the phase-5 shortcut never ran; when the shortcut did run, it is not repeated.
It is the last check before the tag, and with registration inside the release run (route A) the only
one before the registration. It polls every 30 s up to `CENTRAL_DEADLINE`; giving up is
`resumable`, and the error says whether files were missing or repo1 did not answer.

When every file answers 200, `/status` is read once more: `FAILED` fails the run (deterministic),
anything else counts the deployment as published, a transport error or a 401/403 on that read
included (repo1 has already confirmed). The log lists the purls, each GAV's packaging and
the awaited files, and says it was confirmed via repo1 while Portal still said `PUBLISHING`; phase 6
and the rest continue as after `PUBLISHED`. A missing file or a repo1 error only means "not yet".
The shortcut also runs while `/status` is unreachable (5xx, 404, transport error; the state is
logged as unknown). It runs before the deadline test and each HEAD may take up to 10 s, so the
deadline can be overshot by up to the number of files times 10 s. `PUBLISH_POLL_SECONDS` (default
20) is the poll interval and must be a positive integer.

> **The deadlines can exceed the outer budget.** Sequentially they permit 6900 s ≈ 115 minutes
> inside this script alone, against a TeamCity poller timeout that was 60 minutes when the
> deadlines were written. In practice the phases after `PUBLISHED` cost seconds, which is why the
> arithmetic has not bitten. `PUBLISH_DEADLINE` is the only deadline set from a measurement —
> one observed 32-minute publish — not from a guess.

### Publish classification

The verdict travels as **log lines**, not step outputs, because reusable-workflow step outputs
are unreliable on failed runs. Anything consuming them scrapes the log.

Three different places emit it, and knowing which one spoke tells you which stage failed:

| Emitter | Covers | Classes it can emit |
|---|---|---|
| `central-preflight.sh` | before the build — the version is already on Central | `deterministic` |
| `portal-publish.sh` | the Portal phases — search, validate, guard, publish, verify | `published`, `deterministic`, `resumable` |
| step *Diagnose & classify Sonatype publish failure* | the Gradle upload/close stage, before the Portal | `deterministic`, `resumable`, `transient`, `unknown` |

Only one of them ever speaks per run. The preflight stops before anything is built, so the other
two are never reached; and between those two, the Portal script drops a marker file when it
classifies and the workflow step stays quiet if that marker is present. `transient` and `unknown` therefore only ever describe a failure *before* the Portal took
over; the script has a `fail_transient` helper but no code path reaches it.

| Class | Retryable | Meaning |
|---|:---:|---|
| `published` | no | Success — everything is `PUBLISHED` and resolvable on repo1. |
| `deterministic` | no | Validation errors, 401/403, a `FAILED` deployment, wrong version or namespace, more than one staging repository. Retrying cannot help. |
| `transient` | **yes** | Unambiguous infrastructure signals (5xx, timeout, connection reset or refused) **before anything was staged**. The only retryable class. |
| `resumable` | no | A staging repository or deployment already exists. Gradle flow: a plain re-run would upload the version a second time, so re-dispatch with `resume-deployment-id` — or, once Central serves every artifact, re-dispatch a hybrid-flow release without it, which [finishes](#finishing-a-half-published-release) it. Maven flow: *Finish publication* never uploads, so **Re-run failed jobs** on the same run is the recovery. Before Central serves the version, do not restart the release from the external system that dispatched it: a new run uploads the version again and Central rejects it. |
| `unknown` | unknown | Nothing matched. There is no evidence a retry will help. |

Companion markers: `RELEASE_PUBLISH_DEPLOYMENT_ID`, `RELEASE_PUBLISH_COMPAT_KEY`, and — for
`resumable` only — `RELEASE_PUBLISH_RESUME_DEPLOYMENT_ID`.

> **A fully successful, irreversible publish can be reported as a failed run.** If artifacts reach
> `PUBLISHED` but repo1 does not serve every file within `CENTRAL_DEADLINE` — or does not answer,
> as when Central rate-limits the runner — the run is classified
> `resumable` and goes red. The same is true when `PUBLISH_DEADLINE` expires while the deployment
> is still `PUBLISHING` and repo1 does not yet serve every required file — Central may finish minutes
> later, and the release is then published, untagged and unregistered.

### `resume-deployment-id`

The emergency knob for a run that died past the upload. When set, the Gradle upload is skipped
and the named existing deployment is published instead, so the version is not uploaded twice.

**It is unreachable for most consumers as things stand.** It is a `workflow_call` input, and a
caller must expose it in its own `workflow_dispatch` inputs to use it — but consumer `release.yml`
files are `repository_dispatch`-only. Using it today means editing the consumer workflow first.
The Maven flow has no such input at all; the caller sets `RELEASE_FLOW=maven` so the script
names **Re-run failed jobs** as its recovery.

> **A repository that also routes a publication should expose it.** Splitting a release across two
> registries adds a state a resume can repair — Central published, the package missing — so the
> knob is worth more there than in a Central-only repository, and it still has to be wired in by
> hand.

Resume composes with routing. The Portal publish treats an already-`PUBLISHED` deployment as
success and verifies it, and the GitHub Packages step is **not** gated on `resume-deployment-id`,
so a resumed run reaches it and can finish a half-published release.

> With one caveat that decides whether a resume works at all: if the earlier run had already
> published to GitHub Packages, the resumed run tries the same version again and the registry
> refuses it. **Delete that package version first** — see
> [Failure shapes](#failure-shapes) — or the resume dies on the step that had already succeeded.

---

## Phase B — record the release

### Tag and GitHub Release

The tag is `v` + the build version. Three things about this job are worth knowing:

**The taggability pre-check runs before the build.** GitHub refuses to point a tag at a commit
carrying a workflow file that exists on no branch head, unless the token may modify workflows —
which the Actions `GITHUB_TOKEN` never may. The release checks this up front and refuses rather
than publishing a version it cannot tag. Under dry-run the check is *weakened* to a warning
rather than skipped, so the dry-run canary cannot catch the case it exists for.

**The tag is waited for before the release is created.** `gh release create --verify-tag`
performs its own lookup through a different read path, and that read can miss a ref committed
milliseconds earlier. `.github/scripts/wait-for-tag-ref.sh` polls the exact GraphQL query
`--verify-tag` uses until the ref is readable. `--verify-tag` is deliberately kept rather than
dropped as redundant: without it, `gh` would create the tag *itself* at the default-branch head —
a stale-code release.

**The release carries a run stamp.** An HTML comment `<!-- octopus-release-run: <run_id>/<attempt> -->`
identifies which run produced it. Registration uses it to resolve the version that was actually
released, rather than whichever tag sorts highest. Two releases do not carry it: one created by the
#189 reconciler, which has no run to name, and `octopus-base`'s own release, whose workflow never
added the stamp. Registration falls back to the highest-sorting tag for those.

**Maven: the release can publish a file here instead of anything on Central.** With
`release-artifact` set, phase A is replaced by `mvn package`: nothing is deployed, the Sonatype and
GPG secrets are not required, and the one file the pattern matches is attached to the GitHub
Release. Registration needs `register-release-immediately: true` — the other route polls Central.
That inverts a rule of this job. The `pom.xml` the Maven flow attaches is a convenience copy and
may never fail the release; the release artifact *is* the publication, so the release is published
only once it holds a file of that name, fully uploaded, with the sha256 of the file this run built.
A same-named file with other content — a draft left by a run that built another commit — is
refused, never replaced. An upload that fails leaves the release a draft, and **Re-run failed
jobs** finishes it, replacing the empty asset the failed upload can leave behind. Covered by
`.github/scripts/test/tag-and-release-scenarios.sh`.

### Registration

Two routes reach the release log, and **both can be wired at once**. Both are a
`repository_dispatch`; the file is written by the workflow in `octopus-release-log`, which only
ever prepends. The #189 reconciler is the exception and writes the file directly, because a version
that is not the newest cannot be prepended without breaking the ordering internal post-processing
reads — see [ADR 0005](adr/0005-reconciliation-writes-the-release-log-directly.md).

**Route A — immediate.** `register-release-immediately: true` runs registration inside the release
run, right after the tag. Off by default; it is the route to use. It needs no request to Central of
its own: for a release published through the Portal, the publish confirms that Central serves every
file before the tag (phase 6) — a release that does not publish to Central, such as a
`release-artifact` one, registers with no Central check, as it has nothing there — and a
Maven release whose Central plugin left no deployment id stops before the tag instead of skipping
that check. Keep Maven logging enabled. Without a Portal deployment ID, the workflow requires
both a standard Maven deploy goal and an upload confirmation. JVM diagnostics alone cannot
confirm a deployment.

A failed registration request turns the release run, and the TeamCity build that waits
on it, red. Registration is still an asynchronous dispatch: the run does not wait for the entry to
be written.

**Route B — after the artifact appears. Deprecated.** `common-check-and-register-release.yml`,
triggered by `workflow_run` on the completed release, polls Maven Central until the artifact is
resolvable and then registers. Most components still use it. It repeats a check the release run
has already made, from a shared runner Central may be rate-limiting: octopus-components-registry-service
3.3.3 was registered about 17 hours after it was published, its first two attempts having got
nothing but 429s for 90 minutes each, logged as "Artifact not found" (octopus-base#273). It also
registers the wrong version after a dry run (octopus-base#236). To move a component off it, set
`register-release-immediately: true` in its `release.yml` and delete its `check-and-register.yml`,
together with moving it to an octopus-base version that has this phase-6 check.

> The poll is 45 attempts × 120 s ≈ **90 minutes** before it gives up, and the sleep runs even
> after the final failed attempt. `artifact-pattern` is relative to a hardcoded base,
> `https://repo1.maven.org/maven2/org/octopusden`, with `_VER_` as the version placeholder — the
> group prefix cannot be changed by a consumer.

Both routes end in `common-register-release.yml`, which checks whether the version is already in
the log and, if not, POSTs a `repository_dispatch` to `octopusden/octopus-release-log`. The
receiving workflow there creates the component's file if it does not exist and prepends the
version.

That last point is worth seeing, because it is counter-intuitive: **the file is created by the
receiving side**, so a 404 when reading it is the ordinary first-release case and not an error.

```mermaid
sequenceDiagram
    autonumber
    participant R as release run
    participant L as octopus-release-log
    R->>L: GET contents/component.txt
    L-->>R: 404 - a component released for the first time has no file
    Note over R: cannot tell whether it is registered,<br/>so register anyway - fail open
    R->>L: repository_dispatch, event_type register-release
    L->>L: create component.txt if missing,<br/>prepend the version, commit
```

The dispatch is asynchronous and the run does not wait for it. Nothing downstream tells the
release whether the entry landed.

**The duplicate check is an optimisation, not a guarantee, and it is deliberately fail-open.**
Registration is asynchronous, so two callers can both read the log before either dispatch lands;
removing duplicates for good has to happen where the log is written. If the log cannot be read —
a component with no file yet, a rate limit, an unreadable payload — the release is registered
anyway, because a missing entry stalls the pipeline while a duplicate one only repeats
bookkeeping.

> `OCTOPUS_GITHUB_TOKEN` is required for the dispatch but is never declared as a workflow secret.
> It arrives through `secrets: inherit`; dropping that in a consumer breaks registration with no
> signature at the contract level.

---

## Failure shapes

What each kind of failure leaves behind. The columns are the four independent facts that make up
the release state. A fifth destination exists when a publication is routed — see the GitHub
Packages rows at the end.

| Failure | Central | tag | Release | log | Recoverable by the pipeline? |
|---|:---:|:---:|:---:|:---:|---|
| Docker push to ghcr.io fails | — | — | — | — | The run repeats the push up to three times without rebuilding the image; a denied push is not repeated. If it still fails, this run has published nothing to Central or GitHub Packages: start the release again once ghcr.io recovers (hybrid flow: same version and commit). |
| Guard rejects the upload | — | — | — | — | Nothing left on Central, in git or in the log. But a `docker-image` release has already pushed its image by this point — the push runs before the guard — and nothing cleans that up (#190). Fix and re-dispatch. |
| Portal validation rejects the deployment | — | — | — | — | Yes, but a staging repository and a `FAILED` deployment remain on the Portal side. A `FAILED` deployment can be neither published nor resumed — fix the cause and re-dispatch. |
| Version already on Central | published earlier | varies | varies | varies | Caught by the preflight **before the build**. If it is a hybrid-flow release with neither tag nor release, and no newer version is tagged, the run **finishes** it instead — see [Finishing a half-published release](#finishing-a-half-published-release). Otherwise the error names which of the two situations it is — or says the recorded state could not be determined. Nothing is built, so this run leaves nothing behind and the earlier release's artifacts are untouched; what varies is whether that release was recorded. If the tag or the GitHub release is missing, run `recover-release.sh` (below). Otherwise release the next version — after checking `octopus-release-log` for the published version, because a tag and a release do not prove it was registered (see *Registration*). |
| `PUBLISH_DEADLINE` expires while `PUBLISHING` and repo1 lacks a required file (pom, jar, sources or javadoc, or an `.asc`) | **yes, later** | no | no | no | Maven flow: yes, **Re-run failed jobs** on the same run. Gradle flow: re-dispatch with `resume-deployment-id` while the Portal still lists the deployment's components (hours); once Central serves every artifact, a **plain re-dispatch** of a hybrid-flow release finishes it — see [Finishing a half-published release](#finishing-a-half-published-release). Otherwise published, unrecorded. |
| Run dies after the upload for any other reason | **yes** | no | no | no | A hybrid Gradle release can finish after Central serves all files and the commit matches. Otherwise check the original run before manual recovery. |
| Tag created, release creation fails | yes | yes | no | no | Partly — re-run the failed job; it adopts the tag. |
| Registration fails | yes | yes | yes | no | No. `recover-release.sh` writes the entry; it leaves the tag and release alone. |
| GitHub Packages publish fails after Central | yes | no | no | no | Hybrid Gradle can finish after the checks below. Public releases require manual recovery. |
| Run dies after GitHub Packages publish | varies | no | no | no | Keep complete packages. A retry can skip the upload after verification. |

### Recovering GitHub Packages

Read the original Gradle error first. The diagnostic step inspects the routed files even if
the publish failed. If the registry is unavailable, inspect it manually before retrying.

* **Hybrid with Central** — fix the cause and restart with the original commit and version.
  Leave `resume-deployment-id` empty once Central serves all files. With no existing tag,
  release or newer tag, the run verifies the Central POMs and finishes without a second Central upload.
* **Public with Central** — repair Packages first, then use `recover-release.sh` with the original
  commit. That script does not upload packages. Restarting could build a different branch head.
* **Packages only** — retry the same commit and version. If all files exist, the workflow
  checks each POM's `scm/tag` against the checked-out SHA before skipping the build, Docker
  push and package upload. Missing or conflicting commit evidence requires manual verification.

Automatic Gradle recovery checks every existing package POM against the original SHA before
skipping an upload, including hybrid finish and Portal resume. For public recovery with
`recover-release.sh`, verify GitHub Packages manually. Verify older packages without an SCM tag
against the original build before proceeding.

For automatic recovery, an entirely absent set can be uploaded. Keep complete packages and
publish absent ones manually if others are complete. For an incomplete package, upload the
missing files manually or delete only that incomplete version if permitted. Preserve the
original SHA in every manually published POM. Retry once all files are present or all are absent.

---

## What a consumer configures

**Secrets** (`Prod` environment): `OSSRH_USERNAME`, `OSSRH_TOKEN`, `GPG_PRIVATE_KEY`,
`GPG_PASSPHRASE`, `OCTOPUS_GITHUB_TOKEN`. The Sonatype and GPG four are unnecessary when
`publish-to-nexus: false`. **Maven:** they are required whenever `dry-run` is false, unless
`release-artifact` is set.

**Caller workflows**: `release.yml` and `check-and-register.yml`, each a short `uses:` block
pinned to an `octopus-base` tag — never `@main`. The calling job must **not** set `runs-on:`;
`runs-on` and `environment` are set inside the reusable workflow, and setting `environment:` in
the caller adds a second approval gate.

**Pass `secrets: inherit`**, or registration cannot authenticate.

**Maven:** `maven-version` (default `3.10.0`) is the Maven the release runs. On GitHub-hosted
runners the three Maven workflows share a repository cache of the compressed 3.10.0 archive.
The key includes the version and SHA-512 pinned in the workflow. A verified hit needs no
network. Only default-branch pushes, schedules and manual runs can save. A release must
also check out the triggering commit to save. Pull requests only restore. Evict a damaged
entry to allow a fresh save. On a miss or invalid hit, the
fresh download must match the same pin. Other versions and self-hosted runners download
the archive and verify its published SHA-512 — the runner image's own Maven is not used, because the
image changes it under the same label. Downloads start at Maven Central, retried for about two
minutes through the 429s Central answers GitHub runners with (a `Retry-After` reaching past that
goes straight on), then try archive.apache.org. Unpinned versions get the SHA-512 from Central, else from
archive.apache.org. The log names both sources. An archive download is abandoned when it moves
under 100 KB/s for 30 s, not after a fixed time, so a throttled transfer can finish; when every request hangs the step gives up after about 5.5 minutes,
and `timeout-minutes: 10` bounds it in any case. `common-java-maven-build.yml` and
`common-java-maven-sonar.yml` take the same input. Raise it in the caller to move one repository
to a newer Maven. Every job in these workflows runs on `ubuntu-24.04`; `common-java-maven-sonar.yml`
takes a `runs-on` input to override it, the other two have none.

**Maven dependency cache.** Successful default-branch builds on GitHub-hosted runners save
downloads marked as coming only from `central`. The filtered cache has a new key and
does not reuse the previous unfiltered repository. Local installs, mixed origins and snapshot
versions are excluded. A mirror using another repository ID may leave less to reuse.
Empty sets are never saved. The build and release workflows restore into an empty repository
before Maven reads the project. A cache miss or unavailable cache leaves Maven to resolve
dependencies normally. A custom local repository may bypass this optimisation.

Dry runs skip signing key import and can use an older filtered cache after a POM change. Real releases skip dependency
restoration by default. Set `trust-build-cache: true` only if you trust the default-branch build,
its plugins and other cache writers. A repository ID does not authenticate file contents.
Real releases require an exact key and the triggering commit on the default branch.
Releases never write the dependency cache. Distribution caching is independent.

**The GPG secrets are optional** when a repository publishes only to GitHub Packages. An unset
GitHub secret still arrives as an empty `env:` entry, and consumers commonly decide
`signing.isRequired` by asking whether the variable *exists* — so the release exports the
Gradle-facing pair only when both secrets are non-blank, and publishes unsigned when neither is.
Setting exactly one fails the step by name, because half a credential is never intentional.

**`github-packages-publications`** (optional): Gradle publication names to send to GitHub Packages
instead of Central. Requires a publishing repository named `GitHubPackages` in the build script.
Publishing to **this repository's own** registry needs no extra secret — it uses the run's own
`GITHUB_TOKEN`. A shared destination does need one; see `github-packages-repository` below.
Reading the result needs a credential either way; arranging that is a rollout concern, not part of
this contract.

**`github-packages-repository`** (optional, `OWNER/REPO`): send those routed artifacts to a
**shared** registry instead of this repository's own. Blank — the default — changes nothing, so
repositories migrate one at a time. Set, it overrides the URL of the repository named
`GitHubPackages`, leaving the build script untouched; GitHub matches the destination from that URL
alone, which is what lets many projects share one registry.

Requires **`OCTOPUS_SHARED_PACKAGES_TOKEN`** — `read:packages` + `write:packages` on the named repository —
because `GITHUB_TOKEN` reaches only its own. The destination is checked **before any external side
effect**, rather than at the upload, where the failure arrives as a 401/404 that a Maven client
reports as "version does not exist":

- the **shape**, on every run including a dry one — `OWNER/REPO` with a **lowercase owner**, since
  the Maven registry refuses an uppercase one and the URL is assembled in a workflow expression,
  which has no `lower()`;
- the **credential**, only on a release that will use it — present, and still accepted by GitHub.
  A dry run publishes nothing, so requiring a secret it will not use would only stop a rehearsal
  from a context that holds none.

> The credential probe narrows one class: a token GitHub no longer accepts at all — expired,
> revoked or malformed. It authenticates the token itself rather than reading the destination
> repository, so a token carrying only the two documented packages scopes passes it even when the
> registry's repository is private.
>
> It is **not** proof the upload will succeed. Authentication and permission to publish into a
> particular registry are separate questions, and only the upload answers the second. The probe's
> message stays neutral about the cause, because a network failure, a rate limit or a GitHub
> incident is indistinguishable from a stale token at this point — `gh`'s own output is reported
> so the two can be told apart.

> Versions already published do not move — a GitHub Packages version is immutable. A migrating
> repository publishes *new* versions to the shared registry while older ones stay where they were,
> so whatever resolves them must reach both until nothing asks for the old ones.

**Permissions**, when using that input. A reusable workflow can only *narrow* the permissions its
caller grants; it can never widen them. State them on the calling job:

```yaml
jobs:
  release:
    permissions:
      contents: write   # tag and GitHub Release
      packages: write   # publish to GitHub Packages
    uses: octopusden/octopus-base/.github/workflows/common-java-gradle-release.yml@vX.Y.Z
```

> Nothing is blocked in this organisation today: the default token evidently already grants package
> write, which is what lets the existing GHCR push work. It is stated because the failure is
> invisible until it happens — tightening that default, or adopting the input in an organisation
> whose default is read-only, breaks publication with an error that names permissions nowhere.

**Which credential carries the Maven upload**, because the two are easy to conflate:

| Destination | Upload authorised by | `packages: write` does |
|---|---|---|
| this repository's own registry (`github-packages-repository` unset) | the job's `GITHUB_TOKEN` | authorise the upload |
| a shared registry (`github-packages-repository` set) | `OCTOPUS_SHARED_PACKAGES_TOKEN`, whose rights come from the PAT itself | nothing for this upload |

Keep `packages: write` in the example regardless: the same job still needs it for the GHCR push.

---

## Behaviour that surprises people

- **`docker-image` pushes to a hardcoded owner** — `ghcr.io/octopusden/<image>:<version>` — while
  the login uses the repository's own owner.
- **`publish-to-nexus: false` still produces a tag and a GitHub release.** What it skips is the
  Sonatype publish, its secret check, the Portal helper fetch and its ref resolution, the Central
  preflight, the staging-profile init script, the Portal publish and the publication guard.
  Pair it with `register-release-immediately: true`, or route B waits 90 minutes for an artifact
  that will never appear.
- **The public and hybrid version formats disagree.** `public` enforces strict `X.Y.Z`; `hybrid`
  accepts anything matching `[A-Za-z0-9._+-]+`; **route B's version resolution** then requires
  strict `X.Y.Z`. Registration itself does not — the shared tail accepts any non-blank
  single-line value — so a non-semver hybrid version publishes and tags fine and then fails when
  the artifact-check workflow tries to resolve it, while `register-release-immediately: true`
  puts it in the log without complaint.
- **`increment-version-level` advertises pre-release levels that cannot work** — the version
  parser rejects anything that is not `vX.Y.Z`.
- **`skip-extra-tasks` appends, it does not replace.** In hybrid flow the effective value is
  `-x test -x <extra>`, because hybrid already skips tests.
- **The concurrency key must be extended whenever a caller varies a new input.** It currently
  distinguishes run id, attempt, flow type, docker image, `publish-to-nexus`,
  `github-packages-publications` and `github-packages-repository`. Two dry-run variants differing
  in anything else will cancel each
  other — GitHub keeps only one pending run per group.
  **Maven:** real releases share the same `release-<repo>-publish` group, so a repository is
  serialized across both flows, and a third queued release cancels the pending second one —
  including a pending **Re-run failed jobs**, which has changed nothing and can simply be
  re-run again. A run waiting on `Prod` environment approval holds the lease, so approve or
  reject it promptly. Its dry-run key distinguishes run id, attempt, flow type, `java-version`,
  `maven-version` and `release-artifact`.
- **A Maven dry-run compiles and tests nothing** — the only build is inside `mvn deploy`, which
  dry-run skips. The Gradle flow always runs `./gradlew build`. The exception is `release-artifact`:
  its `mvn package` runs under dry-run too.
- **A stranded draft release is finished rather than treated as done.** A draft is invisible to
  the stamp lookup, so leaving one in place would block registration forever. Both flows and the
  reconciler now share `.github/scripts/tag-and-release.sh`, which looks for an existing release
  before it would create one — on every path, including a draft with no tag of its own, which used
  to make the Gradle flow create the tag and then fail with "release already exists". The ref is
  created first and then waited for; publishing a draft is itself a tag-creating operation, so the
  wait covers that too.
- **Registration logic is not separately pinnable.** `common-register-release.yml` is reached
  through a local `uses:` path, so its version is whatever ships in the pinned `octopus-base`
  commit.

## Finishing a half-published release

The commonest way to reach a published, unrecorded release is a Portal timeout: the run uploads,
gives up waiting while the deployment is still `PUBLISHING`, and skips GitHub Packages, the tag
and the release — so registration never happens either. Central completes the deployment by
itself. A resume can finish that only while the Portal still lists the deployment's components,
which it stops doing within hours (octopus-base#263).

So the Central preflight finishes it when the same version is simply **re-dispatched**. When every
Central coordinate is already on repo1 it switches the run to *finish mode* if all of these hold —
otherwise it stops as before and says which one failed:

| condition | why |
|---|---|
| the coordinate listing succeeded | a listing that failed or timed out may have written only part of the set, and finishing skips the upload: a publication it never reached would be tagged and registered without being on Central. The ordinary preflight still uses what it wrote, since it only ever stops on what it found. |
| `flow-type: hybrid` | the checkout is pinned by `commit-hash`, which the re-dispatch carries again, so the tag lands on the commit that was built. The public flow re-resolves the branch. |
| neither the tag nor the GitHub release exists | that is what a run which died before tagging leaves. A tag without a release is a different state, which old versions of real repositories are in, with its own remedy (re-run the failed tagging job). |
| no `v*` tag newer than this version | registration prepends to `octopus-release-log`, and release post-processing reads the first line. Finishing an older version would put it on top; `recover-release.sh` inserts it in order instead. This also refuses a maintenance-line version (1.4.7 while v2.3.0 exists), which an ordinary release would prepend all the same — the price of refusing a stale dispatch of an old version. Tags other than `v` followed by dot-separated numbers are not compared. |
| not a dry run, and the step output could be written | a run that could not skip the upload would only be refused by Central. |

In finish mode the run builds and uploads nothing: the Gradle build, the docker build and push
(the image was pushed before the upload, by the run that died), the guard, the checksum check,
Sonatype and the Portal are skipped. Before anything else it requires repo1 to serve **every file**
of the version — jar, sources, javadoc, Gradle module, signatures — not only the poms the preflight
saw, since Central copies a version file by file and the Portal step that would wait for them is
skipped; a missing file fails the run with nothing done, and a later re-dispatch finishes it. It
then publishes the routed GitHub Packages publications if they are missing — asking the registry
first about each file Gradle would upload, because a version there cannot be published twice and
a publish that died part-way leaves the first files, and failing rather than guessing if it does
not answer or the publication is only partly there — then creates the tag at `commit-hash` and the
release, and the run ends green so registration follows as usual. The routed publications are built from source by that run, from the same commit, not taken from the run that died.

**Gradle checks the original commit.** Published POMs record the checked-out SHA in `scm/tag`.
Before either Gradle upload, all selected generated POMs for that destination must match,
including changes made by XML callbacks. The Portal file check also verifies every served
POM on fresh and resumed releases. Finish mode compares every Central POM before continuing. For older POMs verify the original
build and use `recover-release.sh`. A resume skips the Docker push and checks the exact set
of deployment coordinates before Portal publication. It can verify the commit only after
Central serves the POMs. A mismatch stops GitHub Packages, tagging and registration.
Always use the original deployment ID, version and commit.

**The order in `octopus-release-log` is checked once, not held.** The newer-tag condition is read
when the preflight runs; registration comes later, asynchronously (`check-and-register` on the
finished run, or the dispatch to `octopus-release-log`). A newer version of the same component
that registers in between still ends up below the finished one, because the receiving workflow
prepends. The window is the minutes between the preflight and registration; nothing in this
repository can close it, since only the receiver could insert in order. If it happens, the fix
is the one for any misordered entry: move the line in the component's file in
`octopus-release-log`.

Re-dispatch **only once Central serves every artifact** of the version. Before that the preflight
sees the version free or partly published and the run uploads it again, which Central refuses.
`resume-deployment-id` must be left empty: it skips the preflight, and with it finish mode.

## Recovering a published, unrecorded release

The state this fixes: Maven Central holds the version, and one or more of the tag, the GitHub
Release and the `octopus-release-log` entry is missing. The next release computes the same version
and is refused with `already exists`, so the component cannot release again until the record is
completed. Four components have reached it (#189). Re-dispatching repairs it only in the case
[above](#finishing-a-half-published-release); everywhere else Central refuses a coordinate that
exists, and a re-dispatch cannot change that.

Run it from an `octopus-base` checkout, ideally on a released tag with a clean worktree. Nothing
in the record says which version of the script ran — it leaves no run in Actions, and the
release-log commit records only who ran it — so that is on the operator:

```bash
.github/scripts/recover-release.sh <owner/repo> <version> <built-sha> <group:artifact>[,...]
# then, once the plan reads right:
.github/scripts/recover-release.sh <owner/repo> <version> <built-sha> <group:artifact>[,...] --apply
```

It plans by default and writes nothing. `--apply` re-reads every fact first.

**The two arguments to get right**, both read out of the failed run's log:

- **`<built-sha>`** — the `Built commit` annotation on that run's page, also in its step summary.
  It is the commit that was *built*, which is usually not the branch head: `octopus-cve-automation`
  2.0.3 was published from a commit two behind `main`. It lives as long as the run does — 90 days,
  the organisation's Actions retention setting, measured from an artifact's `expires_at` because
  the setting itself is not readable through the API. A wedge discovered later than that has no
  record of its built commit, and the operator has to establish it another way. Two annotations must not be used as the
  answer. A **dry run** says `(dry run — nothing published)` (`(dry run — nothing released)` on
  `release-octopus-base.yml`). A **resumed** run whose checkout was not pinned says the sha may
  belong to an earlier run and names the Portal deployment it resumed: that is the Gradle `public`
  flow. Neither links to the earlier run —
  find it by that deployment id and take its own `Built commit` annotation. A resumed **Gradle
  hybrid** release is the exception and its annotation says so: that checkout is pinned by
  `commit-hash`, which a resume passes unchanged, so the sha it prints is the built commit.
- **coordinates** — `group:artifact` pairs, comma-separated. A Gradle release lists them in the
  Central preflight block `Publications this release would publish`, before the build; a resumed
  run has no preflight, so take them from the run that published. A Maven release has no preflight
  at all: its `mvn deploy` output names them in the `Uploading to` lines. `octopus-base`'s own
  release prints a `Deployment coordinates` block. Do not read them out of a `pom.xml`: an
  inherited `groupId` and a multi-module build both make that unreliable
  ([ADR 0007](adr/0007-recovery-coordinates-are-attested-not-derived.md)).

**What it refuses, and why that is the answer:**

| It says | What it means |
|---|---|
| Version not published | None of the coordinates are on Central. This is not #189 — nothing published, so re-run the release. |
| Version only partly published | Some coordinates are there and some are not. Central will not accept the missing ones alongside the ones that exist, so neither recovering nor re-running this version can work. Release the next one. |
| Maven Central did not answer | A 5xx, a rate limit or a dropped connection. Unlike the release preflight, which fails open because it can only ever save a doomed build, this writes tags — so an unanswered question stops it. |
| Tag stands at another commit | The tag exists at a commit other than the one given. Nothing is moved: one of the two is wrong, and a tag pointing at stale code is worse than a missing one. |
| Release log cannot be written over | One title, two reasons, and the second line of the refusal says which. Either the module file's lines are not descending, or one of them is not an X.Y.Z version. The insertion works by comparing those three numbers and will not touch a file it cannot read; repairing the file is a separate decision from recording this version, so fix it by hand first. |
| Credential cannot modify workflows | The token lacks `workflow` scope, and GitHub refuses a tag on a commit that touches a workflow file (#180). `gh auth refresh -s workflow`. |

**Warnings it prints and continues past:** adjacent duplicate lines already in the module file
(four real files have them). They are left exactly as they are — a repeated dispatch is how they got
there, and repairing them is not part of recording this version.

**The order of the writes matters.** The tag and the release come first, and the release-log entry
only after both are confirmed. That entry is the one thing with a consumer outside these
repositories: internal release post-processing triggers on a commit to `octopus-release-log` and
takes its build number from the first line of `<module>.txt`. When the recovered version lands on
top — it is the newest — that post-processing should run for it, and the script says so; check that
it did. When it is inserted below, post-processing runs and stops at its own "release version is
new" check, which is expected and harmless.

**What it deliberately does not do:** check whether `<built-sha>` is reachable from the default
branch. A release branch that was squash-merged and deleted leaves a legitimate commit no branch
reaches, so the answer could never refuse anything — and it would be reassuring in the one case
worth catching, since a branch head reports as reachable too. The commit is your attestation
([ADR 0007](adr/0007-recovery-coordinates-are-attested-not-derived.md)); what the script verifies is
that it exists. It also does not restore the released `pom.xml` asset that the Maven flow attaches
from its build job's artifact. If the component's releases carry one, attach it by hand
straight away, before the release becomes immutable.
