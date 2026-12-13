# Operations runbook

Operational procedures for running ctt-server. Each chapter is written to be followed under pressure:
what you see, what to check first, what to do, what to write down. Commands assume a shell on the
deployment host; every observability surface listens on loopback and is reached through an SSH tunnel.

## Alerts and on-call

### What a page looks like

A notification is one plain-text Telegram message per group of alerts, in Alertmanager's own layout:
an `Alerts Firing:` or `Alerts Resolved:` header, then each alert's `Labels:` and `Annotations:`, then
the `Source:` link back to the Prometheus expression.

```
Alerts Firing:
Labels:
 - alertname = PublicEndpointDown
 - host = deployment
 - instance = https://example.com/
 - severity = critical
Annotations:
 - description = probe_success has been 0 for five minutes.
 - summary = https://example.com/ stopped answering
Source: http://prometheus:9090/graph
```

There is no severity prefix and no one-line-per-alert digest: severity is a label like any other, so the
severity you act on is read from the `Labels:` block. Several alerts in one group are appended after the
header, each with its own labels and annotations. `critical` groups repeat hourly while the condition
holds, `warning` groups every four hours, and `info` groups are never sent.

Severity is the routing contract, not a guess: `critical` means a user-visible failure now or evidence
that is lost for good, `warning` means capacity pressure or a degraded-but-working feature, and `info`
is never notified — it only shows up in the [dashboards](observability.md#dashboards).

### The first five minutes

1. Read the rule name and the summary. They name the symptom, not a cause; do not start changing
   anything before you have a number that confirms it.
2. Open the matching dashboard panel. The panel and the rule read the same metric, and the panel draws
   the contract line the rule compares against, so the shape of the curve tells you whether the
   condition is a spike or a plateau.
3. Confirm with one query rather than by memory:

   ```bash
   docker exec ctt-prometheus wget -qO- \
     'http://127.0.0.1:9090/api/v1/query?query=probe_success%7Bjob%3D%22blackbox-public%22%7D'
   ```

4. Write down what you saw, in the order you saw it. A resolved alert with no note is a lesson lost.

### Per-alert triage

| Alert | Check first | Act when |
| --- | --- | --- |
| `TunnelDown` | `probe_success` for every public target; `systemctl status frps` on the edge host and `frpc` on the deployment host | all probes fail: restore the tunnel before anything else; per-endpoint alerts underneath this one are expected and suppressed |
| `PublicEndpointDown` | which `instance` label failed; resolve it from the host, then probe again from the deployment host | one endpoint fails while others answer: the site or its nginx is down, or DNS moved |
| `CertificateExpiring` | `probe_ssl_earliest_cert_expiry - time()` for the failing instance; `nginx -T` on the edge host | renew before the window closes; if renewal is blocked, silence with the ticket number instead of letting it repeat |
| `HostDiskSpaceLow` | `df -h /`, then the largest directories under the Docker data root | clear images and logs deliberately (`docker system df` first); never delete volume data to buy space |
| `Http5xxRatioHigh` | the requests dashboard, 5xx by status; application log at `WARN`/`ERROR` with the `X-Trace-Id` of a failing request | a code or dependency defect: roll back with the release procedure rather than patching live |
| `HttpP95LatencyHigh` | p95 and p99 on the panel, the slowest endpoints, then the database pool panel | latency plateaus after a deploy: roll back; plateaus without a deploy: look for a slow dependency |
| `Http429RatioHigh` | who is being limited (`type` label on the rate-limit counter) and whether a client is retry-looping | a single client: block it at the edge; many clients: the limit or the capacity is wrong, not the client |
| `DbPoolUsageHigh` | active vs idle vs max on the panel, then long-running queries | sustained saturation with growing queue time: find the slow query before raising the pool size |
| `MailOutboxStalled` | oldest-pending age and per-status backlog; `mail_outbox` rows in `FAILED` and their `last_error` | the provider is refusing: fix the credential or the sender; the queue drains itself afterwards |
| `AuditWritesLost` | application log around the `AuditLogWriter` failure; database health | rows are lost, not queued: capture the log excerpt, treat as a security-evidence incident |
| `LeaderboardRecomputeStalled` | recompute queue depth and the recompute worker log | informational: derived data is stale, nothing user-facing is lost; fix during working hours |
| `TelegramDeliveryFailing` | `docker logs ctt-alertmanager 2>&1 \| grep -i telegram`, then `/api/v2/status` for the loaded receiver and the two credential files under `deploy/secrets/run/` | the page did not arrive: fix the credential or the chat id, then send a `PathCheck` alert; a failed page is an outage of the paging path itself |
| `PgBackRestFullStale` | `pgbackrest info --output=json` plus `/var/log/pgbackrest`; compare the newest full timestamp with the weekly timer | a full was missed or failed: fix the timer/repository, then run a full backup and verify before expiry |
| `PgBackRestCheckFailing` | the check service log, `pgbackrest check` output, archive command permissions and `/var/log/pgbackrest` | WAL is not reaching the repository: restore archiving before the next release, and treat the last good backup as the current recovery point |
| `OffsiteDumpFailing` | `ctt_offsite_dump_status{artifact="offsite"}` and the weekly unit's journal | status `0` or absent: check the sender, recipient file, transfer key and pinned host key, then run the unit and confirm status `1` |
| `OffsiteDumpStale` | `ctt_offsite_dump_last_success_timestamp_seconds{artifact="offsite"}` and the weekly unit's last successful run | no verified dump for over nine days: treat the offsite layer as missing and fix the cadence or target reachability |
| `OffsiteDumpRetentionShort` | `ctt_offsite_dump_count{artifact="offsite"}` and the `verified` column from the list command | fewer than four verified copies for 30m: restore the cadence instead of pruning further |

### Silencing

Silence the alert, not the monitoring, and always with a reason and an expiry:

```bash
docker exec ctt-alertmanager amtool silence add \
  --alertmanager.url=http://127.0.0.1:9093 \
  --author="<you>" --comment="<why, with a ticket or a plan>" --duration=2h \
  alertname="<rule>"
```

Use the labels you actually see in the notification. Prefer the narrowest matcher that covers the
known condition — silencing a whole `host` hides the next, unrelated failure on that host. Review open
silences when an incident ends; a forgotten silence is the same as a deleted alert rule.

### Proving the path still works

Do this after changing a rule, the routing or the bot credentials:

```bash
# 1. Alertmanager loaded the configuration you think it did.
docker exec ctt-alertmanager amtool check-config /etc/alertmanager/alertmanager.yml

# 2. Send one alert that expires on its own. An alert whose endsAt passes is the path
#    Prometheus takes when a series disappears, and in 0.35.0 it is the only resolver
#    that notifies: deleting an alert through the API (`amtool alert resolve`) removes
#    it without sending RESOLVED.
docker exec ctt-alertmanager amtool alert add --alertmanager.url=http://127.0.0.1:9093 \
  "--end=$(date -u -d '+90 seconds' +%Y-%m-%dT%H:%M:%SZ)" \
  alertname=PathCheck severity=critical host=deployment \
  summary="paging path check"

# 3. The FIRING message arrives within a minute. The RESOLVED message follows within one
#    group interval after the alert expires (up to five minutes; longer if other groups
#    are already queueing).

```

If the message does not arrive, check in this order: `docker logs ctt-alertmanager 2>&1 | grep -i telegram`
(Alertmanager logs the rejection reason and never the token), the two credential files under
`deploy/secrets/run/` (empty means the SOPS payload has no value yet — add it and re-render), and
`alertmanager_notifications_failed_total` in Prometheus (a non-zero rate also raises
`TelegramDeliveryFailing`). A failed delivery is visible; a channel that never receives anything is not,
which is why the rule exists.

### Rotating the bot credential

1. Create the replacement token with BotFather, then put it into the SOPS payload as
   `TELEGRAM_BOT_TOKEN` and re-render the secrets (`deploy/secrets/render.sh --env prod`).
2. Recreate Alertmanager from the stack directory:
   `docker compose -f deploy/observability/docker-compose.yaml up -d --force-recreate alertmanager`.
   The notifier re-reads
   `bot_token_file` and `chat_id_file` on every delivery, but `render.sh` writes a **new file** (new
   inode) and a single-file bind mount keeps pointing at the old one — so without the recreate the
   container keeps serving the previous credential.
3. Repeat the "Proving the path still works" steps, then revoke the old token in BotFather.

### Escalation

There is one operator and one channel today, so escalation is a decision, not a rota:

- First `critical` repeat (one hour): the condition is still true. If you cannot act now, silence it
  with the reason and the time you will act.
- Three repeats: write the incident down, including what you already ruled out.
- A `critical` that fires while you are already working another incident: fix the one with user-visible
  impact first; silence the other with a note that points at the active incident.

## Deploying a signed image

The deploy job ships a digest the publish workflow signed. It verifies before it
starts anything, and it never builds on the host: a host build would be an image
no one signed, which is the case this check exists to exclude.

The release itself is `deploy/lib/release.sh`, the implementation the laptop and
the staging stack run. On the deployment host it replaces the colour that is not
serving, switches the edge to it, watches a window that can send traffic back,
and leaves the previous colour running — so a rollback is a switch, not a
deploy. The production stack (`deploy/prod/`) supplies only the overlay, the
upstream variants and the deployment facts; see its README for the layout.

```bash
# The digest is printed by the publish run and pinned in the deploy job.
IMAGE=ghcr.io/ahogek/ctt-server@sha256:<digest>

deploy/verify-image.sh "$IMAGE"     # signature + provenance, identity pinned

# --next releases the colour that is not serving. --image pulls that digest and
# refuses to go on unless the new container is running exactly it.
./deploy/prod/release.sh --next --image "$IMAGE" --observe 300
```

On a host that has never released, `./deploy/prod/release.sh --next
--first-release --image "$IMAGE"` says so explicitly. "Nothing is serving" is
read from the running containers, not from the symlink: a host whose edge points
at a colour that has no container is the same fact as an edge that never
started, and guessing would turn either into a release that accepts traffic.

Pulling a private package needs a registry credential; the deploy job takes it
from the Jenkins credential `ctt-ghcr-registry` (username plus a token with
`read:packages`). Without that credential the job still runs the verification
and says the package has to be publicly pullable — `cosign` reads the
signature from the transparency log and the attestation from the registry, so
the check itself works either way, but `docker pull` does not.

The deploy job on the existing Jenkins server is named `ctt-server-prod`. A
job named `ctt-server-test` is deprecated and must not be used for a release.
When the Jenkins controller runs as a bridge container instead of on the
deployment host, loopback inside the job is not the host loopback. The job
therefore runs the data-plane probe, the deploy and the post-release edge read
in one per-build `myjenkins-blueocean:latest` helper started with `--network
host`, the Docker socket group and `--volumes-from jenkins-blueocean`. The same
volumes supply `/var/jenkins_home/.docker/config.json` for private pulls.
Inside that helper `DEPLOY_HOST=127.0.0.1` and the Prometheus, edge, admin and
application URLs are loopback on the deployment host. `DEPLOY_HOST` is a
host-reachable address only when the agent itself runs on the deployment host;
do not pass a LAN address for this helper-based job — the services listen on
loopback. The application containers still use loopback for PostgreSQL and
Redis because they are host-networked (`DB_HOST` and `REDIS_HOST` stay at
`127.0.0.1` in `deploy/prod/stack.env`). The helper is removed in the job's
`post always`, including when the build is aborted.

`RELEASE_REF` chooses the Git ref the job checks out. It defaults to `master`,
so a normal release starts from protected code. While a fix is still on
develop, the trigger must set `RELEASE_REF=develop` explicitly; the master sync
still needs its own authorization.


## Backups and restore

Production PostgreSQL is backed up by pgBackRest on the deployment host. The
full procedure, retention rationale and file layout are in
[Encrypted PostgreSQL Backups](pgbackrest.md). The short version under pressure
is:

```bash
sudo -u postgres pgbackrest --stanza=ctt-prod --log-level-console=info check
sudo -u postgres pgbackrest --stanza=ctt-prod verify --output=text
sudo -u postgres pgbackrest --stanza=ctt-prod info
```

`check` forces a WAL switch and proves the archive command works; `verify`
reads the repository; `info` shows the backups and their status. None of the
three proves a restore. The restore drill writes to
`/var/lib/postgresql/ctt-pgbackrest-drill-*`, starts on a separate port with
`archive_mode=off`, prints the restored Flyway version, row counts and public
table count, then stops. Production data is never restored over.

For an archiveable drill, add `--compare-counts --record FILE`. The script
compares live and restored `audit_logs` and `coding_sessions` counts, fails on
any non-zero delta, and writes a red or green record to the chosen path. Keep
the record outside `docs/`; file it, then delete the scratch data directory.
The full command and record fields are in
[Encrypted PostgreSQL Backups](pgbackrest.md#restoring).

`PgBackRestFullStale` means a weekly full was missed; read the pgBackRest log
and `info` before the remaining fulls age out. `PgBackRestCheckFailing` means
WAL archiving or the repository is broken: fix it before the next release,
because a running application with no archived WAL has no recovery point. The
check service publishes failure as `ctt_pgbackrest_status=0`, so the alert stays
visible after the check process exits.

The passphrase lives only in SOPS and the `0440` host include file. If it is
lost, existing backups are unreadable; do not rotate it by editing the file in
place. Render a new repository, prove a restore, and only then retire the old
passphrase.

### Offsite encrypted dump

The offsite layer is a weekly systemd unit: production `pg_dump` streams
through `age` with pipefail into a ciphertext on the access host. Four verified
copies are kept. The receiver checks the SHA-256 digest, writes a sidecar,
publishes the pair atomically and only then prunes older copies; no plaintext
dump is written on either host. An unreachable target fails the unit and
publishes `ctt_offsite_dump_status=0`.

`deploy/backup/bin/list-backups.sh` prints both layers with symbolic names:

```text
$ deploy/backup/bin/list-backups.sh
pgBackRest
  stanza=ctt-prod status=1 newest_full_age_seconds=345600
offsite
  ctt-prod-<timestamp>.dump.age  <bytes>  <sha256>  yes
```

One offsite line appears per retained copy (four when healthy): name, size,
SHA-256 digest and a `verified` flag. The flag means the receiver's sidecar
digest matched the ciphertext; it is not a restore result. The command prints
no paths, hosts, accounts or key identifiers.

To recover, the offline recovery-key holder decrypts one retained ciphertext on
a recovery machine and restores it into a scratch cluster with the restore
drill. Keep the drill as the proof: matching digests and a `verified yes` line
prove transfer integrity only, not that the data can be restored. Dumps carry
audit rows and encrypted OAuth/TOTP material, so all four weekly copies are
secret-bearing and live for about 28 days before pruning. Deletion happens only
after a new copy has been verified and published; the deployment and access
hosts never hold the private key.

```bash
# Only needed on a host that pulls by hand rather than through the job.
echo "$GHCR_TOKEN" | docker login ghcr.io --username AhogeK --password-stdin
```

`verify-image.sh` exits `2` when it cannot run at all — `cosign` missing, or a
tag instead of a digest — and `1` when the signature or the attestation does not
match this repository's publish workflow. Both are deployment blockers; neither
is a warning to look at later.

Rolling back is a switch to the colour that is still running the previous image:

```bash
./deploy/prod/release.sh --rollback
```

Tags are not a rollback target: `latest` moves with every release, and a tag
that names a commit can name a different build of that commit, so a rollback
that names either can land on the build you were rolling back from. The release
tag `X.Y.Z` names the released image; the digest the publish run printed names
it exactly.

If verification fails on a digest that used to pass, treat the registry or the
signing identity as suspect before touching the host: re-run
`cosign verify-attestation` by hand, compare the certificate identity it prints
with `.github/workflows/publish.yml`, and check the Rekor entry's timestamp
against the publish run.

Replacing the single container restarts the only instance, so every release
still costs the connections in flight. The cutover that avoids this — replace
the idle colour, switch the edge, hold a five-minute window, roll back by
switching — is rehearsed in [`deploy/local/README.md`](../deploy/local/README.md);
it applies to this host once it runs two slots.

### Installing the verification tools

Three binaries do the verification work: `cosign` checks the image signature and
the provenance attestation, `sops` decrypts the secret payloads during a render,
and `age` encrypts the weekly offsite dump. Install them from the repository
rather than from a release page:

```bash
scripts/install.sh                      # all three, into ~/.local/bin
scripts/install.sh --tool cosign        # one tool
scripts/install.sh --verify-only        # what is installed, download nothing
```

The script pins a version per tool (`v2.6.0` for cosign, `v3.13.3` for sops and
`v1.4.0` for age), resolves the release asset name from a table — cosign and
sops publish bare binaries with different naming rules, while age publishes a
tar archive with no checksums manifest — verifies the digest against the
project's published checksums or pinned release digest, stages the binary beside
the destination and renames it over the old one (a rename is atomic, so a failed
download or an interrupted copy cannot replace a working binary with a broken
one), and then runs the binary's own version command to prove it. It never uses
`sudo`, and a second run reports the current version instead of downloading
again. Exit codes: `0` success, `1` usage/platform/download failure, `2` a
binary that is installed but does not report the pinned version.

The default prefix `~/.local/bin` is not on `PATH` on a stock machine, and
`deploy/secrets/render.sh` calls `sops` by name. Add it once:

```bash
export PATH="$HOME/.local/bin:$PATH"    # or --prefix somewhere already on PATH
```

The pinned cosign is deliberate: `v3` changed flags that `verify-image.sh` uses,
and the deployment host verified `v2.6.0` against a real digest. Moving the pin
is a change with a verification run behind it.

What the checksum proves and what it does not: it proves the file that arrived
over TLS is the file the project published for that release — a truncated
download, a cached proxy body, or an HTML error page saved under the asset name
is caught. It does not prove the release itself is authentic. Both projects
publish signatures over their checksums files, and verifying those needs
`cosign`, which is the thing being installed; the script leaves that to whoever
has a working `cosign` afterwards rather than pretending the digest is a
signature.

`scripts/tests/install-functions-test.sh` covers the mapping tables without a
network, and `scripts/test-install-matrix.sh` runs `scripts/tests/install-probe.sh`
— the same end-to-end sequence — on this host plus Debian, Ubuntu and Alpine
containers, installing **both** tools in each so the libc-specific parts are
exercised on the shapes that matter — that is the evidence behind the claims on
this page. `.github/workflows/installer-test.yml` repeats the probe on
stock `ubuntu-24.04` and `macos-15` runners, but it is manual
(`workflow_dispatch`) and **has not been run yet**: it is there so a release can
ask a clean runner the same question, not because it has been heard to pass.

## Release walkthrough for a newcomer

This is one production release in the order it happens, for someone who has not
run one before. Each step names the result that lets you continue; when a step
does not produce it, stop there and read the chapter that explains the failure
instead of pushing on to the next command.

### What must already be true

- The checkout on the deployment host is the ref the deploy job would release.
  The deploy job chooses it with `RELEASE_REF` (default `master`); do not release
  from a working tree with uncommitted changes.
- `deploy/prod/prod.env` names this deployment, and the production secret payload
  has been rendered (`./deploy/secrets/render.sh --env prod`) by the deploy job or
  by an operator holding the age identity. A missing value fails the container at
  startup rather than falling back to a development default.
- PostgreSQL and Redis run on the host, the database and role match
  `deploy/prod/stack.env`, and no single-container `ctt-server` or
  `ctt-server-test` process from the old layout is still holding a production port.
- `cosign`, `sops` and `age` are installed from this repository with
  `scripts/install.sh`, and their directory is on `PATH`.

### 1. Verify the digest before touching the host

The Publish workflow prints a digest. A tag is not a release target: it can move,
so the bytes started would not be the bytes verified.

```bash
IMAGE=ghcr.io/ahogek/ctt-server@sha256:<digest>
deploy/verify-image.sh "$IMAGE"
```

Continue only on exit `0` and the line
`verify-image: verified ghcr.io/ahogek/ctt-server@sha256:<digest>`. Exit `2`
means the check could not run (cosign missing, or a tag instead of a digest);
exit `1` means the signature or the attestation does not match this repository's
publish workflow. Neither is a warning to look at later.

### 2. Start the edge on a host that has never released

Only on the first release. This seeds the upstream choice and starts the edge;
it starts no colour, because a colour started outside the release would be an
unverified build serving traffic.

```bash
./deploy/prod/up.sh
```

It prints the edge port it is starting and exits non-zero if one of those older
single-container deployments still owns a production port.

### 3. Release the idle colour

```bash
./deploy/prod/release.sh --next --image "$IMAGE"
```

On a host that has never released, add `--first-release`:

```bash
./deploy/prod/release.sh --next --first-release --image "$IMAGE"
```

`--next` picks the colour that is not serving (blue when nothing serves), pulls
the digest, starts that colour, waits for readiness, switches the edge and holds
the window. The four numbered steps are the outline of the operation. This is a
first release, so the target is blue and there is no previous colour:

```text
[1/4] pulling ghcr.io/ahogek/ctt-server@sha256:<digest>
[2/4] replacing blue
[3/4] waiting for blue to be ready
[4/4] switching and watching for 300s
  10s: probe_success=1 5xx=0/s p95=0.041s http=200
  ...
blue is serving: 300s with <N> p95 samples, no probe failure and no 5xx
```

The count varies with the traffic in the window; a run that never measures p95
fails instead of reporting success. A first-release breach has no previous
colour to return to: the script exits `1`, its last line reports that traffic did
not return, and the new colour stays at the edge because nothing else is
running. Treat the release as failed and fix forward; do not assume the old path
was restored. A later release is different: a breach returns traffic to the
colour that still runs the previous image, and that colour keeps serving.

### 4. Prove the release from outside

The release script checks the image and the window itself; this is the
independent read a newcomer can repeat.

```bash
# The public path through nginx, the tunnel and the edge.
curl -sS -o /dev/null -w '%{http_code}\n' \
  https://<public-host>/ctt-server/api/v1/config/public        # 200

# The container runs the digest the verification accepted.
docker inspect --format '{{.Config.Image}}' ctt-prod-app-<colour>

# Every public probe is back to 1 (wait for the next scrape if it just moved).
docker exec ctt-prometheus wget -qO- \
  'http://127.0.0.1:9090/api/v1/query?query=probe_success%7Bjob%3D%22blackbox-public%22%7D'
```

The third answer is the same series `TunnelDown` reads. Its `for: 2m` delays
only the pending-to-firing transition: the alert resolves on the first
evaluation where the expression is false. Re-read the probes instead of waiting
two minutes, and keep polling after they return to `1`.

### 5. Later releases and a rollback

Every release after the first is the same command without `--first-release`:

```bash
./deploy/prod/release.sh --next --image "$IMAGE"
```

A rollback switches traffic back to the colour that is still running the
previous image; it takes no image and no `--next`, because it goes back rather
than forward:

```bash
./deploy/prod/release.sh --rollback
```

**Migration boundary — terms consent (v0.125.5).** After
`V20261213120000__revoke_implicit_oauth_terms_acceptance.sql` has been applied,
do **not** roll back to `<=0.125.4` with `--rollback`: the old filter accepts a
missing or blank terms claim and the old OAuth registration writes implicit
consent, so a switch back silently restores the defect. Drain all old-version
instances before running the migration, and make the new code the only OAuth
writer. If the observation window fails after the migration, forward-fix and
release a newer digest. Restoring a pre-migration database snapshot is an
irreversible data decision and needs two independent reviewers before it is
considered; it must never be treated as a routine rollback.

To move forward again, switch to the colour that was serving before the
rollback. It still runs the image the deploy job verified, so the switch is the
whole step; `./deploy/prod/release.sh <colour>` without `--image` would build
the local checkout and replace the running container, bypassing the digest
assertion:

```bash
./deploy/prod/switch-colour.sh <colour>
```

Only a newly published digest is a release, and it takes
`./deploy/prod/release.sh --next --image "$IMAGE"`.

A previous colour exists only after two colours have run. On a host that has
completed just one release, `--rollback` waits up to 120 seconds for the idle
colour's rate series, then exits with `<colour> has no rateable metrics in
Prometheus; the window cannot judge it`. Nothing switches; fix forward instead.

If the older image breaches the window too, the script says so and leaves
traffic where it is. There is no healthy colour to return to, so the next step
is a fix forward, not another switch.

### When a step stops you

| What you see | What it means | What to do |
| --- | --- | --- |
| `reference must be digest-pinned` | a tag was passed as `IMAGE` | use the digest the Publish run printed |
| `cosign is not installed` | verification cannot run at all | `scripts/install.sh --tool cosign`, then re-verify |
| `verify-image` exits `1` | signature or attestation mismatch | do not deploy; compare the certificate identity and Rekor time with the publish run |
| `cannot tell which colour serves now: unknown` | this host has no recorded release | add `--first-release` only if the host truly never released |
| `Prometheus is not answering` | the observation window cannot judge anything | start the observation stack; a release without probes is not a release |
| `<colour> never became ready` | readiness stayed 503 for three minutes | read the colour's log and readiness body; the serving colour did not move |
| `returning traffic to <colour>` | a later release breached; traffic is returning to the previous colour | fix the cause before retrying the same digest; the previous image is still serving |
| `traffic did not return to` | the switch back did not complete: on a later release the previous colour exists but the edge refused the return (reload, admin endpoint, or the request through it); on a first release there is no previous colour to return to | run `./deploy/prod/switch-colour.sh` with no argument to confirm which colour the edge holds now; if it holds the previous colour, verify the public path and retry the release; if it holds the new colour, repair the edge/admin path and return traffic on a later release, or fix forward on a first release |
| `runs <ref>, not the reference the deploy job verified` | the pulled image does not carry that digest | stop; treat the registry or the verification as suspect |
| `--rollback does not take --image` | a rollback was given a new target | rerun `--rollback` alone; the previous colour already holds its image |
| `nothing is serving yet` | a rollback was attempted on a host with no serving colour | release the first colour instead |
| `<colour> has no rateable metrics in Prometheus; the window cannot judge it` | the rollback target has no running container, often after only one release; the script waits 120 s before giving up | complete a second release before relying on rollback; nothing switched, so fix forward |

Do not start a colour with a bare `docker compose up`, do not pass `--observe`
with a shorter window than production uses, and do not hand-switch the edge to a
colour that has not answered readiness. Each of those bypasses a check this
walkthrough depends on.

## Edge headers and limits

Two hops sit in front of the application, and each has one job in the header
conversation:

| Hop | Its job |
| --- | --- |
| nginx on the access host (`deploy/edge/nginx/ctt-server.conf`) | terminates TLS, serves the SPA at `/`, appends the real client to `X-Forwarded-For`, states `X-Forwarded-Proto: https` |
| Caddy edge (`deploy/edge/Caddyfile`) | trusts the tunnel peer so the chain survives, keeps stating `https`, bounds body size and timeouts |

The application reads the chain right-to-left and skips only the peers listed in
`ctt.security.trusted-proxy-addresses`. That is why order matters: the value our
own hop appends must be the rightmost one, and a value a caller prepends stays
harmlessly to the left.

Two settings are easy to get wrong, and both fail silently:

- **Caddy must trust the tunnel peer.** By default it replaces `X-Forwarded-For`
  with the immediate peer, so every visitor looks like `127.0.0.1` and the
  address-based rate limit sees one client. `servers { trusted_proxies static
  127.0.0.1 }` makes it append instead.
- **A catch-all `handle_errors` rewrites every status.** Without a status
  matcher it turns the body limit's `413` into `503`, which reports the service
  as down when the request was simply too large. The block is scoped to
  `502 503 504`.

Both hops cap the body at the same number of bytes — `4194304` (4 MiB) — because
whichever answers `413` first makes the other look innocent. The ceiling comes
from the largest legitimate body: a sync push of 1000 sessions with free-text
fields at their documented limits, about 1.7 MiB before the JSON envelope.

### What the Caddy hop received

The proof is what the next hop sees, so watch the application's own request log
while sending one request. The application masks addresses before logging, so a
probe address of `203.0.113.9` appears as `203.0.113.***`:

```bash
docker run --rm --network container:ctt-edge curlimages/curl:8.11.1 -sS \
  -H 'X-Forwarded-For: 203.0.113.9' \
  -o /dev/null -w '%{http_code}\n' http://127.0.0.1:18080/ctt-server/api/v1/config/public
docker logs --tail=20 "$(docker ps --filter name=app-blue --format '{{.Names}}' | head -1)" \
  | grep 'clientIp=203.0.113.\*\*\*'
```

The body limit needs a body over it, not a special route — every path answers
`413` before the proxy forwards anything:

```bash
head -c 4200000 /dev/zero | docker run --rm -i --network container:ctt-edge \
  curlimages/curl:8.11.1 -sS -o /dev/null -w '%{http_code}\n' --data-binary @- \
  http://127.0.0.1:18080/ctt-server/api/v1/sync/push      # expect 413

docker stop "$(docker ps --filter name=app-blue --format '{{.Names}}' | head -1)"
docker run --rm --network container:ctt-edge curlimages/curl:8.11.1 -sS -o /dev/null \
  -w '%{http_code}\n' http://127.0.0.1:18080/check        # expect 503
docker start "$(docker ps --filter name=app-blue --format '{{.Names}}' | head -1)" 2>/dev/null || true
```

### What the nginx hop did

Only a request that traverses the access host proves its half, and only that
host's access log holds the unmasked client address:

```bash
curl -skI --resolve ctt.example.com:443:127.0.0.1 https://ctt.example.com/ctt-server/api/v1/config/public | head -1
tail -n 3 /var/log/nginx/ctt-access.log     # $remote_addr is the real client
```

Both stacks keep their limits in step, so after changing either one re-run the
two probes above rather than reading the files.

## Publishing the web frontend

The public hostname serves two kinds of traffic from one vhost: the API under
`/ctt-server/` and the ctt-web build as static files at `/`. Publishing the
frontend therefore replaces a directory on the access host; it does not touch
the tunnel, the edge, the application or any container.

Build the bundle in the ctt-web checkout:

```bash
pnpm run build
```

Create the destination once on the access host:

```bash
sudo install -d -o root -g root -m 0755 /var/www/ctt.ahogek.com
```

Publish from the build machine. The remote half of rsync runs under the access
host's authenticated sudo: an ordinary SSH user cannot write a root-owned `0755`
directory. Keep `--rsync-path='sudo rsync'` as one quoted argument:

```bash
rsync -az --delete --rsync-path='sudo rsync' dist/ <access-host>:/var/www/ctt.ahogek.com/
```

Keep the tree root-owned and world-readable; nginx's unprivileged worker reads
it and nothing under it is writable by the web server:

```bash
sudo chown -R root:root /var/www/ctt.ahogek.com
sudo find /var/www/ctt.ahogek.com -type d -exec chmod 0755 {} +
sudo find /var/www/ctt.ahogek.com -type f -exec chmod 0644 {} +
```

`install` runs once; the publish, `chown` and `chmod` steps repeat. The command
shape is checked by `scripts/tests/frontend-publish-command-test.sh`. A normal
publish needs neither `nginx -t` nor a reload: nginx reads the replacement files
on its next request. Install or change the vhost in the same change window as a
publish, then:

```bash
sudo cp deploy/edge/nginx/ctt-server.conf /etc/nginx/conf.d/ctt-server.conf
sudo nginx -t && sudo systemctl reload nginx
```

The vhost owns the cache policy. Every successful file under `/assets/` carries
a content hash in its name and is answered `Cache-Control: public,
max-age=31536000, immutable`; a missing asset gets its own `no-store` 404, so a
failed request is never cached. `index.html`, `theme.js` and the other unhashed
files are `no-cache` and revalidated on each navigation, so a publish is visible
without a purge.

`--delete` removes the previous build's hashed files: a tab still holding the old
`index.html` can miss a chunk until its next navigation loads the new entry
point.

Verify from outside the host; unknown paths must return the SPA, never the API:

```bash
curl -sI https://<public-host>/ | head -1                       # 200
curl -sI https://<public-host>/oauth/callback | head -1         # 200
curl -sI https://<public-host>/no/such/route | head -1          # 200
curl -sI https://<public-host>/ | grep -ci strict-transport-security   # 1
curl -sI https://<public-host>/assets/<hashed-asset> | grep -i cache-control
curl -sI https://<public-host>/assets/does-not-exist.js | grep -i cache-control  # no-store
curl -sI https://<public-host>/ctt-server/api/v1/config/public | head -1  # 200
```

A `/` answered by the API, or an `/oauth/callback` that returns `404`, means
`location /` is missing or still proxying: restore the static locations rather
than pointing the root at the tunnel.

## Recovering a dropped tunnel

`frps` and `frpc` are host services managed by systemd, not Compose services:
`frps` runs on the access host, `frpc` on the deployment host. The application
stack neither starts nor restarts them, and restarting a colour will not repair
a broken tunnel. The tunnel is also shared host infrastructure, so a change to
its configuration can affect public endpoints that have nothing to do with this
application.

```text
client → nginx :443 (access host) → frps :18080
       ══ tunnel ══ frpc → Caddy edge 127.0.0.1:18080 (deployment host)
       → serving colour 127.0.0.1:8090 or :8093
```

The edge and the tunnel are separate failure domains. A working edge on
`127.0.0.1:18080` says nothing about the tunnel, and a connected `frpc` says
nothing about whether the colour behind the edge can answer.

### Read the alert before walking the chain

| What you see | What it means | Where to look first |
| --- | --- | --- |
| `TunnelDown` firing; all public probes `0` | the public path is gone end to end | walk outward from the application, below |
| one `PublicEndpointDown`, other targets answer | that target's DNS, certificate, nginx vhost or service — not necessarily the tunnel | nginx error log and the service behind that target |
| public requests answer 5xx while local requests answer 200 | the edge reaches the application and the application is failing | readiness, application log, fault matrix |
| `curl` on the deployment host's `127.0.0.1:18080` answers | the edge and a colour are alive | `frpc`, `frps`, nginx |
| that same `curl` refuses | the edge or the colour is down | edge container, colour readiness |
| `frpc` cannot connect or times out | control port or firewall changed, or `frps` is not listening | the access host's listener and both units' `serverAddr`/port |
| `frps` log reports login failures | token or config mismatch, or a firewall/control-port change | both frp units and the token files |

### Walk outward from the application

Do not start by restarting the tunnel. Each step below is one command that
proves one hop, so the first failing step is the layer to fix.

1. **The colour.** Read which colour serves, then probe the application port and
   the management port directly:

   ```bash
   ./deploy/prod/switch-colour.sh        # "green (edge holds 127.0.0.1:8093)"
   curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8090/ctt-server/api/v1/config/public
   curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8093/ctt-server/api/v1/config/public
   curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8081/actuator/health/readiness
   curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8082/actuator/health/readiness
   ```

   A `200` on the serving application port and on its readiness endpoint means
   the application is healthy; go outward. Readiness `503` means the
   application is up but its `db` or `redis` indicator is down, so the tunnel is
   innocent — use the fault matrix. Connection refused on both application and
   management ports means the colour is not running; fix that before touching
   the tunnel.

2. **The edge.** It is the only process on the deployment host that owns
   `127.0.0.1:18080`:

   ```bash
   docker ps --filter name=ctt-prod-edge --format '{{.Names}} {{.Status}}'
   docker logs --tail=50 ctt-prod-edge
   curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:18080/ctt-server/api/v1/config/public
   curl -sf http://127.0.0.1:2019/config/ >/dev/null && echo edge-admin-ok
   ```

   `200` locally with the public path down moves the suspicion to `frpc`,
   `frps` or nginx. `503` means the edge is up and the colour is not. Connection
   refused means the edge is not listening. If the edge is gone, start it; this
   is the one command that starts the edge and nothing else:

   ```bash
   ./deploy/prod/up.sh
   ./deploy/prod/switch-colour.sh
   ```

   `up.sh` seeds the upstream choice only when no active link exists and then
   starts the edge. If the link still points at a colour with no container,
   switch to a colour that has answered readiness (`./deploy/prod/switch-colour.sh
   <colour>`) or roll back; do not hand-edit the upstream file.

3. **`frpc` on the deployment host.** It dials `frps`; it does not listen on the
   application port, so `ss` on this host proves nothing about it.

   ```bash
   systemctl status frpc --no-pager
   journalctl -u frpc -n 80 --no-pager
   systemctl cat frpc | grep -E '^ExecStart'
   frpc verify -c <config named in ExecStart>
   ```

   `verify` exits `0` on a parseable config. Restart the unit only after reading
   why it stopped:

   ```bash
   sudo systemctl restart frpc
   systemctl is-active frpc
   journalctl -u frpc -n 20 --no-pager
   ```

   A healthy client logs a successful login and one proxy line per forwarded
   service after the restart. Repeated login failures are a token or config
   mismatch, not a network problem: both ends must hold the same token value, and
   each unit's configuration names its own file. Re-render it from the operator
   machine rather than copying a value onto a host; the procedure and the
   three invocation forms are in [Deployment Secrets](deployment-secrets.md#frp-token-both-tunnel-ends).

4. **`frps` on the access host.** It owns the public end of the tunnel:

   ```bash
   systemctl status frps --no-pager
   journalctl -u frps -n 100 --no-pager
   ss -lntp | grep -E ':18080\b'
   systemctl cat frps | grep -E '^ExecStart'
   frps verify -c <config named in ExecStart>
   ```

   A missing `18080` listener, or a server log that stops at a login or proxy
   error, localises the break here. Restart it as root:

   ```bash
   sudo systemctl restart frps
   ss -lntp | grep -E ':18080\b'
   ```

   The client reconnects on its own; if it does not, restart `frpc` once and
   re-read its log. Do not change `proxyBindAddr`, the control port or the
   allowed-port list during recovery. Those are global settings shared with
   other public endpoints; change them as a planned change and re-run the edge
   probes afterwards.

5. **nginx, TLS and DNS.** Only this hop holds the certificate and the vhost:

   ```bash
   sudo nginx -t
   sudo systemctl status nginx --no-pager
   sudo tail -n 30 /var/log/nginx/ctt-error.log
   sudo systemctl reload nginx
   curl -skI --resolve <public-host>:443:127.0.0.1 \
     https://<public-host>/ctt-server/api/v1/config/public | head -1
   ```

   Reload only after `nginx -t` passes; it applies the vhost without dropping
   connections. If the response is a certificate error while the tunnel is
   otherwise healthy, check the renewal path before the vhost:

   ```bash
   sudo certbot renew --dry-run
   ```

   DNS is observed from outside the host: `dig +short <public-host>` must answer
   the access host's address. A stale address is a DNS change, not a tunnel
   fault.

6. **The public probe.** The same series the alert reads:

   ```bash
   docker exec ctt-prometheus wget -qO- \
     'http://127.0.0.1:9090/api/v1/query?query=probe_success%7Bjob%3D%22blackbox-public%22%7D'
   ```

   Every target must be `1`. A query that returns no series means the public
   target list is missing, not healthy. `TunnelDown`'s `for: 2m` delays only its
   pending-to-firing transition; it resolves on the first false evaluation.
   Keep polling and re-reading the application path, because one good sample
   does not prove the path stays up.

### Proving recovery, not just a running process

A restarted unit says it started; the path says whether it works. Finish with:

```bash
# One request crosses nginx, the tunnel and the edge.
curl -sS -o /dev/null -w '%{http_code}\n' \
  https://<public-host>/ctt-server/api/v1/config/public        # 200

# On the access host: the server logged the client and its proxy lines.
journalctl -u frps -n 30 --no-pager | grep -Ei 'client login|new proxy|start proxy'
```

Then read the application log for one request (`docker logs --tail=50` on the
serving colour) and confirm `clientIp` is the real caller rather than a loopback
address. That proves the header chain survived the restart, which a successful
TCP connection alone does not. Write down the timeline, which layer failed, the
commands that proved it, when the path returned, and whether any colour, token
or config changed.

### What not to do during recovery

- Do not publish `18080` or bypass nginx to test. That removes TLS, the edge
  rate limit and the trusted-proxy chain, and it turns a repair into a new
  exposure.
- Do not restart both frp ends at once unless both configurations changed. You
  lose the ability to tell which restart fixed anything.
- Do not put the token in a tracked config, a shell argument or a log line;
  re-render it with the repository script.
- Do not assume a 5xx is a tunnel failure. Read the local edge response first;
  an application dependency that is down produces the same public symptom.
- Do not swap colours to compensate for a tunnel outage. The colour switch does
  not restore a broken tunnel, and it removes the evidence you need.

## Six-fault decision matrix

Six faults have a drill contract: the database stops, Redis stops, the
application is killed, the disk fills, the mail outbox stops draining, and the
tunnel client disconnects. The matrix is the first-ten-minutes view. Each row
names the symptom, the check that proves the layer, the action and the result
that ends the incident; the long procedures are the chapters linked at the end.

The commands address production. The drill scripts in the second table are
guarded exercises, not production repair commands: five run against an isolated
local or staging stack, and the `frpc` drill is a real public outage on the host.

| Fault | First signal | Prove the layer before acting | Act | Recovery proof |
| --- | --- | --- | --- | --- |
| PostgreSQL stops | readiness `503` with `db` down; requests that need the database fail; readiness probes read `0` | `curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8081/actuator/health/readiness`; `sudo -u postgres psql -d ctt_server_prod -c 'select 1'`; the PostgreSQL unit's status and log | start PostgreSQL; if it will not start, read its log and free disk before retrying. Do not restart the application first. If the data is damaged, stop writes and use [Backups and restore](#backups-and-restore) | readiness `200` with `db` up; one public request answers; `probe_success` stays `1` for two minutes |
| Redis stops | readiness `503` with `redis` down; rate-limit or second-factor paths fail; `redis_up{job="redis"}` is `0` | the same readiness endpoint; `redis_up{job="redis"}` in Prometheus; the Redis unit's status and log | start the Redis unit. Never run `FLUSHDB` or `FLUSHALL`: the instance is shared, and database `2` belongs to this service while database `1` belongs to another. A restart can drop rate-limit windows and pending second-factor challenges, which is expected | readiness `200`; `redis_up` is `1`; a login plus second-factor path completes |
| The application is killed | the serving colour stops; public requests answer `503` or reset briefly; the container is exited or restarting; its readiness port refuses | `./deploy/prod/switch-colour.sh`; `docker ps -a --filter name=ctt-prod-app-`; `docker inspect --format '{{.State.ExitCode}} {{.State.OOMKilled}}' ctt-prod-app-<colour>`; `docker logs --tail=100` | `restart: unless-stopped` normally brings it back. If it stays down, `docker start` the same container, or release the idle colour and switch. `OOMKilled: true` means find the memory cause instead of restarting in a loop. `kill -9` skips graceful shutdown; sessions are stateless and PostgreSQL is the source of truth | readiness `200`; the local edge answers `200`; `probe_success` is `1`; the log shows a clean start and no repeat kill |
| The disk fills | `HostDiskSpaceLow` (root above 90%); `No space left on device` in PostgreSQL, the application or Docker; audit writes move to `DROPPED`; a container cannot start | `df -h /`; `df -i /`; `docker system df`; `sudo journalctl --disk-usage`; `sudo du -x -h --max-depth=1 "$(docker info --format '{{.DockerRootDir}}')" \| sort -h` | remove only rebuildable data: stopped containers, unused images, build cache, rotated logs, vacuumed journal. Never delete volumes, `pg_wal` or backups to buy space. If PostgreSQL has stopped, free space first, then start it and verify | `df` back under the threshold; readiness `200`; one write path (audit or mail) succeeds; `probe_success` is `1` |
| The mail outbox stalls | `MailOutboxStalled` (oldest entry over 300 s, or the gauge is `NaN`); `PENDING` backlog grows; `FAILED` or `CANCELLED` rows accumulate | the two mail gauges in Prometheus (`cttserver_business_mail_pending{status=...}`, `cttserver_business_mail_pending_oldest_seconds`), then: `select status, count(*), min(created_at) from mail_outbox group by status order by status;` and `select id, status, retry_count, max_retries, next_retry_at, last_error from mail_outbox where status in ('PENDING','FAILED') order by created_at limit 10;` | an authentication or permanent provider refusal needs a credential or sender fix; `FAILED` rows retry themselves at `next_retry_at`; `CANCELLED` is terminal and needs a re-enqueue decision, not a status flip in SQL. Do not mass-update rows to force retries; the application resets zombie `SENDING` rows itself | oldest-pending age falls, `PENDING` drains, and one test mail is delivered |
| `frpc` disconnects | `TunnelDown`; every public probe is `0`; the local edge still answers `200` | [Recovering a dropped tunnel](#recovering-a-dropped-tunnel), steps 1–3: local edge, `systemctl status frpc`, `journalctl -u frpc` | restart `frpc`; repeated login failures mean the token or config differs between the ends, so re-render the token rather than copying it. If `frps` is also down, use step 4 of that chapter. Do not change `frps` global settings during recovery | `frpc` is active, its log shows a login and one proxy line per service, the public request answers `200`, and the probes stay `1` for two minutes |

### Drill contracts

The harness is one entrypoint with one script per fault. Every script is
independently runnable, but the entrypoint is the supported form because it
prints the resolved plan and applies the shared guards. None of these drills has
been executed as part of writing this runbook: a drill counts only when its own
evidence record exists from a real run on the named target or announced host
window.

```text
scripts/drills/run-drill.sh <drill> [--stack local|staging] [--allow-staging]
  [--app-container NAME] [--evidence-dir DIR] [--timeout SECS]
  [--confirm | --dry-run]
scripts/drills/run-drill.sh all --dry-run
```

The drill keys are `stop-db`, `stop-redis`, `kill-app`, `disk-full`,
`outbox-stuck` and `frpc-disconnect`. `all` is dry-run and validation only: it
prints every permitted plan, cannot be combined with `--confirm`, and never
injects a fault. Run one named drill with `--confirm` for a real execution.
`--evidence` is accepted as an alias for `--evidence-dir`.

| Drill | Script | Scope and guard | Evidence |
| --- | --- | --- | --- |
| stop database | `scripts/drills/stop-db.sh` | local or staging stack; per-stack container allow-list and Compose project label; production project refused; red unless readiness reports `503 OUT_OF_SERVICE` | `.omp/acceptance/p5-3/stop-db/<UTC-ISO8601>-<pid>/` |
| stop Redis | `scripts/drills/stop-redis.sh` | same stack guards; never the shared production instance; red unless readiness reports `503 OUT_OF_SERVICE` | `.omp/acceptance/p5-3/stop-redis/<UTC-ISO8601>-<pid>/` |
| kill the application | `scripts/drills/kill-app.sh` | one named application container from the stack allow-list; SIGKILL the main host process through local root, passwordless sudo, or `--remote-sudo-host`/`--remote-sudo-pane`; `docker kill` is a manual stop and is never accepted as restart-policy proof | `.omp/acceptance/p5-3/kill-app/<UTC-ISO8601>-<pid>/` |
| fill the disk | `scripts/drills/disk-full.sh` | bounded 32 MiB loopback ext4 image; never the host root filesystem | `.omp/acceptance/p5-3/disk-full/<UTC-ISO8601>-<pid>/` |
| stall the outbox | `scripts/drills/outbox-stuck.sh` | local or staging with the sandbox SMTP host; no real recipients | `.omp/acceptance/p5-3/outbox-stuck/<UTC-ISO8601>-<pid>/` |
| disconnect `frpc` | `scripts/drills/frpc-disconnect.sh` | real public outage, not isolated; host-only; requires `--allow-host-tunnel` and `--public-url`; announce a window and run it on the deployment host, never a subagent | `.omp/acceptance/p5-3/frpc-disconnect/<UTC-ISO8601>-<pid>/` |


`kill-app` proves the Compose restart policy only when SIGKILL reaches the
application's main process on the Docker host: `docker kill` is a manual stop in
Docker, so the policy intentionally does not act. The drill checks that the host
receiving the signal is the Docker engine reported by `docker info`. Without a
safe host path — local root, passwordless sudo, or the tmux-pane sudo bridge in
`scripts/remote-sudo.sh` selected with `--remote-sudo-host`/`--remote-sudo-pane`
— it records `BLOCKED` (exit `6`) and touches nothing. A blocked run is not
proof of restart recovery.

When the restart policy does act but the container never settles into
`running`, `kill-app` waits out the recovery timeout and records exit `5`
without starting the container by hand.

`frpc-disconnect` is not isolated. It stops the client that carries every public
endpoint, so it is a real outage: announce a window, run it on the deployment
host, and treat `--allow-host-tunnel` as the acknowledgement that the outage is
intentional. `--public-url` names the path used to prove recovery. After the
client reconnects, confirm `frpc` is active, the public request answers `200`,
and every public probe is `1`; keep the window open for 300 seconds before
closing it.

`--dry-run` prints the exact plan, including the commands it would run, and exits
`0`; real execution requires `--confirm`. Without `--confirm` the script refuses
and touches nothing. The exit contract is:

| Exit | Meaning |
| --- | --- |
| `0` | green, or a dry-run plan |
| `1` | drill red: a precondition or observation failed |
| `2` | usage error |
| `3` | isolation guard refused; nothing was touched |
| `4` | timeout or interruption |
| `5` | injection happened but recovery or cleanup did not finish; operator action is required |
| `6` | blocked: no safe host SIGKILL path; nothing was touched, so the drill proves nothing |

`scripts/drills/verify.sh` checks the harness itself; `deploy/drills/drills.conf`
holds the defaults, and `--evidence-dir` or `CTT_DRILL_EVIDENCE_ROOT` moves the
evidence root. Each real run writes `evidence.md` and `logs/` under its
`<drill>` directory. The record names the target stack, the resolved containers,
the guard results, the before/injection/observation/recovery measurements and
the verdict. A green dry-run is not a drill result, and a recorded plan is not
an exercised fault: keep both distinctions when reporting.

`verify.sh` mutates the verdict inputs as well: a readiness probe that never
reports `503` during the outage, a failing liveness, and a host SIGKILL that the
restart policy does not recover must all turn red, and a blocked `kill-app` must
issue no command.

The long forms are [Recovering a dropped tunnel](#recovering-a-dropped-tunnel),
[Deploying a signed image](#deploying-a-signed-image),
[Backups and restore](#backups-and-restore), and the alert chapters above.

## Schema changes during a blue-green cutover

Flyway runs when a container starts, and during a cutover the previous colour
is still serving traffic when the new one migrates the schema both of them
share. A migration is therefore not "a change to the database": it is a change
the running version has to survive. Nothing in the Java diff shows that, which
is why this is a procedure rather than a review habit.

### Expand, then contract one release later

Within a release, a migration may only **add** things the old version ignores:

| Change | Same release | Next release |
|---|---|---|
| New table | yes | |
| New column, nullable or with a default | yes | |
| New index (`CREATE INDEX CONCURRENTLY`) | yes | |
| Widen a type, add an enum value | yes, with a `-- contract:` note — the gate cannot tell widening from narrowing | |
| Drop a column, table or enum value | | yes |
| Rename anything | add the new name now, dual-write, drop the old one later | |
| `SET NOT NULL`, add `UNIQUE`/FK to existing rows | backfill and validate it here | enforce it later |

The reason a rename or a `SET NOT NULL` waits is the same as for a drop: the
old colour still writes and reads the old shape. `SET NOT NULL` rejects the old
version's inserts unless it always supplies the column; a rename makes the old
version's statements fail outright.

### The gate that holds this mechanically

```bash
./scripts/check-migrations.sh          # compare against origin/master
./scripts/check-migrations.sh --base origin/develop
```

It rejects, with the file and the statement:

- a released migration edited in place (Flyway would fail `validate` on the next
  start, and the two colours would disagree about the schema's history);
- a version that is not a unique `V<yyyyMMddHHmmss>__name.sql`; the gate sees
  the files on disk, not Flyway's history, so a version older than the latest
  applied one passes here and is then skipped at startup (`outOfOrder` is off);
- `DROP TABLE|VIEW|FUNCTION`, a column `DROP` or `ALTER … TYPE` (PostgreSQL
  makes `COLUMN` optional, so both spellings count), `RENAME TO|COLUMN`,
  `SET NOT NULL`, `TRUNCATE`, `DELETE FROM`, or an `ADD COLUMN … NOT NULL`
  without a default — unless the **file** carries a `-- contract:` note naming
  the release that can perform it.

Index creation is deliberately absent: it blocks writes while it builds, which
is a locking problem for the cutover (use `CONCURRENTLY`) but leaves the running
version working. A gate that flags safe statements teaches authors to write the
note without thinking, which is worse than not having the note.

The note is the point of the gate, not a loophole: writing "after v0.119 clients
stop reading `avatar_url`" forces the author to name what makes it safe.
`scripts/preflight.sh` runs both whenever the range touches `db/migration` or
one of the gates. In CI the static gate runs on every code change, while the
`Migration compatibility` job runs the drill for the set the classifier flags:
`db/migration`, either gate script, the gate's regression test,
`scripts/preflight.sh`, or the workflow itself.

### The proof: both versions on one database

```bash
./scripts/migration-coexistence-drill.sh --old-ref origin/master
```

Runs in throwaway containers. It builds the released revision's jar, migrates a
fresh PostgreSQL with it, registers and activates a user through the old API,
then starts the working tree's jar on the same database and asserts that

- Flyway applied its migrations with no failure row,
- the new version logs the user in and reads `/users/me` and its sessions,
- the old version — never stopped while the new one migrated — still answers
  readiness, `/users/me` and its sessions with the token it issued, and can
  still log the user in.

`DRILL: green` is the only acceptable ending; on red it prints the failing step
and the last lines of the app log. It runs before merge, whenever the range
touches the migration directory or either script, so a schema change the
previous release cannot serve fails there rather than during a cutover. What it
detects is bounded by the requests it makes: only the tables those calls read
and write are exercised, so a `TRUNCATE`, a `SET NOT NULL` or a narrowed type on
a table no request touches passes the drill and shows up as a 500 once traffic
reaches the new colour.

A column-level change the entities disagree with does not even reach the
old-colour assertions: `spring.jpa.hibernate.ddl-auto: validate` stops the new
version at startup first, which is the usual shape of a drill failure. The
old-colour assertions then cover what `validate` cannot see on the tables the
requests touch — that the previous release still reads the schema it was built
against.

### Order of operations in production

1. Migrate behind the old colour only if the migration is additive (§ above).
2. Start the new colour; wait for readiness on the management port.
3. Switch the edge to the new colour.
4. Drain and stop the old colour.
5. In the **next** release, perform the contract step and its `-- contract:` note.

At step 2 both colours write. That is safe only because the schema is a superset
of what either version needs — which is exactly what the two checks above
enforce.

## Rehearsing a release on staging

Staging is a second full stack on the same machine — own Compose project, own
containers (`ctt-stg-*`), own database and ports, own rendered secrets — used for
two things: rehearsing a release and restoring a database. It is not a second
production: every port is loopback and nothing is exposed.

```sh
./deploy/staging/up.sh                                     # on the host: secrets, jar, stack
./deploy/local/on-engine.sh ./deploy/staging/rehearse.sh    # publish, roll back, restore
./deploy/staging/down.sh                                   # stop, keep the volumes
```

The rehearsal runs through `on-engine.sh` for the same reason a local release
does: on Docker Desktop the colours, the edge and Prometheus listen on the
engine's loopback, so a probe started from this shell reaches nothing. `up.sh`
stays on the host because rendering secrets needs the SOPS age key and building
the jar needs the toolchain.

`rehearse.sh` prints `STAGING: green` only after all of:

1. **a release** of the colour that was not serving — the image is rebuilt from
   the staged jar, traffic moves by reload, and a 60 s window applies the same
   assertions as production (no probe failure, no 5xx, p95 ≤ 300 ms);
2. **a rollback** to the previous colour with the image it already runs
   (`--no-build`) — the traffic path and the window, not an older version;
3. **a restore** — `restore-drill.sh` drops the `public` schema, restores a dump
   over the empty database, and asserts the marker row, the Flyway history and
   that the stack answers readiness and the public path afterwards.

What it does not prove: rolling back to an older *version*. Staging builds from
the working tree, so a replaced version would be rebuilt from the current tree;
the digest-pinned release in Deploying a signed image is what closes that gap in
production.

The scripts are shared across stacks: `deploy/lib/switch-colour.sh` and
`deploy/lib/release.sh` read every stack-specific value from a stack file
(`deploy/local/stack.env`, `deploy/staging/stack.env`, `deploy/prod/stack.env`),
and the wrappers in each directory only name the stack. A fourth environment is
a new `stack.env` plus a Compose overlay, not a copy of either script.

The restore drill is destructive by design and refuses to run without `--yes`;
it also refuses any database container whose name does not start with `ctt-stg-`,
which is what keeps it on staging — it drops a schema, not a volume.

## Related

- [Observability](observability.md) — metrics, dashboards, alert rules and the paging path
- [Production Configuration](production-configuration.md) — required environment values
- [Deployment Secrets](deployment-secrets.md) — how secrets reach the containers
- [Key Rotation](key-rotation.md) — overlap windows and verification for JWT, TOTP and OAuth secrets
- [Email Delivery](email-delivery.md) — Resend SMTP setup, failure taxonomy and the 20-message self-test
