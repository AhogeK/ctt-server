#!/usr/bin/env bash
# Restore a pgBackRest backup to a scratch PostgreSQL data directory (P4.1).
#
#   ./deploy/backup/bin/restore-drill.sh --pgdata DIR --target TIME --yes
#
# This never restores over production: the target must be under
# /var/lib/postgresql/ctt-pgbackrest-drill-* and --yes is mandatory. The restored
# cluster starts on a separate port with archive_mode=off so it cannot push WAL
# into the production repository. Its data is verified before it is stopped.
set -euo pipefail

pgdata=""
target=""
confirmed=0
port=55432
pgbackrest_bin="pgbackrest"
target_type="time"
expected_flyway=""
expected_audit_rows=""
expected_session_rows=""
expected_tables=""
expected_table_list=""
while [ $# -gt 0 ]; do
  case "$1" in
    --pgdata)
      [ $# -ge 2 ] || { echo "--pgdata needs a directory" >&2; exit 2; }
      pgdata=$2
      shift 2
      ;;
    --target)
      [ $# -ge 2 ] || { echo "--target needs a recovery point" >&2; exit 2; }
      target=$2
      shift 2
      ;;
    --target-type)
      [ $# -ge 2 ] || { echo "--target-type needs time or lsn" >&2; exit 2; }
      target_type=$2
      shift 2
      ;;
    --expect-flyway)
      [ $# -ge 2 ] || { echo "--expect-flyway needs a version" >&2; exit 2; }
      expected_flyway=$2
      shift 2
      ;;
    --expect-audit-rows)
      [ $# -ge 2 ] || { echo "--expect-audit-rows needs a count" >&2; exit 2; }
      expected_audit_rows=$2
      shift 2
      ;;
    --expect-session-rows)
      [ $# -ge 2 ] || { echo "--expect-session-rows needs a count" >&2; exit 2; }
      expected_session_rows=$2
      shift 2
      ;;
    --expect-tables)
      [ $# -ge 2 ] || { echo "--expect-tables needs a count" >&2; exit 2; }
      expected_tables=$2
      shift 2
      ;;
    --expect-table-list)
      [ $# -ge 2 ] || { echo "--expect-table-list needs a file" >&2; exit 2; }
      expected_table_list=$2
      shift 2
      ;;
    --port)
      [ $# -ge 2 ] || { echo "--port needs a number" >&2; exit 2; }
      port=$2
      shift 2
      ;;
    --pgbackrest-bin)
      [ $# -ge 2 ] || { echo "--pgbackrest-bin needs a command" >&2; exit 2; }
      pgbackrest_bin=$2
      shift 2
      ;;
    --yes) confirmed=1; shift ;;
    -h|--help)
      sed -n '2,10p' "$0"
      exit 0
      ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

pg_config_bin=$(command -v pg_config || true)
if [ -z "$pg_config_bin" ]; then
  echo "pg_config is required to locate pg_ctl and psql" >&2
  exit 1
fi
pg_bindir=$("$pg_config_bin" --bindir)
pg_ctl_bin="$pg_bindir/pg_ctl"
psql_bin="$pg_bindir/psql"
for binary in "$pg_ctl_bin" "$psql_bin"; do
  [ -x "$binary" ] || { echo "missing PostgreSQL binary: $binary" >&2; exit 1; }
done
pg_major=$("$pg_config_bin" --version | sed -n 's/^PostgreSQL \([0-9][0-9]*\).*/\1/p')
[ -n "$pg_major" ] || { echo "cannot determine PostgreSQL major version" >&2; exit 1; }
pg_config_dir="/etc/postgresql/$pg_major/main"

if [ "$confirmed" -ne 1 ]; then
  echo "restore is destructive; pass --yes when you mean to write a scratch cluster" >&2
  exit 2
fi
# Production paths are refused before any command runs, even with --yes. The
# prefix check alone is not a boundary: `..` segments can leave the scratch
# namespace, so reject them and compare the canonical path before install.
case "$pgdata" in
  *..*) echo "scratch PGDATA must not contain .. segments: $pgdata" >&2; exit 2 ;;
esac
case "$pgdata" in
  /var/lib/postgresql/19/main|/var/lib/postgresql/18/main)
    echo "refusing the live PostgreSQL data directory: $pgdata" >&2
    exit 2
    ;;
  /var/lib/postgresql/ctt-pgbackrest-drill-*)
    ;;
  *)
    echo "scratch PGDATA must be /var/lib/postgresql/ctt-pgbackrest-drill-*" >&2
    exit 2
    ;;
esac
live19=$(python3 -c 'import os; print(os.path.realpath("/var/lib/postgresql/19/main"))')
live18=$(python3 -c 'import os; print(os.path.realpath("/var/lib/postgresql/18/main"))')
scratch_root=$(python3 -c 'import os; print(os.path.realpath("/var/lib/postgresql"))')
canonical=$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$pgdata")
case "$canonical" in
  "$live19"|"$live18")
    echo "the scratch path resolves to live PGDATA: $pgdata" >&2
    exit 2
    ;;
  "$scratch_root"/ctt-pgbackrest-drill-*) pgdata=$canonical ;;
  *) echo "the scratch path resolves outside its namespace: $pgdata" >&2; exit 2 ;;
esac
[ -n "$target" ] || { echo "--target is required" >&2; exit 2; }
case "$target_type" in
  time|lsn) ;;
  *) echo "--target-type must be time or lsn" >&2; exit 2 ;;
esac
case "$port" in
  5432|5433) echo "the drill port must not be a live PostgreSQL port" >&2; exit 2 ;;
  ''|*[!0-9]*) echo "the drill port must be numeric" >&2; exit 2 ;;
esac

if [ -e "$pgdata" ] && [ -n "$(ls -A "$pgdata")" ]; then
  echo "scratch PGDATA is not empty: $pgdata" >&2
  exit 2
fi
install -d -o postgres -g postgres -m 0700 "$pgdata"
socket="$(mktemp -d)"
chown postgres:postgres "$socket"
chmod 0700 "$socket"
started=0
cleanup() {
  status=$?
  trap - EXIT
  if [ "$started" -eq 1 ]; then
    runuser -u postgres -- "$pg_ctl_bin" -D "$pgdata" -m immediate -w stop >/dev/null 2>&1 || true
  fi
  rm -rf "$socket"
  exit "$status"
}
trap cleanup EXIT

echo "== restore ctt-prod to $target"
"$pgbackrest_bin" --stanza=ctt-prod \
  --pg1-path="$pgdata" --archive-mode=off --delta \
  --type="$target_type" --target="$target" --target-action=promote \
  --log-level-console=info restore


scratch_conf="$socket/postgresql.conf"
cat >"$scratch_conf" <<EOF
data_directory = '$pgdata'
hba_file = '$pg_config_dir/pg_hba.conf'
ident_file = '$pg_config_dir/pg_ident.conf'
external_pid_file = '$socket/postmaster.pid'
listen_addresses = '127.0.0.1'
port = $port
unix_socket_directories = '$socket'
ssl = off
archive_mode = off
archive_command = ''
EOF
chown postgres:postgres "$scratch_conf"
chmod 0600 "$scratch_conf"
echo "== start scratch PostgreSQL on 127.0.0.1:$port"
runuser -u postgres -- "$pg_ctl_bin" -D "$pgdata" \
  -o "-c config_file=$scratch_conf -p $port -h 127.0.0.1 -k $socket" -w start
started=1
verify_sql="$socket/verify.sql"
cat >"$verify_sql" <<'SQL'
\set ON_ERROR_STOP on
select 'flyway=' || coalesce(max(version)::text, 'none') from flyway_schema_history;
select 'audit_logs=' || count(*) from audit_logs;
select 'coding_sessions=' || count(*) from coding_sessions;
select 'tables=' || count(*) from pg_tables where schemaname = 'public';
select 'table=' || tablename from pg_tables where schemaname = 'public' order by tablename;
SQL
chmod 0644 "$verify_sql"

echo "== verify restored database"
verify_out="$socket/verify.out"
runuser -u postgres -- "$psql_bin" -h "$socket" -p "$port" -d ctt_server_prod -Atf "$verify_sql" >"$verify_out"
cat "$verify_out"

check_value() {
  local label=$1 expected=$2 key=$3
  [ -n "$expected" ] || return 0
  local actual
  actual=$(sed -n "s/^${key}=//p" "$verify_out" | head -1)
  if [ "$actual" != "$expected" ]; then
    echo "RESTORE: RED ($label expected [$expected], got [$actual])" >&2
    exit 1
  fi
}
check_value 'Flyway version' "$expected_flyway" flyway
check_value 'audit row count' "$expected_audit_rows" audit_logs
check_value 'session row count' "$expected_session_rows" coding_sessions
check_value 'table count' "$expected_tables" tables
if [ -n "$expected_table_list" ]; then
  sed -n 's/^table=//p' "$verify_out" >"$socket/actual-tables"
  if ! diff -u "$expected_table_list" "$socket/actual-tables"; then
    echo 'RESTORE: RED (public table list differs)' >&2
    exit 1
  fi
fi

runuser -u postgres -- "$pg_ctl_bin" -D "$pgdata" -m fast -w stop
started=0
echo "RESTORE: green ($target, scratch cluster stopped at $pgdata)"
