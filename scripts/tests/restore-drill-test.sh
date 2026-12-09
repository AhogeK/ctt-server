#!/usr/bin/env bash
# Behavior tests for P4.3 restore-count comparison and record rendering.
# Uses stubs for pgBackRest, PostgreSQL and install/chown; no real DB is touched.
set -uo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
script="$root/deploy/backup/bin/restore-drill.sh"
template="$root/deploy/backup/templates/restore-drill-record.md.example"
checks=0
failures=0

pass() { checks=$((checks + 1)); }
fail_case() {
  echo "FAIL: $1 — $2" >&2
  checks=$((checks + 1))
  failures=$((failures + 1))
}
assert_contains() {
  if printf '%s\n' "$2" | grep -Fq -- "$3"; then pass; else fail_case "$1" "missing [$3]"; fi
}
assert_not_contains() {
  if printf '%s\n' "$2" | grep -Fq -- "$3"; then fail_case "$1" "unexpected [$3]"; else pass; fi
}
assert_eq() {
  if [ "$2" = "$3" ]; then pass; else fail_case "$1" "expected [$2], got [$3]"; fi
}

fixture=$(mktemp -d "${TMPDIR:-/tmp}/restore-drill-test.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
bin="$fixture/bin"
pgbindir="$fixture/pgbindir"
mkdir -p "$bin" "$pgbindir"

for tool in install chown; do
  printf '#!/bin/sh\nexit 0\n' >"$bin/$tool"
  chmod +x "$bin/$tool"
done
cat >"$bin/pg_config" <<EOF
#!/bin/sh
case "\$1" in
  --version) echo 'PostgreSQL 19.0 (test)' ;;
  *) echo '$pgbindir' ;;
esac
EOF
# The drill checks that psql is executable before any stubbed runuser call.
cat >"$pgbindir/psql" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$CTT_PSQL_LOG"
exit 0
EOF
cat >"$pgbindir/pg_ctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$CTT_PGCTL_LOG"
exit 0
EOF
cat >"$bin/pgbackrest" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$CTT_PG_TEST_ARGS"
exit 0
EOF
cat >"$bin/runuser" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$CTT_STUB_LOG"
case "$*" in
  *live-counts.sql*) cat "$CTT_LIVE_VALUES" ;;
  *verify.sql*) cat "$CTT_VERIFY_VALUES" ;;
  *pg_ctl*)
    shift 3
    exec "$@"
    ;;
  *) printf 'unexpected runuser call: %s\n' "$*" >&2; exit 99 ;;
esac
EOF
chmod +x "$bin/pg_config" "$pgbindir/psql" "$pgbindir/pg_ctl" \
  "$bin/pgbackrest" "$bin/runuser"

cat >"$fixture/live-values" <<'EOF'
live_audit_logs=7
live_coding_sessions=4
EOF
cat >"$fixture/restored-values" <<'EOF'
flyway=20261105120000
audit_logs=7
coding_sessions=4
tables=19
table=audit_logs
table=coding_sessions
EOF

run_drill() {
  local name=$1 live=$2 restored=$3 record=$4
  shift 4
  : >"$fixture/$name.stub"
  : >"$fixture/$name.pgctl"
  : >"$fixture/$name.pgargs"
  : >"$fixture/$name.psql"
  PATH="$bin:$pgbindir:$PATH" \
    CTT_STUB_LOG="$fixture/$name.stub" \
    CTT_PGCTL_LOG="$fixture/$name.pgctl" \
    CTT_PG_TEST_ARGS="$fixture/$name.pgargs" \
    CTT_PSQL_LOG="$fixture/$name.psql" \
    CTT_LIVE_VALUES="$live" \
    CTT_VERIFY_VALUES="$restored" \
    "$script" \
      --pgdata "/var/lib/postgresql/ctt-pgbackrest-drill-$name" \
      --target-type lsn --target '0/07000138' --yes \
      --compare-counts --record "$record" "$@"
}

if [ -f "$template" ]; then
  template_text=$(cat "$template")
  fields=$(printf '%s\n' "$template_text" | grep -Eo '\{\{[A-Z_]+\}\}' |
    sed -e 's/^{{//' -e 's/}}$//' | sort -u)
  assert_contains 'the record template declares placeholders' "$fields" 'AUDIT_DELTA'
  while IFS= read -r field; do
    [ -n "$field" ] || continue
    assert_contains "template contains $field" "$template_text" "{{$field}}"
  done <<EOF
$fields
EOF
else
  fail_case 'the P4.3 record template exists' 'missing file'
fi

record="$fixture/green-record.md"
output=$(run_drill green "$fixture/live-values" "$fixture/restored-values" \
  "$record" --live-db live_drill --restored-db restored_drill 2>&1)
status=$?
assert_eq 'equal counts produce a green drill' 0 "$status"
assert_contains 'live audit count is reported' "$output" 'live_audit_logs=7'
assert_contains 'restored audit count is reported' "$output" 'restored_audit_logs=7'
assert_contains 'audit delta is zero' "$output" 'audit_logs_delta=0'
assert_contains 'live session count is reported' "$output" 'live_coding_sessions=4'
assert_contains 'restored session count is reported' "$output" 'restored_coding_sessions=4'
assert_contains 'session delta is zero' "$output" 'coding_sessions_delta=0'
assert_contains 'live query uses the live database name' "$(cat "$fixture/green.stub")" '-d live_drill'
assert_contains 'verify query uses the restored database name' "$(cat "$fixture/green.stub")" '-d restored_drill'
assert_contains 'restore writes only to scratch PGDATA' "$(cat "$fixture/green.pgargs")" \
  '--pg1-path='
assert_contains 'restore uses the drill directory' "$(cat "$fixture/green.pgargs")" \
  'ctt-pgbackrest-drill-green'
assert_not_contains 'restore never targets live PGDATA' "$(cat "$fixture/green.pgargs")" \
  '--pg1-path=/var/lib/postgresql/19/main'
assert_contains 'restore disables WAL archiving' "$(cat "$fixture/green.pgargs")" '--archive-mode=off'
assert_contains 'restore promotes the scratch cluster' "$(cat "$fixture/green.pgargs")" '--target-action=promote'
assert_contains 'scratch cluster is stopped after a green drill' "$(cat "$fixture/green.pgctl")" '-m fast -w stop'
assert_not_contains 'green drill does not force an immediate stop' "$(cat "$fixture/green.pgctl")" '-m immediate'
socket=$(sed -n 's/.*-k \([^ ]*\).*/\1/p' "$fixture/green.pgctl" | head -1)
if [ -n "$socket" ] && [ ! -e "$socket" ]; then
  pass
else
  fail_case 'temporary socket is removed after a green drill' "still present: [$socket]"
fi
if [ -f "$record" ]; then pass; else fail_case 'the record file is written' 'missing file'; fi
record_text=$(cat "$record" 2>/dev/null || true)
assert_contains 'record has a green verdict' "$record_text" 'verdict: green'
assert_not_contains 'record has no unresolved template field' "$record_text" '{{'
assert_contains 'record names the restore target' "$record_text" 'lsn 0/07000138'
assert_contains 'record carries audit counts and delta' "$record_text" '| audit_logs | 7 | 7 | 0 |'
assert_contains 'record carries session counts and delta' "$record_text" '| coding_sessions | 4 | 4 | 0 |'
assert_contains 'record documents cleanup' "$record_text" 'scratch cluster stopped'

sed 's/^live_audit_logs=7$/live_audit_logs=8/' "$fixture/live-values" >"$fixture/live-mismatch"
bad_record="$fixture/bad-record.md"
output=$(run_drill mismatch "$fixture/live-mismatch" "$fixture/restored-values" "$bad_record" 2>&1)
status=$?
case "$status" in
  0) fail_case 'a non-zero row delta fails the drill' 'it succeeded' ;;
  127) fail_case 'a non-zero row delta fails the drill' 'command not found' ;;
  *) pass ;;
esac
assert_contains 'non-zero delta is reported' "$output" 'audit_logs_delta=-1'
bad_record_text=$(cat "$bad_record" 2>/dev/null || true)
assert_contains 'failed drill writes a red record' "$bad_record_text" 'verdict: red'
assert_not_contains 'failed drill does not write a green record' "$bad_record_text" 'verdict: green'
assert_contains 'red record reports the negative audit delta' "$bad_record_text" '| audit_logs | 8 | 7 | -1 |'
assert_not_contains 'red record has no unresolved template field' "$bad_record_text" '{{'
assert_contains 'mismatch stops the scratch cluster' "$(cat "$fixture/mismatch.pgctl")" '-m immediate -w stop'

sed 's/^coding_sessions=4$/coding_sessions=6/' "$fixture/restored-values" >"$fixture/session-mismatch"
session_record="$fixture/session-record.md"
output=$(run_drill session "$fixture/live-values" "$fixture/session-mismatch" "$session_record" 2>&1)
status=$?
case "$status" in
  0) fail_case 'a coding_sessions delta fails the drill' 'it succeeded' ;;
  127) fail_case 'a coding_sessions delta fails the drill' 'command not found' ;;
  *) pass ;;
esac
assert_contains 'positive session delta is reported' "$output" 'coding_sessions_delta=2'
assert_contains 'session mismatch writes a red record' "$(cat "$session_record" 2>/dev/null || true)" 'verdict: red'

printf 'live_audit_logs=not-a-number\nlive_coding_sessions=4\n' >"$fixture/live-invalid"
invalid_record="$fixture/invalid-record.md"
output=$(run_drill invalid "$fixture/live-invalid" "$fixture/restored-values" "$invalid_record" 2>&1)
status=$?
case "$status" in
  0) fail_case 'a non-numeric count fails the drill' 'it succeeded' ;;
  127) fail_case 'a non-numeric count fails the drill' 'command not found' ;;
  *) pass ;;
esac
assert_contains 'invalid count is reported' "$output" 'RESTORE: RED'
assert_contains 'invalid count writes a red record' "$(cat "$invalid_record" 2>/dev/null || true)" 'verdict: red'

: >"$fixture/guard.pgargs"
output=$(PATH="$bin:$pgbindir:$PATH" CTT_PG_TEST_ARGS="$fixture/guard.pgargs" \
  "$script" --pgdata /var/lib/postgresql/19/main \
  --target-type lsn --target '0/07000138' --yes 2>&1)
status=$?
assert_eq 'the live PostgreSQL data directory is refused' 2 "$status"
assert_not_contains 'no restore runs against the live data directory' "$(cat "$fixture/guard.pgargs")" 'restore'

printf '\n%d checks, %d failure(s)\n' "$checks" "$failures"
[ "$failures" -eq 0 ]
