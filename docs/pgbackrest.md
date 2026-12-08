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
  --workdir /home/ahogek/ctt-pgbackrest/ops --label <unique> \
  --timeout 180 --command 'sudo -n <command>'
```

The host and pane must already exist and the pane must hold a live sudo
timestamp; otherwise the helper reports an explicit timeout or failure. Keep
the label unique per concurrent call, and do not pass credentials in the
command text.

## Boundaries

The pgBackRest repository is on the deployment host, so it does not survive
loss of that host. The encrypted `pg_dump` copy to the access host (P4.2) is the
off-host layer. Backups contain audit rows and encrypted OAuth/TOTP material,
so treat the repository and any copy as secret-bearing.
