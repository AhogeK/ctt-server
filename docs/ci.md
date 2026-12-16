# Continuous Integration

`.github/workflows/ci.yml` runs on every pull request targeting `master` and on
every push to `master`. It answers one question — may this tree be merged? —
and it answers with a red or green check rather than a judgement.

The Jenkins job in `Jenkinsfile` is **not** a gate, and it never builds. It
pulls the digest `publish.yml` signed, verifies the signature against that
workflow's identity, and runs the release on the deployment host: the colour
that is not serving is replaced by that digest, the edge is switched to it, and
a window watches the traffic before the release is called. Running the suite
there as well would tie merge latency to a machine that also runs production.

## Where the gates apply

`master` is protected by a repository ruleset: it cannot be deleted, force-pushed,
or written to directly — everything arrives through a pull request, and no one,
administrators included, is on a bypass list. `develop` is unprotected and runs
no suite CI; once the contract workflow exists on the base branch, the only
check on a pull request into it is the pull request contract, which reads event
data and finishes in seconds. The gate runs on the later `master` sync pull
request.

The gate job names in this workflow are the checks the ruleset requires before a
merge; deleting or renaming one leaves a pending check that blocks every merge.
GitHub only accepts a required check that has already completed successfully, so
a new job is added in this order: *open a pull request → let it go green → write
it into the ruleset → read the ruleset back*. Until `Migration compatibility` is
in that list it reports on the pull request but does not block the merge.

Branch naming, where each branch is cut from, and the tag rules live in one
place — [the branch model in `AGENTS.md`](../AGENTS.md) — so they cannot drift
between the two documents.

## The pull request contract

The suite answers whether the tree may merge; the contract answers whether the
pull request itself is reviewable. `.github/workflows/pr-contract.yml` runs on
`opened`, `edited`, `reopened` and `synchronize` for every pull request, whatever
its base branch, and checks that the request follows the template:

- the title is a descriptive sentence: capitalized, more than one word, and
  without a Conventional `type(scope):` prefix. `release:` and `hotfix:` are
  accepted only from a `release/*` or `hotfix/*` branch **in this repository**;
  a fork branch with that name is not a release;
- the body has `## Summary`, `## Verification`, `## Residual risk` and
  `## Checklist`;
- no unchecked task-list item remains, the `## Checklist` section has at least
  one checked item (a checked item under another heading does not count), and
  a checked item that says `N/A` carries a reason (`N/A — …`, `N/A - …`,
  `N/A: …` or `N/A (…)`). The list markers `-`, `*`, `+`, `1.` and `1)` are all
  accepted.

Fenced code blocks and HTML comments are ignored, so a body may quote the
template without the quote counting as a heading or a checklist item. A fence
closes only with the same character and at least its opening run length.

The routine `sync/*` master sync is not a release branch; it uses a descriptive
title instead of `release:`.

The check runs from the base branch under `pull_request_target`, with
`permissions: contents: read`, no secrets, and an explicit checkout of
`github.event.pull_request.base.sha`. The head commit is never checked out and
the script never invokes it: the title, body and branch names are read from the
event payload as data. A pull request therefore cannot edit the gate that judges
it, which is what a plain `pull_request` trigger would allow.

The GitHub App authors `renovate[bot]` and `dependabot[bot]` are skipped
explicitly and the skip is printed in the job log: they write their own title
and body and cannot fill the human template. Every other author is judged
against the human contract, including a bot login outside that list and every
user account. The exemption is a short allowlist rather than the reserved
`[bot]` suffix, because another App's body could use the template and should be
held to it; add a login only after confirming it cannot.

Like every GitHub workflow, it starts judging only once this file exists on the
base branch. A pull request targeting `master` that adds or changes it is
covered by the `quality` step in `ci.yml`; a pull request targeting `develop`
gets no `ci.yml` run at all, so the local checker test is the evidence until the
workflow is merged.

The checker is also a shell test: `scripts/tests/check-pr-contract-test.sh`
proves the pass and fail cases offline, and the `quality` job runs it when the
checker, the workflow, the template or this document changes. Its positive cases
fail when a trigger or a rule is deleted.

Reproduce it locally without GitHub:

```bash
./scripts/tests/check-pr-contract-test.sh

./scripts/check-pr-contract.sh \
  --title "Add a machine-checked pull request contract" \
  --body-file /tmp/pr-body.md \
  --head-ref feature/pr-contract-gates
```

The `Title and checklist` check is not in the `master` ruleset yet. Add it there
only after it has completed once on a pull request; GitHub does not accept a
required check that has never reported. Until then it reports without blocking,
the same way `Migration compatibility` did before it joined the ruleset.

## Dependency updates

The Renovate App is installed on `AhogeK/ctt-server` only, with access scoped to
that repository. It reads `.github/renovate.json` from the default branch
(`master`); `baseBranchPatterns` sends its pull requests to `develop`, and
`:disableDependencyDashboard` overrides the dashboard enabled by
`config:recommended`, so Renovate no longer maintains a dependency dashboard
issue.

Pull requests into `develop` intentionally run no suite CI: `ci.yml` triggers on
pull requests targeting `master` and on pushes to `master`. The pull request
contract still runs there, because it judges the request rather than the tree.
CI evidence for a Renovate update is therefore a manual `workflow_dispatch` on
that pull request's head SHA, or the `CI` run on the later `master` sync pull
request. Renovate's titles are Conventional (`chore(deps): …`) and its body is
generated, so the contract skips `renovate[bot]` explicitly; a human-authored
pull request is never exempt. The gitleaks and trivy pins in `ci.yml` are
outside Renovate's current `packageRules` and still move by hand.

## What runs

| Job | Gate | Red when |
| --- | --- | --- |
| `quality` | `./gradlew spotlessCheck` | formatting drifts (a one-line fix, so it fails first) |
| `quality` | `./gradlew build jacocoTestReport jacocoTestCoverageVerification` | any test fails, or coverage drops below the thresholds in `build.gradle.kts` |
| `quality` | `./scripts/tests/pgbackrest-test.sh` | an archive wrapper, restore guard, metrics failure path or installed script layout no longer behaves as documented |
| `quality` | `./scripts/tests/preflight-scope-test.sh` | the local classifier, this workflow, or a load/drill gate loses a trigger the other side relies on |
| `quality` | `./scripts/tests/check-pr-contract-test.sh` (when the checker, the contract workflow, the template or this document changes) | the checker, its workflow or the template drifts from the contract documented here |
| `quality` | `./scripts/load/tests/load-harness-test.sh` (when the classifier flags either harness tree) | the load runner's thresholds, configuration validation, exit codes or output contract no longer behave as documented |
| `quality` | `./scripts/load/tests/release-under-load-test.sh` (when the classifier flags either load tree) | the cutover wrapper's ordering, p95 units, window coverage, URL path, duration arithmetic, pinned commands, cleanup or refusal behaviour no longer matches its contract |
| `quality` | `./scripts/drills/verify.sh` (when the classifier flags either harness tree) | a drill stops parsing, a guard runs after an external command, or a dry run invokes a host command |
| `migrations` | `scripts/check-migrations.sh` | a migration renames or drops something the running version still reads, edits a migration `master` already applied, or a file name breaks the `V<timestamp>__<name>.sql` shape |
| `migrations` | `scripts/tests/check-migrations-test.sh` | the static gate stops catching a shape it claims to: the regression test and the gate disagree |
| `migrations` | `scripts/migration-coexistence-drill.sh` (when the classifier flags a schema or gate change) | the previous release and the new build cannot both serve one database after the new migrations run |
| `secrets` | `deploy/secrets/render.sh --env dev` with the CI age identity | the payload cannot be decrypted, a mounted secret is missing or not `0440`, or the rendered files are not ignored by git |
| `supply-chain` | `gitleaks detect` | a credential-shaped string is committed — on a pull request only the commits under review are scanned, on `develop`/`master` the whole history |
| `supply-chain` | `trivy fs` over the working tree | a `HIGH`/`CRITICAL` vulnerability or a committed secret appears in a scanned manifest |
| `supply-chain` | `docker buildx build --provenance=mode=max` with a layer cache | the Dockerfile does not build |
| `supply-chain` | provenance extraction and pairing | the built image carries no SLSA v1 attestation, or the attestation names a digest this layout does not contain |
| `supply-chain` | `trivy image` | the image ships a `HIGH`/`CRITICAL` vulnerability |
| `supply-chain` | CycloneDX SBOM | the image cannot be inventoried |

`migrations` answers a question the other gates cannot: *can the release that is
running right now survive the schema change?* A blue-green cutover runs both
colours against one database, so a migration that drops, renames or constrains
something the old colour reads turns every request from the draining side into a
500 — and the damage is already committed by the time the new colour is healthy.
Two steps enforce it, both runnable locally (`scripts/check-migrations.sh` and
`scripts/migration-coexistence-drill.sh`):

- the static check rejects editing a migration `master` already applied (Flyway
  would refuse the file anyway, one deploy later and with the stack down), a
  file name that breaks the `V<timestamp>__<name>.sql` shape, and the
  breaking patterns listed in
  `## Schema changes during a blue-green cutover` in `docs/ops-runbook.md`
  unless the file carries a `-- contract:` note naming when the old shape
  disappears;
- the drill builds the previous release and the working tree, starts both
  against one scratch database, registers and logs in on the old build, applies
  the new migrations, then asks *both* to serve — a change that breaks the
  running colour fails here, before it reaches a deploy.

The static check runs on every code change (seconds). The drill follows the
classifier: it runs when the range adds or edits a file under
`src/main/resources/db/migration` — the only way to break the running colour —
and also when it edits either gate script, the gate's regression test,
`scripts/preflight.sh`, or this workflow, because then the answer changed rather
than the schema. That scope
lives in two places, the classifier and `scripts/preflight.sh`, and both have
to change together.

The load harness, the cutover-under-load wrapper and the fault drills follow
the same rule. Their self-tests run when the range touches `scripts/load`,
`deploy/load`, `scripts/drills` or `deploy/drills`; a push to `master` runs
them because the classifier answers `load_drills=true` for every push. None
needs k6, a live stack or Docker — they drive the runner, the release wrapper
and the guards through stubs — so the gate stays deterministic.
`scripts/tests/preflight-scope-test.sh` guards the wiring itself: it checks
the local classifier and this workflow, then runs the real
`scripts/preflight.sh` against throwaway repositories with one changed tree at
time, so a deleted trigger or gate is red there rather than only in the next
drill.

The drill needs Docker and a warm Gradle cache: about twenty seconds warm, a
couple of minutes when the previous release has to be built from scratch. It is
the reason the gate is worth having rather than a syntax check that a
`DROP COLUMN` passes.

`quality` publishes the test and coverage reports even when it fails, and
`supply-chain` uploads all of its evidence (secret scan, filesystem scan,
provenance, metadata, SBOM, image scan) with `if: always()`, so a red build still
explains itself. Each scan writes its report before its exit code is decided;
the exit code never stands in for evidence.

## Documentation-only pull requests

A pull request that touches nothing but prose does not run the suite. A
`changes` job classifies the diff first and the expensive jobs read its answer —
`quality`, `migrations` and `supply-chain`. On a documentation-only pull request
they check out nothing, run no Gradle task, scan nothing and finish in seconds.
Measured on run `43792194309`, the suite job took 6m13s of wall time, which is
the wait this removes.

The allowlist is deliberately narrow — a path counts as documentation only when
every changed file matches `*.md`, `docs/`, `.plans/` or `memory-bank/`.
Everything else is code for this purpose: a workflow edit, a compose change or a
dependency bump looks harmless in a diff and none of them are, so a generous
classifier costs a few minutes while a permissive one would ship untested
changes.

Two details keep this from becoming a way to merge without being tested:

- **It fails closed.** The gate jobs always run (`if: always()`), and a step
  that fails the job runs whenever the classifier did not finish. A skipped
  required check counts as passing on GitHub, so a gate that could be skipped by
  breaking the classifier would be worse than no gate.
- **The `secrets` job is not gated.** It renders the payloads and checks that
  the output is git-ignored, which costs a few seconds and would catch a
  documentation pull request that also committed a rendered secret.

The pull request contract test has its own classifier output, separate from
`code`, so a pull request that touches only the template or this document still
runs it. It is a shell test, not the suite: it finishes in about a second.

Pushes to `master` never take the short path: the classifier answers
`code=true` for every event that is not a pull request.

## The image is built once

The scanned image and the attested image are the same build. Building twice
would let the digest that was scanned diverge from the digest that carries the
provenance, which is exactly the failure an attestation exists to rule out.

The build writes an OCI layout to `build/image.tar`; the attestation lives in it
as a second manifest whose annotation type is `attestation-manifest`.
`.github/scripts/extract-provenance.py` pulls that manifest out, checks that the
digest the attestation names is one of this layout's manifests, and writes the
SLSA predicate to `build/provenance.json`. It fails loudly when `--provenance`
was omitted, which is how the gate stays honest.

BuildKit writes an archive, while `trivy image --input` reads an unpacked layout:
pointing it at the tar fails with `unable to open … as an OCI Image: stat
…/index.json: not a directory`. The pipeline therefore unpacks `build/image.tar`
into `build/oci` and scans that, so the scan, the attestation and the SBOM all
describe one build.

## Publishing and signing

`ci.yml` builds an image so it can be scanned, then discards it. The deployable
image — the one with a tag and a signature — is built by `publish.yml`, on
`master` and on `v*` tags, pushed to `ghcr.io/ahogek/ctt-server`, and signed at
the digest it pushed.

Signing is keyless: GitHub issues a short-lived certificate to that run's OIDC
identity, cosign records the signature in the Rekor transparency log, and no
private key exists to store, rotate or leak. What that proves is **who signed**,
not what was built — a bare signature check would accept any workflow in any
repository. Two things close the gap:

- the certificate identity is pinned to `.github/workflows/publish.yml` on this
  repository, and the issuer to `https://token.actions.githubusercontent.com`;
- the provenance attestation, which `publish.yml` re-verifies, records the
  commit, the Dockerfile and the builder.

Verification takes a digest, never a tag: a tag can be moved between the check
and the container start, which swaps the bytes underneath a passing
verification.

```bash
IMAGE=ghcr.io/ahogek/ctt-server@sha256:<digest>
IDENTITY='https://github.com/AhogeK/ctt-server/.github/workflows/publish.yml@.*'

cosign verify \
  --certificate-identity-regexp "$IDENTITY" \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  "$IMAGE"

cosign verify-attestation --type slsaprovenance \
  --certificate-identity-regexp "$IDENTITY" \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  "$IMAGE"
```

The provenance reaches the registry twice, and only one of the two copies can be
verified. BuildKit keeps it inside the image index, addressed to the platform
manifest rather than to the index the release signs, and registries do not
expose it in a form `cosign` can query — the first publish run proved that
`cosign verify-attestation` answers `no matching attestations` for an image
that demonstrably carries one. So the pipeline takes the same provenance from
the build metadata and re-publishes it as a cosign attestation, which attaches
it to the digest that was signed. `publish.yml` then verifies it with the
exact command the deployment runs.

The published copy uses `mode=min`, because it lands in the public Rekor
transparency log and the maximal provenance carries the build environment.
The minimal one still records the commit the image was built from.

`deploy/verify-image.sh` applies both pins and rejects a tag before it contacts
the registry, so the check has one definition instead of one per caller. The
deploy job runs it and then `./deploy/prod/release.sh --next --image
<digest>` — the idle colour is read from the containers that are running, not
guessed — and a missing or unverified image fails the release rather than
falling back to a locally built one nobody signed. The release refuses to
report success unless the container it leaves behind is running that digest.

### What the registry holds

One publish run pushes several tags, and only one of them is a release:

| Tag | Points at | Moves |
| --- | --- | --- |
| `sha-<short>` | the newest build of that commit | yes — a second build of the same commit is a different image |
| `master` | the newest branch build | yes, with every push to `master` |
| `X.Y.Z` | the release | no |
| `latest` | the newest release | only when a release is published |

The `vX.Y.Z` git tag publishes the image tag `X.Y.Z`: the `v` belongs to the
git tag, the image tag has none. `latest` follows releases rather than the
branch — the publish workflow turns the action's own `latest` off and adds the
tag itself for a release only, so an unreleased branch build never becomes the
image somebody pulls by name. A stage-complete release also has a matching
GitHub Release with English notes (changes, image digest, migration/rollback and
verification evidence); the tag alone is not the release record.

### Automatic production deploy

For a `v*` tag, `publish.yml` chains a `deploy` job after the signed image is
verified. It calls the existing Jenkins job `ctt-server-prod` through
`buildWithParameters` with the signed digest as `IMAGE_REF` and
`RELEASE_REF=master`; the Jenkins job remains the owner of the production
blue-green switch and its observation window. The chain is fail-closed:
repository secrets `JENKINS_URL`, `JENKINS_USER` and `JENKINS_API_TOKEN` are
required, and a missing value fails the tag workflow instead of silently
skipping production. The publish job runs on `master` as well, but its deploy
job is gated to tags only.

None of these tags are a deployment handle. The build is not byte-reproducible,
so two builds of one commit are two different images and the tag that names
them points at whichever landed last; a digest names one image and does not
move. Deployments pin a digest, and `deploy/verify-image.sh` refuses a tag.

To see what the registry currently holds, list the tags with their digests. The
registry answers a manifest request with the digest in a header, so a pull
token is enough — no image has to be downloaded:

```bash
REPO=ahogek/ctt-server
TOKEN=$(curl -fsS "https://ghcr.io/token?scope=repository:$REPO:pull&service=ghcr.io" | jq -r .token)
for tag in $(curl -fsS -H "Authorization: Bearer $TOKEN" "https://ghcr.io/v2/$REPO/tags/list" | jq -r '.tags | sort | .[]'); do
  digest=$(curl -fsSI -H "Authorization: Bearer $TOKEN" \
    -H 'Accept: application/vnd.oci.image.index.v1+json' \
    "https://ghcr.io/v2/$REPO/manifests/$tag" | tr -d '\r' | awk -F': ' 'tolower($1)=="docker-content-digest"{print $2}')
  printf '%-15s %s\n' "$tag" "$digest"
done
```

A `401` from these endpoints means the caller has no `read:packages` scope; it
does not mean the package is private. `docker pull` by digest is the test for
that, and it works without credentials.

## The CI identity

`sops` needs one secret the repository cannot hold in plain text. The runner
receives it as the repository secret `SOPS_AGE_KEY`, writes it to
`$HOME/.config/sops/age/keys.txt` with mode `0600`, and calls `render.sh`
unchanged — the script has no CI-specific branch. The identity is the *dev*
payload's key: CI proves that rendering works, not that production can be
deployed.

The rendered files are `0440` and owned by the runner's group, exactly as on a
deployment host, because a mode regression would otherwise only show up when a
container refuses to start.

A pull request opened from a fork runs without repository secrets, so this job
skips itself there (`if:` on `head.repo.full_name`). Skipping is deliberate:
GitHub counts a skipped required check as passing, while a job that ran and
failed would leave outside contributions permanently unmergeable, with no way
for the contributor to fix it.

## Secret scanning and its allowlist

`gitleaks` scans the whole history, so a credential committed a year ago still
fails today. `.gitleaksignore` holds 41 fingerprints for findings that are
already in the history and are **not** live credentials: test fixtures,
documentation examples (OpenAPI example bodies included), and the plaintext
password block the Jenkins pipeline carried in earlier commits.

An entry is a fingerprint (`commit:path:rule:line`), not a path. A new finding
produces a different fingerprint — even inside one of those files, even on the
same line — and still fails the scan. Add an entry only after confirming the
value is fake, and never to silence a live credential.

## What the filesystem scan skips

`trivy fs` scans everything except `build/` and `.agents/`. The second is the
agent workspace: develop only, never on `master`, never shipped. Gating a merge
on the lockfile of a tool nobody deploys would be noise, and a silent skip is
worse than an explicit one, so the exclusion is spelled out in the workflow.

## Where artifacts come from

Maven Central throttles shared addresses with `429 Too Many Requests`, and a
GitHub-hosted runner is one of the most shared addresses there is. Resolution
therefore goes through a byte-identical mirror declared first in
`settings.gradle.kts` — `artifactMirrorUrl` in `gradle.properties`, Google's
unauthenticated copy of Central — with Central kept behind it for artifacts
newer than the mirror's replication. `FAIL_ON_PROJECT_REPOS` keeps a project
from quietly adding a source of its own.

The mirror does not have to be trusted: `gradle/verification-metadata.xml` pins
the sha256 of every artifact, so a mirror serving different bytes fails the
build.

Plugins resolve through the same mirror, and leaving them out is a known way to
ship a broken `master`: the Plugin Portal *redirects* `plugins.gradle.org/m2/…`
to `repo.maven.apache.org`, so the plugin classpath still came from the
throttled host. Only a cold build noticed — `Publish` on a fresh `master` died
on `429` while the `CI` run for the same commit was green because its dependency
layer was a cache hit. `pluginManagement` therefore declares the mirror first
and the portal second, for plugins the mirror does not carry.

The portal does rewrite a marker's POM: `org.springframework.boot.gradle.plugin`
is `0f7de85e…` from the portal and `221abccf…` from Central. The verification
metadata lists **both** hashes for the four markers, which is Gradle's
documented way to accept either source — a copy from anywhere else still fails.

A version *range* is a third way the throttling reaches the build. Gradle answers
`[4.5.1,5)` by listing versions in **every** repository, and a repository that
fails is disabled for the rest of the build — so one `429` on a repository that
holds nothing the answer needs still fails the resolve, because Gradle cannot
know which version is highest. `com.yubico:webauthn-server-parent` ships two such
ranges (cbor, guava); `build.gradle.kts` pins both with `strictly`, which
replaces the request instead of consulting listings. The proof that the listing
is gone is a cold resolve under `--info`: no `maven-metadata.xml` request appears.

Two layers keep the download from recurring:

- `downloadDependencies` resolves every configuration without compiling, and the
  image build runs it in a layer that only depends on the build scripts and the
  version catalogue. An unchanged dependency set is a cache hit, and the image
  build never reaches a repository.
- The workflow exports the build cache with `mode=max`. `mode=min` exports only
  layers of the final image, and the builder stage is not one of them — with
  `min`, every run downloaded the whole graph again.

The dependency layer is a plain layer, not a `--mount=type=cache`: Docker does
not export cache mounts to `--cache-to`, and a fresh runner starts them empty, so
a mount over `/root/.gradle` would download the graph again on every run and
shadow the copy the layer already holds. The cost of that choice is cache size —
a dependency change adds the Gradle home (~410 MB) to the image cache, where it
stays until evicted.

Retrying is the last line, not the first: `.github/scripts/gradle-retry.sh`
repeats a command once when the failure names a registry or container runtime,
and never when it names a test, a coverage gap or a formatting violation.

Container images fail the same way: Docker Hub counts anonymous pulls per
source address, and one runner hosts many builds. `postgres:latest` and
`redis:latest` are therefore pulled through Google's hub mirror —
`TESTCONTAINERS_HUB_IMAGE_NAME_PREFIX` in the workflow covers every image
Testcontainers pulls, its Ryuk sidecar included — and the builder carries the
same mirror as its first choice for base images, falling back to Docker Hub for
anything the mirror does not carry.

## Before the change leaves the machine

`scripts/preflight.sh` runs what CI runs, scoped to what changed: formatting
and the deployment-facts privacy scan always (the scan prints class and
`file:line` only, never the matched value), the full suite when code changed,
a cold resolve when the resolution wiring changed, the image when a build input
changed, the migration gates when the schema or one of those gates changed,
the load-harness, cutover-under-load and fault-drill self-tests when any
harness tree changed, the scope test that guards this wiring when the gate
files changed,
the pgBackRest shell tests and pinned promtool rule checks when backup code or
alert rules changed, and — with `--master` — a refusal to carry AI-only paths
into a branch bound for master. The scan is paired with its behavior test; both
run on every preflight. A master-sync push still needs explicit
`--base origin/master --master`, because the default `origin/develop` range
would otherwise describe the develop/master divergence and falsely reject AI
paths that are not part of the sync.
A version-only change to `gradle/libs.versions.toml` does not trigger
resolution or the image build: the catalog is compared with `appVersion`
removed. Independent gates start in parallel and all must pass before the
single verdict, `PREFLIGHT: green` or `PREFLIGHT: RED`. The repository installs
the script as the push gate:

The cold resolve exists because a warm `GRADLE_USER_HOME` answers from cached
metadata: it cannot show a missing checksum entry or an unreachable source, and
both shipped a red pipeline while every local command was green.
The empty home covers dependency metadata, not the Gradle distribution: the step
links the warm home's `wrapper/dists` into the temporary one, because re-fetching
the same bytes tests the network rather than the change, and a transient failure
there once blocked a push whose content was already green. Resolution failures
are read by `gradle-retry.sh`, so a `429` or a reset is retried once and a real
defect still fails on the first attempt.

Neither step has to fail with the machine's network: the cold resolve honours
`ORG_GRADLE_PROJECT_artifactMirrorUrl`, and the image build takes the same
override as `--build-arg ARTIFACT_MIRROR_URL=…`, so a host that cannot reach
the mirror can point both at another copy of Central instead of switching the
gate off. What the gate proves is that the change resolves and builds; which
byte-identical copy answered is not part of that claim.


```bash
git config core.hooksPath .githooks   # pre-commit: privacy scan, then preflight for code or formatting for docs; pre-push: preflight (master sync: pass --base origin/master --master explicitly)
```

A green pipeline is a claim, and the person who pushed owns it:
`.github/scripts/wait-for-head.sh` blocks until **every** run for the pushed
commit reports a verdict — on `master` that means `CI` *and* `Publish`, not the
first one to finish. Resolving by SHA matters (for the first seconds after a
push, `gh run list --limit 1` still answers with the previous run), and waiting
for all of them matters more: a green `CI` beside a red `Publish` is not a
delivery. Reading the list itself is retried: `gh` has transport failures of
its own (one wait died on a bare `EOF` after 88 minutes), so a lost reply is
retried three times instead of ending the wait, and a list that cannot be read
at all prints `VERDICT: RED (cannot list runs)` rather than exiting quietly.

It takes the branch or the commit to wait for and resolves the commit from
that argument, so `wait-for-head.sh master` waits for master's runs even when
the checkout sits on `develop`, and an argument that is neither a branch nor a
commit fails immediately instead of waiting six minutes for a run that cannot
appear.

## Reproducing a gate locally

The scanners run as containers, so the exact versions from the workflow are the
ones you test against:

```bash
mkdir -p build

# the pull request contract cases, offline
./scripts/tests/check-pr-contract-test.sh

# formatting and the full suite with coverage
./gradlew spotlessCheck build jacocoTestReport jacocoTestCoverageVerification

# committed secrets. On a pull request CI scans only the commits under review;
# `--log-opts=origin/develop..HEAD` reproduces that locally, and dropping the
# flag is what the branch builds do.
docker run --rm -v "$PWD:/repo" -w /repo ghcr.io/gitleaks/gitleaks:v8.30.1 \
  detect --source . --redact --verbose --no-banner \
  --report-format json --report-path /repo/build/gitleaks.json --exit-code 1

# filesystem vulnerabilities, secrets and misconfiguration
docker run --rm -v "$PWD:/repo" aquasec/trivy:0.76.2 \
  fs --scanners vuln,secret,misconfig --severity HIGH,CRITICAL \
  --skip-dirs /repo/.agents --skip-dirs /repo/build \
  --format json --output /repo/build/trivy-fs.json --exit-code 1 --no-progress /repo

# the image, its provenance and its SBOM
mkdir -p build
docker buildx build --provenance=mode=max \
  --output type=oci,dest=build/image.tar -t ctt-server:ci .
mkdir -p build/oci && tar -xf build/image.tar -C build/oci
python3 .github/scripts/extract-provenance.py build/oci build/provenance.json
docker run --rm -v "$PWD:/repo" aquasec/trivy:0.76.2 \
  image --input=/repo/build/oci --scanners vuln --severity HIGH,CRITICAL \
  --format json --output /repo/build/trivy-image.json --exit-code 1 --no-progress
docker run --rm -v "$PWD:/repo" aquasec/trivy:0.76.2 \
  image --input=/repo/build/oci --format cyclonedx \
  --output /repo/build/sbom.cdx.json --no-progress
```

Rendering secrets locally needs the age identity at
`$HOME/.config/sops/age/keys.txt`; without it, that job is the only one you
cannot reproduce on a laptop.

`sops` and `cosign` are not baked into any gate's image — install the pinned pair with
`./scripts/install.sh --tool all`. The script verifies the project's own checksums, stages each
binary beside its target before replacing it, and prints the `export PATH` line when the prefix is
outside `PATH`.

### What `check` enforces without a runner

`./gradlew check` is the same judgement the `Format, tests and coverage` job makes: formatting,
the suite, and the coverage thresholds (instruction 80%, branch 70%). The coverage verification
is a dependency of `check` — before that it was declared with thresholds and nothing depended on
it, so only the workflow's explicit task name ever ran it.

Two things make a local run match the runner:

- **Dependency checksums.** `gradle/verification-metadata.xml` pins the sha256 of every resolved
  artifact, so a swap in a repository fails the build rather than entering it.
  `--write-verification-metadata` regenerates it after a deliberate dependency change. Prove the
  recorded set is complete with an empty Gradle home — `GRADLE_USER_HOME=$(mktemp -d) ./gradlew
  bootJar -x test` — because a warm cache serves files it never verified and hides the gap until a
  cold runner downloads them.
  Source and javadoc jars are the exception, trusted by file pattern in the same file: an IDE
  downloads them to show you library code, they never reach the artifact, and pinning them would
  mean regenerating hundreds of hashes on every bump — and a contributor whose IDE asks for one
  unlisted jar is simply unable to build. What ships stays individually pinned.
- **Timeouts.** The `test` task stops after 20 minutes and JUnit fails any single test after 5, so a
  hung test reports itself instead of consuming the runner's whole budget.

Dependency locking is deliberately absent: versions are centralized in `gradle/libs.versions.toml`
with no dynamic versions, so a lockfile would only add churn to every bump while the checksums
already cover "the package changed". `test` also does not fork in parallel — the suite starts real
PostgreSQL and Redis containers, and parallel forks would multiply them.

## When a gate is red

| Gate | First thing to check |
| --- | --- |
| formatting | run `./gradlew spotlessApply` and commit the result |
| tests / coverage | the failing class is in the uploaded `reports-<sha>` artifact; coverage names the package under the threshold |
| secrets | the fingerprint is new: remove the value and rotate it — the allowlist is not the fix |
| filesystem scan | the target path is in `build/trivy-fs.json`; upgrade the dependency or drop the manifest |
| provenance | the build ran without `--provenance=mode=max`, or the attestation names a digest missing from the layout |
| image scan | `build/trivy-image.json` names the package and the fixed version. For an OS package shipped by the base image, refresh the installed runtime packages in the Dockerfile instead of suppressing the finding; for an application dependency, bump that dependency |
| preflight scope | the test names the missing trigger; the local classifier and the workflow scope have to change together |
| pull request contract | the check names the problem: rewrite the title, restore the heading, check the box, or add the `N/A — reason` |
| load harness / fault drills | the self-test names the failing case; both are deterministic and need no stack, so rerun them directly |

`apt-get update` only refreshes package metadata, so it cannot clear a
vulnerability already installed in the base image. When the image scan names a
package such as `libc6`, run a noninteractive `apt-get upgrade` in the runtime
layer after `apt-get update`, then install the runtime dependencies and remove
the apt lists as before. A Trivy suppression would hide the CVE while leaving
the vulnerable binary in the shipped image.

A red check that the commit cannot explain is usually the runner, not the tree.
Two failures have actually happened: `Received status code 429 from server: Too
Many Requests` while resolving the Spring Boot Gradle plugin (Maven Central
rate-limits the shared runner addresses), and `Could not connect to Ryuk` when
Testcontainers reached Docker before it was ready. Both are retried once by
`.github/scripts/gradle-retry.sh`, which matches only those external signatures
— a failing test, a coverage gap or a formatting violation is not retried,
because a rerun would report the same failure and a green tick would hide it.

The image build runs the same wrapper, not its own copy: `Dockerfile` copies
`.github/scripts/gradle-retry.sh` and calls it for `bootJar`, because the build
stage downloads the same dependencies and a `429` there turned a merge red on
the `push` run while the pull request had passed. `.dockerignore` excludes
`.github/*` and re-includes exactly that one file, so the classifier stays a
single source; a change to the signatures applies to both paths.

Re-running a job is therefore the right response to a 429 and the wrong response to a red test.
Before concluding that a merge to `master` is fine, check the run the merge
itself started: a pull request's green checks do not cover the `push` run on
`master`, which is a different run on a different commit. A merge to `develop`
has no push run to wait for; its pull request checks are the gate.

| Symptom | Read as |
| --- | --- |
| `status code 429`, then the retry passes | registry throttling; nothing to fix |
| `status code 429` on both attempts | wait a few minutes and re-run the job |
| the `push` run on `master` is red while the pull request was green | the merge commit is untested — look at this run, not the pull request |

## When a gate fails, someone hears it

`.github/workflows/ci-notify.yml` turns a red run into a Telegram message. It
listens for `CI` and `Publish` finishing through `workflow_run` and sends only
when the conclusion is `failure`; a recovery message would repeat what the next
green run already says, on a channel one person reads.

The message carries the repository, workflow, branch, short commit, run attempt,
the names of the jobs that failed, and a link. The credentials are repository
secrets — `TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID`, whose values live in the
SOPS payload, never in the workflow. When the secrets are absent (any fork) the
step prints a line and exits zero: a fork has no operator to page, and failing
there would red every fork run forever.

Two limits are worth knowing. `workflow_run` only fires for a workflow that
already exists on the default branch, so a change to this file announces nothing
until it has been merged. And the trigger is the *workflow*, not a schedule: a
failure that happens while the notification job itself is broken is silent, which
is why the job is small and has no dependencies beyond `gh` and `curl`.

For a verdict on a pull request from a shell, use
`.github/scripts/wait-for-pr.sh <pr> [deadline-seconds]`. It subscribes once to
the PR's check-suite completion events, reads the current checks at the start
and after each event, and stops on a hard deadline. A normal PR costs one
subscription plus one check read per check suite, not a request every 10
seconds. A bare `gh run watch <run-id>` is not a verdict: on 2026-12-07 run
`47735481790` was `completed/success` with all five checks green at 02:32:23Z
while the watcher stayed blocked for 20 minutes. Piping `gh run watch
--exit-status` into `tail` is worse — the exit status belongs to `tail`, and the
lines are the last steps rather than the conclusion. For a merge on `master`,
`.github/scripts/wait-for-head.sh <branch>` still waits for every run the merge
created, including `Publish` and the notification runs.

## When collaboration happens, someone hears it

`.github/workflows/collab-notify.yml` announces pull request, issue and review
activity in the same Telegram chat as the failure messages. It is event-driven
on purpose: GitHub already pushes each subscribed event's payload to the
workflow, so there is no scheduled job and no `gh api` call — the message is
built from what GitHub delivered. The only credential the notifier receives is
the Telegram bot token and chat id, passed as environment variables and never
printed.

The complete notify surface is:

| Event | Actions |
| --- | --- |
| `pull_request` | `opened`, `reopened`, `ready_for_review`, `review_requested`, `closed` |
| `issues` | `opened`, `reopened`, `closed`, `labeled` |
| `issue_comment` | `created` |
| `pull_request_review` | `submitted` |

The message is built from the event payload alone: repository, event and
action, object number, title, actor, link, and for a submitted review its state
(`approved`, `changes_requested` or `commented`). The failure path stays in
`.github/workflows/ci-notify.yml`, which listens for a finished `CI` or
`Publish` run; this workflow never reads a run's conclusion, so one merge does
not produce both messages.

A burst collapses instead of queueing. The `concurrency` group is the
repository, the issue or pull request number and the event name, with
`cancel-in-progress: true`. Cancellation applies only to a run that is still
queued or in flight: adding five labels quickly sends the fifth, and two
comments posted before the first message goes out send only the newer one. A
run that has already completed is not cancelled, so two comments seconds apart
after the first delivery both send. The event name keeps families separate — an
`issue_comment` cannot cancel the `closed` message that records a merge.

Comments written by automation — `github-actions[bot]`, `renovate[bot]` and
`dependabot[bot]` — are dropped before sending: they report a tool's own
bookkeeping and are the noisiest event a repository produces. A bot's pull
request, issue or review is not dropped; the filter is scoped to comments. A
`pull_request` or `pull_request_review` run from a fork inherits neither
secret, so the script prints one line and exits zero there; `issues` and
`issue_comment` events run in the base repository and still notify.

GitHub documents a default-branch requirement for the `issues` and
`issue_comment` triggers, as it does for `workflow_run`: until this file exists
on `master`, issue and comment activity announces nothing. The pull request and
review triggers use the pull request's own definition.

GitHub also skips `pull_request` workflows while the pull request has a merge
conflict, so an `opened`, `ready_for_review` or `closed` event in that state
delivers nothing. `pull_request_review` runs from the same pull request merge
ref and can be suppressed by the same conflict. Issue and comment events are
not skipped this way.

GitHub exposes no workflow trigger for Projects v2 changes. Moving a card
between columns or editing a field therefore notifies nobody; the table above
is the complete boundary, and no schedule or poller fills the gap — the
workflow only ever reacts to a payload GitHub sent it. Anything not in the
table is silent in the same way: a `synchronize` push, an issue edit or a draft
review has to produce one of the listed events before it is announced.

`scripts/tests/collab-notify-test.sh` pins this wiring offline. It parses the
workflow, checks the triggers and concurrency key, runs the notifier against a
fake `curl`, and proves a title with spaces, a newline and an ampersand arrives
URL-encoded as one field with no token in the payload or the output.

The test runs from `scripts/preflight.sh` whenever the workflow, script, test or
this document changes, and the CI `quality` job runs it through the
`collab_notify` classifier output — including a documentation-only pull request
that touches this file.

## Related

- [Deployment and Secrets](deployment-secrets.md) — how the payloads are rendered outside CI.
- [Configuration](production-configuration.md) — the profile and environment contract the pipeline asserts.
- [Observability](observability.md) — what the deployed stack reports once this pipeline has shipped it.
