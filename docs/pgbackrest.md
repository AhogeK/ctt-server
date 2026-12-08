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
archives WAL through `/usr/local/bin/command_rotate`, which `exec`s `pgbackrest
archive-push` and preserves its exit status. `archive_timeout=60` bounds the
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
integrity but is not a restore. The check service publishes three textfile
metrics through node_exporter:

- `ctt_pgbackrest_status` — `0` when the last check failed, including failures
  that a later `pgbackrest info` would no longer show;
- `ctt_pgbackrest_full_backup_age_seconds` — age of the newest successful full;
- `ctt_pgbackrest_last_backup_timestamp_seconds` — newest backup of any type.

`PgBackRestFullStale` warns after eight days and `PgBackRestCheckFailing` pages
after ten minutes. Both use `stanza="ctt-prod"`; changing the stanza name means
changing the rules, tests and dashboard queries together.

## Restoring

A restore is a drill on a scratch cluster, never on production. The target data
directory must be `/var/lib/postgresql/ctt-pgbackrest-drill-*`, the drill port
must not be a live PostgreSQL port, and the command requires `--yes`. The
restored cluster starts with `archive_mode=off` so it cannot push WAL into the
production repository.

```bash
sudo /usr/local/bin/ctt-pgbackrest-restore-drill \
  --pgdata /var/lib/postgresql/ctt-pgbackrest-drill-$(date -u +%Y%m%dT%H%M%SZ) \
  --target '2026-12-08 04:00:00+08' --yes
```

The script prints Flyway history, `audit_logs` and `coding_sessions` counts and
the public table count after the point-in-time restore, then stops the scratch
cluster. A drill that only starts the cluster proves nothing: compare those
values with the source at the chosen target before recording it as recovered.
A passphrase lost after backups exist makes them unreadable; rotation requires
a new repository proven restorable before the old one is retired.

## Boundaries

The pgBackRest repository is on the deployment host, so it does not survive
loss of that host. The encrypted `pg_dump` copy to the access host (P4.2) is the
off-host layer. Backups contain audit rows and encrypted OAuth/TOTP material,
so treat the repository and any copy as secret-bearing.
