# Encrypted PostgreSQL Backups

`deploy/backup/` installs pgBackRest on the deployment host for the production
PostgreSQL cluster. The repository contains scripts, templates and tests only:
the cipher passphrase stays in the SOPS payload and the backup repository stays
on the host.

## What is stored where

| Item | Location | Mode |
| --- | --- | --- |
| Cipher passphrase | `deploy/secrets/secrets.prod.enc.yaml` as `PGBACKREST_REPO1_CIPHER_PASS` | encrypted |
| Non-secret stanza config | `/etc/pgbackrest/pgbackrest.conf` | `0640 root:postgres` |
| Cipher include | `/etc/pgbackrest/conf.d/90-cipher.conf` | `0440 root:postgres` |
| Backup repository | `/var/lib/pgbackrest` | `0770 postgres:postgres` |
| Logs | `/var/log/pgbackrest` | `0750 postgres:postgres` |
| WAL settings | `/etc/postgresql/<version>/main/conf.d/99-pgbackrest.conf` | `0644 root:root` |
| Metrics | `/var/lib/node_exporter/textfile_collector/pgbackrest.prom` | `0644` |

`deploy/secrets/render.sh` deliberately skips the cipher key; only
`deploy/secrets/pgbackrest-cipher.sh` turns it into a plaintext file. That keeps
one readable copy instead of a second one under `deploy/secrets/run/`.

## Retention and schedule

The stanza uses `repo1-cipher-type=aes-256-cbc`,
`repo1-retention-full-type=count`, `repo1-retention-full=3` and
`expire-auto=n`. Three weekly fulls cover at least 21 days, which satisfies the
14-day requirement even if one scheduled full fails. Differential retention is
left unset so differentials survive with their full backup; WAL retention is
also left at the pgBackRest default, which keeps the WAL needed by retained
backups. Expiry runs only after `verify` succeeds — never before.

| Timer | Schedule | What it runs |
| --- | --- | --- |
| `pgbackrest-full.timer` | Sunday 02:00 | full backup, verify, expire |
| `pgbackrest-diff.timer` | Monday–Saturday 02:00 | differential backup, verify, expire |
| `pgbackrest-check.timer` | daily 04:00 | `pgbackrest check`, then publish status |

Timers are persistent, so a missed run catches up after a reboot. PostgreSQL
archives WAL through `/usr/local/bin/pgbackrest-archive-push`, which `exec`s
`pgbackrest archive-push` and preserves its exit status. The name is required:
`pgbackrest check` refuses an `archive_command` that does not contain the
literal `pgbackrest`. `archive_timeout=60` bounds the
window for an inactive cluster without spending the whole recovery-point
objective before archiving starts.

## Installing on the deployment host

Render the cipher key on the machine that holds the age identity, then install
the host files with sudo. The installer does not restart PostgreSQL; the
restart is a separate, visible event.

```bash
./deploy/secrets/pgbackrest-cipher.sh --remote <deployment-host>
ssh <deployment-host>
sudo apt-get install -y pgbackrest
sudo /path/to/repo/deploy/backup/install.sh --pgdata /var/lib/postgresql/19/main
sudo systemctl restart postgresql
sudo -u postgres pgbackrest --stanza=ctt-prod stanza-create
sudo -u postgres pgbackrest --stanza=ctt-prod --log-level-console=info check
sudo -u postgres pgbackrest --stanza=ctt-prod --type=full backup
sudo -u postgres pgbackrest --stanza=ctt-prod verify --output=text
sudo systemctl enable --now pgbackrest-full.timer pgbackrest-diff.timer pgbackrest-check.timer
```

Use the `SHOW data_directory` value from the live cluster for `--pgdata`; do not
copy the path from another host. If the remote renderer cannot use passwordless
sudo it stages a `600` file and prints the exact install command to run on the
host. Encryption settings cannot be changed after `stanza-create`: verify the
cipher include exists before that step.

## Checking and alerting

`pgbackrest check` forces a restore point and WAL switch, so it proves that
PostgreSQL can hand a segment to the archive. `verify` checks repository
integrity but is not a restore. The scripts publish four textfile metrics
through node_exporter:

- `ctt_pgbackrest_status` — `0` when the last check failed, including failures
  that a later `pgbackrest info` would no longer show;
- `ctt_pgbackrest_full_backup_age_seconds` — age of the newest successful full;
- `ctt_pgbackrest_last_backup_timestamp_seconds` — newest backup of any type;
- `ctt_pgbackrest_verify_status` — `0` when the last backup verify failed.


`PgBackRestFullStale` warns after eight days and `PgBackRestCheckFailing` pages
after ten minutes. Both use `stanza="ctt-prod"`; changing the stanza name means
changing the rules, tests and dashboard queries together.

## Offsite encrypted dump

A weekly systemd unit streams the production database through `pg_dump` into
`age` and sends the ciphertext to the access host. `pipefail` makes a failure in
any stage fail the unit, and no plaintext dump is written on either host. Four
verified copies are retained. If the target is unreachable or the receiver
rejects the upload, the unit fails and publishes
`ctt_offsite_dump_status{artifact="offsite"} 0`; a failed run never leaves the
previous green sample in place.

The backup identity is dedicated to this job and is not a SOPS recipient. Its
public key is committed in `deploy/backup/keys/pg-dump-offsite.age.pub`; the
private key stays offline on the operator's recovery machine and is present on
neither the deployment host nor the access host. The receiver stages the
upload, computes SHA-256 against the digest sent by the sender, writes a
`.sha256` sidecar, and moves the ciphertext and sidecar into place only after
they match. Pruning to four copies happens after that verified publish, never
on a failure path. The digest proves transfer integrity only: recoverability is
proved by a later restore drill from the decrypted copy.

The sender uses a dedicated SSH key whose access-side `authorized_keys` entry
runs a forced receiver command, not a shell. The entry uses `restrict` to disable
PTY and all forwarding and points to a fixed receiver root. It deliberately does
not pin a `from="<address>"` source: the deployment host's egress is dynamic and
its HTTP and SSH paths differ, so a source pin fails closed on the next network
change and turns a healthy backup chain into a weekly critical alert. Source
binding should be restored only when a stable, operator-controlled egress or
tunnel address exists. The sender uses `BatchMode=yes`, strict checking against
a pinned `known_hosts` file, no agent forwarding and cleared forwardings. The
access account is least privileged, password-locked and is not root.

The producer is a user-level systemd service and timer, not a root unit. After
installing `age` with `scripts/install.sh --tool age`, install the producer,
list helper, shared helper and pinned public key under the deployment user's
`~/.local` directories, install both `deploy/backup/systemd/ctt-pg-dump-offsite.*`
files under `~/.config/systemd/user`, then run
`systemctl --user daemon-reload` and `systemctl --user enable --now ctt-pg-dump-offsite.timer`.
Create `~/.config/ctt-backup/SSH_HOST` containing only the access host address
and the user-owned metrics directory used by the Compose mount before
recreating `node-exporter`; set `CTT_OFFSITE_METRICS_DIR` in the host-local
Compose environment to that directory. The root pgBackRest installer
deliberately skips these user units. Neither the address nor the directory is
stored in the repository: tests use a documentation-only address, and both
scripts accept `--ssh-host` overrides for diagnostics.

Use `deploy/backup/bin/list-backups.sh` to see both layers; the runbook shows
the output shape in [Backups and restore](ops-runbook.md#backups-and-restore).

## Restoring

A restore is a drill on a scratch cluster, never on production. The target data
directory must be `/var/lib/postgresql/ctt-pgbackrest-drill-*`, the drill port
must not be a live PostgreSQL port, and the command requires `--yes`. The
restored cluster uses its own configuration: an absolute `pg_ctl` path from
`pg_config`, a scratch `postgresql.conf` with loopback-only, non-production
ports and sockets, disabled SSL/WAL archiving, and the Debian auth files from
the matching `/etc/postgresql/<major>/main`. It cannot push WAL into the
production repository.

Prefer an LSN target over a wall-clock target. A time target must be strictly
after the backup's stop time and at or before the last archived WAL record;
outside that window pgBackRest rejects it or PostgreSQL stops before reaching
it. An LSN names a real record: dump the archived segment and pick an LSN from
its output, then pass `--target-type lsn`.

```bash
sudo /usr/local/bin/ctt-pgbackrest-restore-drill \
  --pgdata /var/lib/postgresql/ctt-pgbackrest-drill-$(date -u +%Y%m%dT%H%M%SZ) \
  --target-type lsn --target '0/07000138' --yes \
  --expect-flyway 20261105120000 --expect-audit-rows 1 \
  --expect-session-rows 0 --expect-tables 19 \
  --expect-table-list /path/to/expected-tables.txt
```

To make a drill archiveable, add `--compare-counts`. The script reads
`audit_logs` and `coding_sessions` counts from the live database and from the
restored scratch cluster, computes each delta as restored minus live, and fails
when either delta is not zero. It writes a record from
`deploy/backup/templates/restore-drill-record.md.example` with a red or green
verdict, both counts, both deltas, the target and the cleanup state. Pass
`--record FILE` for the archive location; without it the default is
`.omp/acceptance/<UTC-date>/p4-3-restore-drill.md` relative to the working
directory. `--live-db`, `--restored-db` and `--record-template` override the
defaults when a host uses different database names or a local template.

```bash
sudo /usr/local/bin/ctt-pgbackrest-restore-drill \
  --pgdata /var/lib/postgresql/ctt-pgbackrest-drill-$(date -u +%Y%m%dT%H%M%SZ) \
  --target-type lsn --target '0/07000138' --yes \
  --compare-counts --record /path/to/archive/restore-drill.md
```

Keep the record outside `docs/`: it contains the scratch data directory and
other deployment-side paths. `--record` is a base name: each run writes an
append-only `<base>-<verdict>-<UTC timestamp>.md` file, with a numeric suffix
if the same second repeats. For example, `--record /path/to/archive/restore-drill.md`
writes `/path/to/archive/restore-drill-green-20261209T123456Z.md` on success.
Red and green records never overwrite each other or an earlier run, and the
script prints the final `record written to ...` path. A non-zero delta writes a
red record and exits non-zero; a zero delta writes a green record. Both paths
stop the scratch cluster and remove the temporary socket through the script's
exit trap; the restored data directory itself is left for inspection and must
be deleted by the operator after filing the record. Never treat a drill as
successful from the exit status alone if no record path was printed or the
green record shows a non-zero delta.

The expected values are optional; when supplied, a mismatch fails the drill
after the scratch cluster is stopped. The expected table-list file contains
sorted `public` table names, one per line; the script compares the restored
list with `diff -u`. The script still prints Flyway history, `audit_logs` and
`coding_sessions` counts and the public table count after the point-in-time
restore, then stops the scratch cluster. A drill that only starts the cluster
proves nothing: compare those values with the source at the chosen target
before recording it as recovered.
A passphrase lost after backups exist makes them unreadable; rotation requires
a new repository proven restorable before the old one is retired.

## Authenticated host commands

`scripts/remote-sudo.sh` reuses an already-authenticated tmux pane instead of
asking for sudo on every call. The pane owns the sudo timestamp; the helper
never stores a password. Each call gets a unique file prefix, writes stdout,
stderr and the exit status under a remote work directory, polls once per
second up to a timeout, then removes the temporary files and exits with the
remote status.

```bash
scripts/remote-sudo.sh --host <ssh-host> --pane ctt-sudo-ops:0.0 \
  --workdir /path/to/host-workdir --label <unique> \
  --timeout 180 --command 'sudo -n <command>'
```

The host and pane must already exist and the pane must hold a live sudo
timestamp; otherwise the helper reports an explicit timeout or failure. Keep
the label unique per concurrent call, and do not pass credentials in the
command text.

## Boundaries

The pgBackRest repository is on the deployment host, so it does not survive
loss of that host. The encrypted `pg_dump` copies on the access host are the
off-host layer: four weekly ciphertexts with about 28 days of lifetime before
the oldest is pruned. Dumps include audit rows and encrypted OAuth/TOTP
material, so the repository and every copy are secret-bearing. Pruning happens
only after a new copy has been verified and published, and only the offline
recovery-key holder can decrypt a copy.
