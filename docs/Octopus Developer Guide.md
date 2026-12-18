# Setup

1. Create GitHub account
2. Ask the project owner to add you to the Octopus contributor list for the required repositories
3. For each cloned repository, set your private email via the command 'git config --local user.email <your_private_email>', to avoid commits from corporate domain accounts

# Contribution policies

- For each change, create a feature branch (direct commit to the 'main' branch is forbidden)
- Use naming conventions for branches and pull requests (see below)
- Merge with squash strategy (merge&commit strategy is forbidden in order to keep linear history)
- For pull requests, specify additional parameters on the right sidebar: assignee, linked project, labels (Documentation, Bug, Enhancement, etc)

## Additional policies for Python code

- All Python code have to be packaged properly and installable with `pip` routine from `PyPI`. 
- Repository have to be labeled with `pypi-package`.
- The way recommended to run high-level code: `python -m <module_name>`.
- The way recommended to run unit-tests: `python -m unittest discover -v`.

## Additional policies for general Docker image-only code

- Please use `ENTRYPOINT` directive for runnable images to start a container instead of `CMD` one.

# Working with issues and pull requests

Fill in the following parameters for issues and pull requests (PR is treated the same way as issue in GitHub):
- assignee - can be multiple
- reviewers - assign only when your PR is ready for review
- project - to be visible on a project board
- labels (bug, documentation, enhancement, build, etc) - required for nice Release Notes (see the section 'How to use labels' for details)

## How to use labels

We use the following labels
- bug - fixing defects in the code of the module
- documentation - changes in documentation
- enhancement - new functionality or improvement
- build (custom) - changes in workflow actions
- dependencies (automatic) - used by dependabot, will be introduced later

# Naming Conventions

## Repository names

- lowercase
- hyphen `-` as a delimiter
- `octopus-` prefix

Template: `octopus-abc-def`
Examples: `octopus-parent`, `octopus-versions-api`

## Project names

Project name is the same as a repository name

## Branch names

- issueid-brief-description: if there is an issue for the change
- brief-description: if there is no issue 

Examples: `13-fix-npe-on-start`, `12-support-security-champ`, `fix-typo`

## Pull Request names

If there is a related issue, specify its id in the PR description, e.g. `#123`. 
Use GitHub keywords to automatically close the related issue, for example `fixes #123` or `closes #123`. See https://docs.github.com/en/get-started/writing-on-github/working-with-advanced-formatting/using-keywords-in-issues-and-pull-requests

If the change requires specific (explicit!) actions on deploy (for example, configuration changes), please mention it in the PR description, e.g. "Requires configuration changes!".
This message will be visible in the Release Notes summary, which will help teams properly prepare to deployment.

## Group Id, Artifact Id

- **groupId** should start with `org.octopusden.octopus.` prefix.
  - For example: *groupId* = `org.octopusden.octopus.employee`, *groupId* = `org.octopusden.octopus.vcsfacade`.
- **artifactId** may optionally include `octopus` prefix if it is meaningful.
  - For example: *artifactId* = `octopus-parent`, *artifactId* = `cloud-commons`.

## Package names

Package name should start with `org.octopusden.octopus.` prefix.

## Additional rules for Python repository and package name

- `oc-` prefix on repository name.
- `oc-` prefix on package name.
- `oc_` prefix on module name.
- hyphen `-` is the delimiter for repository and package name, while underscore `_` is that for module name.
- repository name template: `octopus-oc-<sub_section>-<package_name_without_oc_prefix>`, where **sub_section** may be complex, see below.

**Possible values for *sub_section***:
- `corelibs` - for core low-level libraries used in high- and middle- level packages
- `base-libs` - for middle-level libraries used in middle- and high- level jobs but not runnable themselves
- `base-jobs` - for runnable midle-level modules (jobs)
- `srv-libs` - for high-level libraries used in high-level jobs but not runnable themselves
- `srv-jobs` - for high-level modules, runnable

**Example**:
- **Module**: `oc_sql_helpers`
- **Package**: `oc-sql-helpers`
- **Repository**: `octopus-oc-corelibs-sql-helpers`

## Additional rules for Docker images repository and tag name

Docker image may be a side-build for *Python* or *Java* package (if it is an executable module), or a general image-only build.

For *Java* and *Python* side-builds the repository and package names are described above.

For *general image-only* builds the repository name should follow the same rules as for *Python* code except that `oc-` suffix is to be replaced with `di-` one (means `Docker Image`).

It is also recommended to develop a signle image family from single repository. This means all tag part before *version separator* `:` should remain the same within images build from that repository and last part have to be different only.

Image tagging should follow the template:

`${DOCKER_REGISTRY_HOST}/${REPOSITORY_OWNER}/${DOCKER_IMAGE}:${BRANCH_OR_RELEASE_VERSION}`

where:
- *DOCKER_REGISTRY_HOST*: the registry to deploy image to. Currently `ghcr.io`.
- *REPOSITORY_OWNER*: **octopusden** always — the shared release workflow hardcodes it in the
  push target, even though it logs in as the repository's own owner.
- *DOCKER_IMAGE*: the `docker-image` input of the release workflow. It defaults to nothing and is
  **not** derived from the repository name, so a repository whose image should match its name has
  to say so explicitly.
- *BRANCH_OR_RELEASE_VERSION*: the branch the image is built from for development versions (short
  name, without `/refs/...` prefixes), or the release version:
    - **Have to be free from extra garbage and spaces**. This means:
        - Use `X.Y.Z` format for release versions, where *X, Y* and *Z* are integers. **Do NOT**
          use extra prefixes like `v.`, `ver.` and so on. Note this is the *image* tag; the git
          tag the release creates deliberately does carry a `v` prefix (`v2.0.1`).
        - **Do NOT** use space characters in branch names.

The shared release workflow pushes the image under exactly one image tag — the version. It does
**not** push a `latest` image tag; if a repository needs one, that is a manual convention, not
something the pipeline provides. (The git tag is a separate thing, always created, and unlike the
image tag it carries the `v` prefix.)

# Functional Tests In Gradle And CI

## Gradle task naming

- Canonical task name for functional/integration tests in Octopus Java services is `ft`.

## Lifecycle wiring

- Do not bind `ft` to `build`/`check` by default.
- Keep `ft` explicit and run it in dedicated workflows/jobs.
- If a repository intentionally requires FT in the default lifecycle, document this in the repository README and workflow comments.

## GitHub Actions reusable workflows

- `common-java-gradle-build` and `common-java-gradle-release` are shared across repositories, as
  are their Maven equivalents and `common-check-and-register-release`, `common-register-release`
  and `common-docker-build-deploy`. Everything matching `common-*.yml` is public API; see
  [`.github/README.md`](../.github/README.md) for the full contract and
  [Octopus Release Pipeline](Octopus%20Release%20Pipeline.md) for what the release ones do.
- Release workflow should not assume repository-specific task names.
- Use `skip-extra-tasks` in `common-java-gradle-release` only for tasks that really exist in the target repository.

Example for a repository that requires explicit `ft` exclusion:

```yaml
jobs:
  build:
    uses: octopusden/octopus-base/.github/workflows/common-java-gradle-release.yml@<tag>
    with:
      flow-type: hybrid
      java-version: '21'
      skip-extra-tasks: ft
```

Example for a repository that does not need extra exclusions:

```yaml
jobs:
  build:
    uses: octopusden/octopus-base/.github/workflows/common-java-gradle-release.yml@<tag>
    with:
      flow-type: hybrid
      java-version: '21'
```

### Resolving from the Maven Central mirror (trial)

Maven Central rate-limits GitHub-hosted runners with HTTP 429, and a build that cannot reach it
fails: retries and caches do not cover a limit that lasts for an hour, or a dependency the cache has
not seen. `resolve-from-central-mirror: true` makes the build resolve from
[Google's mirror of Maven Central](https://maven-central.storage-download.googleapis.com/maven2/)
first, with Central still behind it. It is a trial switch, off by default; turning it off again needs
no new octopus-base version.

The input exists on the workflows that resolve for a build: `common-java-gradle-build`,
`common-java-gradle-sonar`, `common-java-gradle-quality-gates`,
`common-java-gradle-security-reports` (CodeQL and Dependency-Check),
`common-gradle-dependency-submission`, `common-java-maven-build` and `common-java-maven-sonar`.
Set it on every calling job you want covered:

```yaml
    with:
      resolve-from-central-mirror: true
```

- **Gradle.** Each consuming build must also list approved public groups in
  `.github/central-mirror-groups.txt` next to its settings file. Each line contains a scope and
  an exact group, for example `project: org.slf4j` for the root or `project:app org.junit.jupiter`
  for a subproject. Other scopes are `buildscript:` followed by the project path without its
  leading colon, `settings-buildscript`, `settings` (dependency resolution) and `plugins`.
  Only approve groups permitted in full by the upstream filters. A scope without entries
  gets no mirror. An init script (`.github/scripts/central-mirror.init.gradle`) goes into the Gradle user
  home's `init.d`, so it also reaches the Gradle that CodeQL's autobuild starts. In each approved repository
  list (settings `pluginManagement`, `dependencyResolutionManagement`, `buildscript` and each
  project's `repositories`) it puts the mirror immediately before the first Maven Central or Gradle
  Plugin Portal repository; the portal answers what it does not host with a redirect to Central.
  Repositories declared before them, such as GitHub Packages, keep their place, every repository
  stays, and a list with neither gets nothing. An empty `pluginManagement` list, which Gradle reads
  as "the Plugin Portal", becomes the mirror followed by the portal. Under `FAIL_ON_PROJECT_REPOS` only the settings list changes. Each placement is logged as a
  `Central mirror: ... before <repository> in <list>` line.
- **Maven.** The mirror becomes an extra `<repository>` and `<pluginRepository>` in an active profile
  of the settings of the Maven the job installs (`conf/settings.xml`, merged; `~/.m2/settings.xml`
  from setup-java is not touched). It is not a `<mirror>`: that would replace Central, and a file
  missing from the mirror would fail the build. Settings repositories come before those of the POM,
  so the mirror is asked before a POM's own repositories too; Central comes last.

The mirror is reached over HTTPS, holds releases only and gets no credentials: in Gradle it has none,
in Maven its id matches no `<server>`. Releases and every check of what is on Central
(`portal-publish.sh`, the preflight, `recover-release.sh`, `common-check-and-register-release`) never
use it, because a mirror that lags behind Central would give them wrong answers.

What the trial has yet to show: whether the mirror has every file our builds need and the same
bytes as Central, and what a failing mirror does to a build. A file the mirror does not have (404)
is looked up on Central. A 429, a 5xx or a timeout from the mirror may instead fail the resolution,
and Gradle takes all files of a module from the repository where it found its metadata, so a
module whose POM is on the mirror but whose jar is not may fail rather than fall back.

On a transfer retry the Gradle wrapper script disables the mirror for that invocation.
The Maven build passes the saved original global settings to the second invocation.
Both log the initial mirror state as `DOWNLOAD_RETRY_CONTEXT`. Other steps keep their settings.

### Release lines

A hybrid component's version is decided by the first TeamCity build of the chain, before anything
is tested or released: `major.minor` comes from the file `.release-line` in the repository root,
and the patch is the newest `vmajor.minor.*` tag plus one, or `0` when the line has no tag yet.
The whole chain, the QA image and the GitHub release then carry that version.

To open a new line, change the file in a pull request: `2.4` becomes `2.5`, and the next build is
`2.5.0`. A major works the same way: write `3.0`. Do not create the tag by hand: a tag that no
release produced has no release-log entry, and the issues merged before it are attributed to a
version that never existed
([ADR 0008](adr/0008-release-line-is-declared-in-the-repository.md)).

Only the first line of the file is read, and it must be `major.minor` with no leading zeros;
anything else there stops the build with a problem. A **version tag** with a zero-padded component
is refused for the same reason: `v2.08.4` is the same release as `v2.8.4` to every numeric
comparison downstream and a different string here, so the build stops and names the tag rather
than picking one of the two readings. On the default branch a line **behind** the newest release is refused
too, before anything is built, so a typo such as `2.3` when `v2.8.0` exists cannot be tagged and
published. Other branches are exempt: a maintenance branch declaring an older line is what the
file is for. A line *ahead* of the newest release is never refused, because that is how a line
opens, so review the change like any other. A repository without the file keeps the previous rule,
newest `v*` tag plus one patch, which cannot open a line.

### Which commit a hybrid release can be cut from

A release tags the commit it builds, so it can only release a commit GitHub lets it tag.
GitHub refuses to point a tag at a commit carrying a workflow file that exists on **no branch
head**, unless the token may modify workflows — which the Actions `GITHUB_TOKEN` never may. The
release therefore checks this before building and stops with the offending file names rather
than publishing a version it cannot tag.

In practice this is unrestrictive. Releasing the default-branch head, the tip of any branch
(including a maintenance branch whose workflows legitimately differ), or any commit whose
`.github/workflows` are unchanged relative to some branch head all work. What is refused is a
release of an older commit that heads no branch and whose workflow files have since changed —
re-releasing a historical commit after a workflow change landed. Cut it from a branch tip
instead, or see the token options in
[Administrator Troubleshooting](Octopus%20Administrator%20Troubleshooting.md#release-refused-with-built-commit-cannot-be-tagged).

## Maven Central publishing

> This section describes the **Gradle** release workflow. The Maven one uploads with `mvn deploy`
> and finishes through the same Portal script, but has none of `publish-to-nexus`, the Central
> preflight, the publication guard or `resume-deployment-id`: after the upload, **Re-run failed
> jobs** on the same run is its recovery. See
> [Octopus Release Pipeline](Octopus%20Release%20Pipeline.md) for the differences.

Publish to Central only what other projects consume as a **Maven dependency**. Deployables
and internal tooling do not belong there:

- a service or app ships as a docker image on ghcr;
- a CLI ships as a GitHub Release asset, or is built locally;
- test harnesses and compat suites have no consumers at all.

### Keeping a repository off Central

Set `publish-to-nexus: false` **and** remove the `MavenPublication` from the build script: the
input guards the pipeline, the build-script change is what stops a manual
`./gradlew publishToSonatype`. The release still builds, pushes the docker image and creates the
GitHub release — the Sonatype publish, its secret check, the helper fetch and the publication
guard described below are skipped. Pair it with
`register-release-immediately: true`, or the release-log gate waits for an artifact that will
never appear.

```yaml
jobs:
  build:
    uses: octopusden/octopus-base/.github/workflows/common-java-gradle-release.yml@<tag>
    with:
      flow-type: hybrid
      java-version: '21'
      docker-image: my-app
      publish-to-nexus: false
      register-release-immediately: true
```

**Maven: a file people download and install by hand** — an Atlassian plugin jar, say — is
published on the GitHub Release itself. Set `release-artifact` to a path or glob that matches
exactly one file after `mvn package`; nothing goes to Central and the Sonatype and GPG secrets are
not needed. The release is published only once it holds that file, compared by sha256.

```yaml
jobs:
  release:
    uses: octopusden/octopus-base/.github/workflows/common-java-maven-release.yml@<tag>
    with:
      flow-type: public
      java-version: '17'
      release-artifact: target/my-plugin-*.jar
      # Keeps the sources and javadoc jars out of target/, so the pattern matches one file.
      release-mvn-parameters: -Dmaven.source.skip=true -Dmaven.javadoc.skip=true
      register-release-immediately: true
    secrets: inherit
```

### Keeping single modules off Central

When some modules are consumed and some are not (a service plus its client libraries), declare
**no publication** for the deployable modules and keep it for the libraries. Note that
`tasks.named('publish') { enabled = false }` does **not** work — `publishToSonatype` depends on
the `PublishToMavenRepository` tasks, not on the `publish` lifecycle task.

If the module you stop publishing is the one `check-and-register.yml` polls, re-point that
workflow's `artifact-pattern` at a module that is still published — or better, delete that
deprecated workflow and set `register-release-immediately: true` in `release.yml`.

### The publication guard

Before uploading, the release inspects what would reach Central and **fails** on either of two
complaints:

- **a version other than the one being released** — most often Gradle's `unspecified`, which is
  its value when nothing set one. A release publishes exactly one version, and a publication at
  another version means the version properties never reached that project. Fix it by setting the
  version for every project that declares a publication (an `allprojects` / `subprojects` block,
  or the convention plugin), or by not publishing the module.

  The Portal publish step already refuses a deployment containing a foreign version — but only
  after everything has been built, signed, staged and uploaded, which leaves a staging repository
  to drop by hand. This is the same judgement, before the upload. Coordinates such as
  `unspecified` reached Central this way before the later check existed, and Central keeps them
  permanently.

  Under `dry-run: true` this one reports and continues rather than failing. A dry run has no
  upload to save, so it has nothing to gain from failing — and consumer repositories run a dry
  release as a required merge check, so a refusal there would turn a green check red on nothing
  but an `octopus-base` ref bump. The two complaints below keep failing under dry-run, as they
  always have.

- **not a library** — an `-all` classifier, or a `BOOT-INF/` entry inside the archive, since a
  Spring Boot jar's filename is indistinguishable from a library's;
- **too big** — over `max-central-artifact-mb` (default 8).

A fat jar often appears without anyone asking for it: the shadow plugin exposes
`shadowRuntimeElements` as a variant of the `java` component, so `from(components.java)`
publishes the fat jar alongside the thin one.

What the guard does with each artifact, and which exception applies:

```mermaid
flowchart TD
    A["an artifact that would<br/>reach Maven Central"] --> K1{"named -all.jar<br/>OR contains BOOT-INF/ ?"}
    K1 -->|yes| EXF{"in<br/>fat-jar-publication-allowlist?"}
    EXF -->|yes| WARN["allowed, with a warning:<br/>deprecated — route it instead"]
    EXF -->|no| FAILF["release fails"]
    K1 -->|no| K2{"over max-central-artifact-mb?"}
    K2 -->|no| OK["allowed on Central"]
    K2 -->|yes| EXF2{"in<br/>fat-jar-publication-allowlist?"}
    EXF2 -->|yes| WARN
    EXF2 -->|no| FAILO["release fails — nothing else<br/>grants a size exemption"]
```

The diagram covers the two complaints about the artifact itself. There is a third, about the
version it carries. The fix depends on which one you hit.

**"This carries the wrong version"** — a publication at any version other than the one being
released. There is no allowlist for it, deliberately: `fat-jar-publication-allowlist` says an
artifact may be a fat jar, which says nothing about it carrying a foreign version, and
`unspecified` is a defect rather than a choice. Set the version for every project that declares a
publication.

**"This is not a library"** — an `-all` classifier, or a `BOOT-INF/` entry. Central is the wrong
destination at any size. Choose by **how anyone obtains the artifact**:

```mermaid
flowchart TD
    B["blocked from Maven Central"] --> Q{"how does anyone<br/>obtain this artifact?"}
    Q -->|"a build tool resolves it<br/>by Maven coordinates"| GHP["GitHub Packages:<br/>github-packages-publications"]
    Q -->|"a person or script<br/>downloads a URL"| REL["a GitHub release asset"]
    Q -->|"nobody — it is deployed,<br/>not consumed"| NONE["do not publish it:<br/>declare no MavenPublication, or<br/>publish-to-nexus: false"]
```

| How is it obtained? | Fix |
|---|---|
| A build tool resolves it by Maven coordinates | Route it: `github-packages-publications: ":<project>:<publication>"` |
| A person or script downloads a URL | Attach it to a GitHub release instead (Maven: `release-artifact`, see [Keeping a repository off Central](#keeping-a-repository-off-central)) |
| Nobody — it is deployed, not consumed | Stop publishing it: declare no `MavenPublication`, or `publish-to-nexus: false` for a whole repository |

Routing needs a publishing repository named `GitHubPackages` in the build script, and moves that
publication off Central entirely. Name whichever publication already carries the artifact — often
the module's only one; a second publication holding just the fat jar is rarely worth declaring,
and splits one module's release across two registries:

```yaml
      # This module's fat jar is resolved by coordinates, so it keeps them — on GitHub
      # Packages rather than Central. Selectors name the project too: publication names are
      # not unique across a multi-project build. Use ":shadow" for the root project.
      github-packages-publications: ":module:shadow"
```

> Callers need `packages: write` on the calling job. Note that the destination authenticates
> every read, so whoever fetches the artifact needs a credential — arranged outside this
> repository, not here.

The artifact lands in this repository's own GitHub Packages registry unless
`github-packages-repository: OWNER/REPO` sends it to a **shared** one — repointing the
`GitHubPackages` repository with no build-script change, so a resolver configures one destination
instead of one per project. It also needs a `OCTOPUS_SHARED_PACKAGES_TOKEN` secret, since `GITHUB_TOKEN`
cannot write to another repository; the release refuses to start without it. Unset, nothing
changes.

**Resolving a dependency from the shared registry.** A consumer that depends on an artifact
published there opts in on every calling job of the build, quality, sonar, security, release and
dependency-submission workflows, and passes `secrets: inherit`, `merge-gate.yml` included:

```yaml
    with:
      resolve-from-shared-packages: true
    secrets: inherit
```

The repository needs an `OCTOPUS_SHARED_PACKAGES_READ_TOKEN` repository secret: a classic PAT with
`read:packages` only, outside any environment, minted on an account that can read no non-public
package (see the Administrator Guide). The workflows then write it to the job environment as
`SHARED_PACKAGES_READ_USERNAME` / `SHARED_PACKAGES_READ_TOKEN` for every later step of the job; a job
that does not get it fails before checkout, naming the missing secret. Without the input nothing changes,
and the two variables stay unset. The build declares the registry with those credentials, as the
only source of the groups it needs:

```kotlin
repositories {
    exclusiveContent {
        forRepository {
            maven {
                name = "OctopusMavenPackages"
                url = uri("https://maven.pkg.github.com/octopusden/octopus-maven-packages")
                credentials {
                    username = System.getenv("SHARED_PACKAGES_READ_USERNAME")
                    password = System.getenv("SHARED_PACKAGES_READ_TOKEN")
                }
            }
        }
        filter { includeGroup("org.octopusden.octopus.automation.teamcity") }
    }
}
```

`exclusiveContent` rather than `content { includeGroup }`: the latter only keeps other groups out
of this registry, while every repository declared before it, `mavenCentral()` included, is still
asked for these groups first.

> Don't name it `GitHubPackages`: the release treats a repository of that name as a publish
> destination. The read pair has names of its own because the release's GitHub Packages publish
> step sets `GITHUB_PACKAGES_*` to the publish destination's credential, which may not reach this
> registry. Every later step of a job in the repository that opts in can read the token, Gradle
> plugins, test code and actions included; it can only read, and only what its account can read. A pull request from a fork gets no secret and cannot resolve the
> dependency. A pull request opened by Dependabot gets Dependabot secrets only, so a repository that
> runs Dependabot stores the token a second time, as a Dependabot secret of the same name. A local
> build needs a personal token with `read:packages` in the same two variables.

**"This library is too big"** — over `max-central-artifact-mb`, even when it is a genuine
dependency projects compile against. **There is no exception to reach for** — no input exists for
waiving the size limit, and the one legacy input that happens to waive it is deprecated and not
available to new users (see below). The ceiling is 8 MB organisation-wide and the quota is shared,
so an artifact over it is routed elsewhere like any other distribution:
`github-packages-publications`, and its consumers resolve it from there.

> With one caveat while the migration runs: the deprecated `fat-jar-publication-allowlist` waives
> size too, because it is keyed by artifactId. If your artifact is already listed there it is
> already getting past this check — with a warning. That is a legacy bypass to migrate off, not
> an option to adopt.

A repository may set a **lower** `max-central-artifact-mb` as a stricter local threshold. A higher
value is rejected rather than honoured — one repository cannot opt out of a shared quota.

> If an artifact is genuinely a dependency *and* genuinely over the ceiling, that is worth a
> conversation about the artifact rather than an exception: a library that large usually has a
> shaded dependency in it, or wants splitting.

> **`fat-jar-publication-allowlist` is deprecated** and is the only bypass left — of either
> complaint. It waives both at once, and being keyed by artifactId — which a module's thin and fat
> jars share — exempting the fat jar stopped the guard checking the thin one too. It still works
> and warns, and it will be removed once consumers have migrated (TD-006). Routing is the answer
> for both complaints; there is nothing new to move to.

> A shadow jar published with its classifier **stripped** trips no name rule — it occupies the
> unclassified `jar` slot and looks like a library. Only the size limit catches it, so such an
> artifact must not be given a size exception: fix the build to classify it, or route it.

The guard runs in dry-run too, so `dry-run: true` rehearses it before a real release. Callers
pin `octopus-base` by tag, so the guard starts applying to a repository only when it bumps that
ref — check what the repository publishes today and add the exception in the same PR as the bump.

### The already-published preflight

Maven Central versions are immutable, so a version that is already there can never be published
again. Before building, the release asks Central whether it already holds the version — one HEAD
per publication, against coordinates read from Gradle's own publication model at configuration
time, filtered there to the publications actually at the release version — and refuses to start
when **every** coordinate is already published.

Both halves are bounded, because a check whose whole justification is being cheaper than the
build it replaces must not be able to become expensive. The coordinate listing gets 300s — it
pays cold daemon start and full configuration, and is essentially the whole cost: on the canary
the sweep measured 0.09s and 0.07s against step totals of 9s and 13s. The HEAD sweep gets 90s in
total, and whatever is still unanswered when that runs out counts as unanswered,
which lets the release run. Exceeding either is a warning, never a failure.

That case used to surface at the very end, at `closeSonatypeStagingRepository`, after a full
build, sign, stage and upload, as:

```
Deployment reached an unexpected status: Failed
  - Component with package url: 'pkg:maven/<group>/<artifact>@<version>' already exists
```

The preflight replaces that with a statement of the situation and what to do about it. Two
situations look identical in Sonatype's message and are not:

| What the preflight finds | What it means | What to do |
|---|---|---|
| Published, and tag + GitHub release exist | The previous release published and was tagged; this dispatch resolved a stale version | Release the next version — but check `octopus-release-log` for the published version first. Registration is a separate job (`register-release-immediately`, off by default) and then a separate run gated on the release having succeeded, so the entry can be missing while the tag and release are present; #189 records a version left exactly like that. From internal CI, the manual release build takes its version from the last **finished** compile build, which can predate the previous release's bump |
| Published, but the tag or release is missing | An earlier run published and died before recording it | For hybrid Gradle, retry the same version and commit once Central serves the files. For Packages-only, retry with the original SHA. Preserve complete packages. For public Central releases, repair packages manually before using `recover-release.sh`. See [GitHub Packages recovery](Octopus%20Release%20Pipeline.md#recovering-github-packages) |

Everything short of "all coordinates published" lets the release run, and says why in the log:

- a **partial** overlap — some coordinates published, some free — is reported as a warning, not a
  stop. It does not prove this release cannot publish, and blocking it would risk stopping a
  workable release over a publication that the real upload does not send;
- an unanswered repo1, an unlistable publication set, or a build that declares no publication
  at the release version leaves the question open, so the release proceeds exactly as it did
  before the check existed.

That asymmetry is deliberate: the preflight can only ever save a build that was going to fail,
so it must never become a new reason a valid release does not run. It is skipped when
`publish-to-nexus: false` (nothing goes to Central), when `resume-deployment-id` is set (the
version is already staged on purpose), and when the `octopus-base` helper scripts are not on
disk — the fetch that brings them is required for a real release, which cannot publish without
them, and tolerated on a dry run, which uses them for nothing else. Under `dry-run: true` the
check reports its verdict as a warning without failing.

The coordinate listing has been exercised on Gradle 7.6.4, 8.14.3 and 9.4.1, on single- and
multi-project builds, and with the configuration cache and configure-on-demand switched on in
`gradle.properties` — the release passes both off as `-D` properties, which override the file.
