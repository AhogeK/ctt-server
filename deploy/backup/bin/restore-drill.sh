#!/usr/bin/env bash
# Restore a pgBackRest backup to a scratch PostgreSQL data directory (P4.1/P4.3).
#
#   ./deploy/backup/bin/restore-drill.sh --pgdata DIR --target TIME --yes
#   ./deploy/backup/bin/restore-drill.sh --pgdata DIR --target LSN --yes \
#     --compare-counts --record FILE
#
# This never restores over production: the target must be under
# /var/lib/postgresql/ctt-pgbackrest-drill-* and --yes is mandatory. The restored
# cluster starts on a separate port with archive_mode=off so it cannot push WAL
# into the production repository. With --compare-counts it also queries live and
# restored row counts for audit_logs and coding_sessions, requires zero delta,
# and writes an append-only red or green record from the template.
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

pgdata=""
live_audit_logs=""
restored_audit_logs=""
audit_logs_delta="n/a"
live_coding_sessions=""
restored_coding_sessions=""
coding_sessions_delta="n/a"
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
compare_counts=0
record=""
record_template=""
live_db="ctt_server_prod"
restored_db="ctt_server_prod"
record_state=""
record_output=""
started=0
socket=""
sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }

# Records are append-only: the requested path is a base name, and each verdict
# gets its own UTC-stamped file. A temp file in the same directory is moved into
# place without clobbering an existing record.
render_record() {
  local verdict=$1 cleanup=$2 base=${3:-$record}
  [ -n "$base" ] || return 0
  local stamp dir stem output tmp attempt=0
  local date_value operator_value live_pgdata
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  date_value=$(sed_escape "$(date -u +%Y-%m-%dT%H:%M:%SZ)")
  operator_value=$(sed_escape 'automated restore drill')
  live_pgdata=$(sed_escape "/var/lib/postgresql/$pg_major/main")
  dir=$(dirname "$base")
  stem=$(basename "$base")
  stem=${stem%.md}
  mkdir -p "$dir"
  while :; do
    output="$dir/$stem-$verdict-$stamp.md"
    if [ "$attempt" -gt 0 ]; then
      output="$dir/$stem-$verdict-$stamp-$attempt.md"
    fi
    [ -e "$output" ] || break
    attempt=$((attempt + 1))
  done
  tmp=$(mktemp "$dir/.${stem}-${verdict}.tmp.XXXXXX")
  sed \
    -e "s|{{DATE}}|$date_value|g" \
    -e "s|{{OPERATOR}}|$operator_value|g" \
    -e "s|{{TARGET_TYPE}}|$(sed_escape "$target_type")|g" \
    -e "s|{{TARGET}}|$(sed_escape "$target")|g" \
    -e "s|{{LIVE_PGDATA}}|$live_pgdata|g" \
    -e "s|{{PGDATA}}|$(sed_escape "$pgdata")|g" \
    -e "s|{{PG_VERSION}}|$(sed_escape "$pg_major")|g" \
    -e "s|{{LIVE_AUDIT_LOGS}}|$(sed_escape "$live_audit_logs")|g" \
    -e "s|{{RESTORED_AUDIT_LOGS}}|$(sed_escape "$restored_audit_logs")|g" \
    -e "s|{{AUDIT_DELTA}}|$(sed_escape "$audit_logs_delta")|g" \
    -e "s|{{LIVE_CODING_SESSIONS}}|$(sed_escape "$live_coding_sessions")|g" \
    -e "s|{{RESTORED_CODING_SESSIONS}}|$(sed_escape "$restored_coding_sessions")|g" \
    -e "s|{{CODING_SESSIONS_DELTA}}|$(sed_escape "$coding_sessions_delta")|g" \
    -e "s|{{VERDICT}}|$(sed_escape "$verdict")|g" \
    -e "s|{{CLEANUP}}|$(sed_escape "$cleanup")|g" \
    "$record_template" >"$tmp"
  if ! mv -n "$tmp" "$output" || [ -e "$tmp" ]; then
    rm -f "$tmp"
    echo "RESTORE: record could not be published: $output" >&2
    return 1
  fi
  record_state=$verdict
  record_output=$output
  echo "record written to $output"
}

red() {
  local reason=$1
  if [ "$record_state" != "red" ]; then
    render_record red 'scratch cluster stopped by cleanup trap' || true
  fi
  printf 'RESTORE: RED (%s)\n' "$reason" >&2
  exit 1
}

require_count() {
  local label=$1 value=$2
  case "$value" in
    ''|*[!0-9]*) red "$label is missing or not numeric: [$value]" ;;
  esac
}

# A record inside any docs directory is never acceptable, whether the path is
# relative, absolute, reached through ./, from inside docs/, or through a link.
reject_record_path() {
  local candidate=$1 lexical resolved
  lexical=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$candidate")
  resolved=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$candidate")
  case "$lexical" in
    */docs|*/docs/*)
      echo "the drill record must stay outside a docs directory: $candidate" >&2
      exit 2
      ;;
  esac
  case "$resolved" in
    */docs|*/docs/*)
      echo "the drill record must stay outside a docs directory: $candidate" >&2
      exit 2
      ;;
  esac
}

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
    --compare-counts) compare_counts=1; shift ;;
    --record)
      [ $# -ge 2 ] || { echo "--record needs a file" >&2; exit 2; }
      record=$2
      shift 2
      ;;
    --record-template)
      [ $# -ge 2 ] || { echo "--record-template needs a file" >&2; exit 2; }
      record_template=$2
      shift 2
      ;;
    --live-db)
      [ $# -ge 2 ] || { echo "--live-db needs a database name" >&2; exit 2; }
      live_db=$2
      shift 2
      ;;
    --restored-db)
      [ $# -ge 2 ] || { echo "--restored-db needs a database name" >&2; exit 2; }
      restored_db=$2
      shift 2
      ;;
    --yes) confirmed=1; shift ;;
    -h|--help)
      cat <<'USAGE'
Usage: restore-drill.sh --pgdata DIR --target POINT [--target-type time|lsn] --yes
       [--compare-counts] [--record FILE] [--record-template FILE]
       [--live-db NAME] [--restored-db NAME] [--port PORT]
       [--expect-flyway VERSION] [--expect-audit-rows N]
       [--expect-session-rows N] [--expect-tables N] [--expect-table-list FILE]
       [--pgbackrest-bin COMMAND]

The scratch PGDATA must be /var/lib/postgresql/ctt-pgbackrest-drill-* and must
resolve inside that namespace. --compare-counts requires restored minus live
row counts for audit_logs and coding_sessions to be zero. Each drill writes an
append-only, verdict- and timestamp-stamped record derived from --record; the
scratch cluster and its socket are removed on every exit path.
USAGE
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
  ''|*[!0-9]*) echo "the drill port must be numeric" >&2; exit 2 ;;
esac
port=$((10#$port))
case "$port" in
  5432|5433) echo "the drill port must not be a live PostgreSQL port" >&2; exit 2 ;;
esac
if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
  echo "the drill port must be between 1 and 65535" >&2
  exit 2
fi
if [ "$compare_counts" -eq 1 ]; then
  [ -n "$record" ] || record=".omp/acceptance/$(date -u +%Y-%m-%d)/p4-3-restore-drill.md"
  reject_record_path "$record"
  [ -n "$record_template" ] || record_template="$script_dir/../templates/restore-drill-record.md.example"
  [ -f "$record_template" ] || { echo "the record template is missing: $record_template" >&2; exit 2; }
fi

if [ -e "$pgdata" ] && [ -n "$(ls -A "$pgdata")" ]; then
  echo "scratch PGDATA is not empty: $pgdata" >&2
  exit 2
fi
install -d -o postgres -g postgres -m 0700 "$pgdata"
socket="$(mktemp -d)"
chown postgres:postgres "$socket"
chmod 0700 "$socket"

on_exit() {
  local status=$1
  trap - EXIT ERR
  if [ "$status" -ne 0 ] && [ "$compare_counts" -eq 1 ] &&
     [ -z "$record_state" ] && [ -n "$record" ]; then
    if render_record red 'the drill failed before a verdict was reached'; then
      printf 'RESTORE: RED (the drill failed before a verdict was reached)\n' >&2
    fi
  fi
  if [ "$started" -eq 1 ]; then
    if runuser -u postgres -- "$pg_ctl_bin" -D "$pgdata" status >/dev/null 2>&1; then
      if ! runuser -u postgres -- "$pg_ctl_bin" -D "$pgdata" -m immediate -w stop >/dev/null 2>&1; then
        echo 'RESTORE: cleanup could not stop the scratch cluster' >&2
        status=1
      fi
    fi
  fi
  rm -rf "$socket"
  exit "$status"
}
trap 'on_exit $?' EXIT
trap 'exit $?' ERR

if [ "$compare_counts" -eq 1 ]; then
  live_sql="$socket/live-counts.sql"
  cat >"$live_sql" <<'SQL'
\set ON_ERROR_STOP on
select 'live_audit_logs=' || count(*) from audit_logs;
select 'live_coding_sessions=' || count(*) from coding_sessions;
SQL
  chmod 0644 "$live_sql"
  echo "== query live row counts from $live_db"
  live_out="$socket/live.out"
  runuser -u postgres -- "$psql_bin" -d "$live_db" -Atf "$live_sql" >"$live_out"
fi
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
started=1
runuser -u postgres -- "$pg_ctl_bin" -D "$pgdata" \
  -o "-c config_file=$scratch_conf -p $port -h 127.0.0.1 -k $socket" -w start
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
runuser -u postgres -- "$psql_bin" -h "$socket" -p "$port" -d "$restored_db" -Atf "$verify_sql" >"$verify_out"
cat "$verify_out"

if [ "$compare_counts" -eq 1 ]; then
  live_audit_logs=$(sed -n 's/^live_audit_logs=//p' "$live_out" | head -1)
  restored_audit_logs=$(sed -n 's/^audit_logs=//p' "$verify_out" | head -1)
  live_coding_sessions=$(sed -n 's/^live_coding_sessions=//p' "$live_out" | head -1)
  restored_coding_sessions=$(sed -n 's/^coding_sessions=//p' "$verify_out" | head -1)
  require_count 'live audit_logs count' "$live_audit_logs"
  require_count 'restored audit_logs count' "$restored_audit_logs"
  require_count 'live coding_sessions count' "$live_coding_sessions"
  require_count 'restored coding_sessions count' "$restored_coding_sessions"
  audit_logs_delta=$((restored_audit_logs - live_audit_logs))
  coding_sessions_delta=$((restored_coding_sessions - live_coding_sessions))
  echo "live_audit_logs=$live_audit_logs"
  echo "restored_audit_logs=$restored_audit_logs"
  echo "audit_logs_delta=$audit_logs_delta"
  echo "live_coding_sessions=$live_coding_sessions"
  echo "restored_coding_sessions=$restored_coding_sessions"
  echo "coding_sessions_delta=$coding_sessions_delta"
  if [ "$audit_logs_delta" -ne 0 ] || [ "$coding_sessions_delta" -ne 0 ]; then
    red "audit_logs_delta=$audit_logs_delta, coding_sessions_delta=$coding_sessions_delta"
  fi
fi
check_value() {
  local label=$1 expected=$2 key=$3
  [ -n "$expected" ] || return 0
  local actual
  actual=$(sed -n "s/^${key}=//p" "$verify_out" | head -1)
  if [ "$actual" != "$expected" ]; then
    red "$label expected [$expected], got [$actual]"
  fi
}
check_value 'Flyway version' "$expected_flyway" flyway
check_value 'audit row count' "$expected_audit_rows" audit_logs
check_value 'session row count' "$expected_session_rows" coding_sessions
check_value 'table count' "$expected_tables" tables
if [ -n "$expected_table_list" ]; then
  sed -n 's/^table=//p' "$verify_out" >"$socket/actual-tables"
  if ! diff -u "$expected_table_list" "$socket/actual-tables"; then
    red 'public table list differs'
  fi
fi

runuser -u postgres -- "$pg_ctl_bin" -D "$pgdata" -m fast -w stop
started=0
echo "RESTORE: green ($target, scratch cluster stopped at $pgdata)"
render_record green 'scratch cluster stopped'
