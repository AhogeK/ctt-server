#!/usr/bin/env bash
# Behavior tests for P4.3 restore-count comparison and append-only records.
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
  *verify.sql*)
    if [ "${CTT_VERIFY_FAIL:-0}" = "1" ]; then
      echo 'verification failed' >&2
      exit 3
    fi
    cat "$CTT_VERIFY_VALUES"
    ;;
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
  local drill_bin=${CTT_DRILL_BIN:-$script}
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
    "$drill_bin" \
      --pgdata "/var/lib/postgresql/ctt-pgbackrest-drill-$name" \
      --target-type lsn --target '0/07000138' --yes \
      --compare-counts --record "$record" "$@"
}

record_path() {
  printf '%s\n' "$1" | sed -n 's/^record written to //p' | tail -1
}
count_records() {
  find "$fixture" -maxdepth 1 -type f -name "$1" | wc -l | tr -d ' '
}

if [ -f "$template" ]; then
  template_text=$(cat "$template")
  fields='DATE OPERATOR TARGET_TYPE TARGET LIVE_PGDATA PGDATA PG_VERSION LIVE_AUDIT_LOGS RESTORED_AUDIT_LOGS AUDIT_DELTA LIVE_CODING_SESSIONS RESTORED_CODING_SESSIONS CODING_SESSIONS_DELTA VERDICT CLEANUP'
  for field in $fields; do
    assert_contains "template contains $field" "$template_text" "{{$field}}"
  done
else
  fail_case 'the P4.3 record template exists' 'missing file'
fi

record="$fixture/green-record.md"
output=$(run_drill green "$fixture/live-values" "$fixture/restored-values" \
  "$record" --live-db live_drill --restored-db restored_drill 2>&1)
status=$?
green_path=$(record_path "$output")
assert_eq 'equal counts produce a green drill' 0 "$status"
assert_contains 'live audit count is reported' "$output" 'live_audit_logs=7'
assert_contains 'restored audit count is reported' "$output" 'restored_audit_logs=7'
assert_contains 'audit delta is zero' "$output" 'audit_logs_delta=0'
assert_contains 'live session count is reported' "$output" 'live_coding_sessions=4'
assert_contains 'restored session count is reported' "$output" 'restored_coding_sessions=4'
assert_contains 'session delta is zero' "$output" 'coding_sessions_delta=0'
live_query=$(grep -F 'live-counts.sql' "$fixture/green.stub" | head -1)
verify_query=$(grep -F 'verify.sql' "$fixture/green.stub" | head -1)
assert_contains 'live query uses the live database name' "$live_query" '-d live_drill'
assert_not_contains 'live query does not use the restored database name' "$live_query" '-d restored_drill'
assert_contains 'verify query uses the restored database name' "$verify_query" '-d restored_drill'
assert_not_contains 'verify query does not use the live database name' "$verify_query" '-d live_drill'
assert_contains 'restore writes only to scratch PGDATA' "$(cat "$fixture/green.pgargs")" '--pg1-path='
assert_contains 'restore uses the drill directory' "$(cat "$fixture/green.pgargs")" 'ctt-pgbackrest-drill-green'
assert_not_contains 'restore never targets live PGDATA' "$(cat "$fixture/green.pgargs")" '--pg1-path=/var/lib/postgresql/19/main'
assert_contains 'restore disables WAL archiving' "$(cat "$fixture/green.pgargs")" '--archive-mode=off'
assert_contains 'restore promotes the scratch cluster' "$(cat "$fixture/green.pgargs")" '--target-action=promote'
assert_contains 'scratch cluster is stopped after a green drill' "$(cat "$fixture/green.pgctl")" '-m fast -w stop'
assert_not_contains 'green drill does not force an immediate stop' "$(cat "$fixture/green.pgctl")" '-m immediate'
socket=$(sed -n 's/.*-k \([^ ]*\).*/\1/p' "$fixture/green.pgctl" | head -1)
if [ -n "$socket" ] && [ ! -e "$socket" ]; then pass; else fail_case 'temporary socket is removed after a green drill' "still present: [$socket]"; fi
assert_contains 'the green record path carries verdict and timestamp' "$green_path" '-green-'
if [ -f "$green_path" ]; then pass; else fail_case 'the green record file is written' "missing [$green_path]"; fi
assert_eq 'one green record is written per successful drill' 1 "$(count_records 'green-record-green-*.md')"
green_text=$(cat "$green_path" 2>/dev/null || true)
assert_contains 'record has a green verdict' "$green_text" 'verdict: green'
assert_not_contains 'record has no unresolved template field' "$green_text" '{{'
assert_contains 'record names the restore target' "$green_text" 'lsn 0/07000138'
assert_contains 'record carries audit counts and delta' "$green_text" '| audit_logs | 7 | 7 | 0 |'
assert_contains 'record carries session counts and delta' "$green_text" '| coding_sessions | 4 | 4 | 0 |'
assert_contains 'record documents cleanup' "$green_text" 'scratch cluster stopped'

sed 's/^live_audit_logs=7$/live_audit_logs=8/' "$fixture/live-values" >"$fixture/live-mismatch"
output=$(run_drill mismatch "$fixture/live-mismatch" "$fixture/restored-values" "$record" 2>&1)
status=$?
red_path=$(record_path "$output")
case "$status" in
  0) fail_case 'a non-zero row delta fails the drill' 'it succeeded' ;;
  127) fail_case 'a non-zero row delta fails the drill' 'command not found' ;;
  *) pass ;;
esac
assert_contains 'non-zero delta is reported' "$output" 'audit_logs_delta=-1'
assert_contains 'the red record path carries verdict and timestamp' "$red_path" '-red-'
if [ "$red_path" != "$green_path" ]; then pass; else fail_case 'red and green records use distinct paths' "$red_path"; fi
assert_eq 'one red record is written per failed drill' 1 "$(count_records 'green-record-red-*.md')"
assert_eq 'the green record is unchanged after a red drill' "$green_text" "$(cat "$green_path" 2>/dev/null || true)"
red_text=$(cat "$red_path" 2>/dev/null || true)
assert_contains 'red record reports a red verdict' "$red_text" 'verdict: red'
assert_contains 'red record reports the negative audit delta' "$red_text" '| audit_logs | 8 | 7 | -1 |'
assert_contains 'red record states cleanup is pending' "$red_text" 'cleanup pending; see run output'
assert_not_contains 'red record does not claim a completed stop' "$red_text" 'scratch cluster stopped by cleanup trap'
assert_not_contains 'red record has no unresolved template field' "$red_text" '{{'
assert_contains 'mismatch stops the scratch cluster' "$(cat "$fixture/mismatch.pgctl")" '-m immediate -w stop'

sed 's/^coding_sessions=4$/coding_sessions=6/' "$fixture/restored-values" >"$fixture/session-mismatch"
output=$(run_drill session "$fixture/live-values" "$fixture/session-mismatch" "$fixture/session-record.md" 2>&1)
status=$?
session_red=$(record_path "$output")
case "$status" in
  0) fail_case 'a coding_sessions delta fails the drill' 'it succeeded' ;;
  127) fail_case 'a coding_sessions delta fails the drill' 'command not found' ;;
  *) pass ;;
esac
assert_contains 'positive session delta is reported' "$output" 'coding_sessions_delta=2'
assert_contains 'session mismatch writes a red record' "$(cat "$session_red" 2>/dev/null || true)" 'verdict: red'

printf 'live_audit_logs=not-a-number\nlive_coding_sessions=4\n' >"$fixture/live-invalid"
output=$(run_drill invalid "$fixture/live-invalid" "$fixture/restored-values" "$fixture/invalid-record.md" 2>&1)
status=$?
invalid_red=$(record_path "$output")
case "$status" in
  0) fail_case 'a non-numeric count fails the drill' 'it succeeded' ;;
  127) fail_case 'a non-numeric count fails the drill' 'command not found' ;;
  *) pass ;;
esac
assert_contains 'invalid count is reported' "$output" 'RESTORE: RED'
assert_contains 'invalid count writes a red record' "$(cat "$invalid_red" 2>/dev/null || true)" 'verdict: red'
assert_contains 'invalid count records unavailable deltas' "$(cat "$invalid_red" 2>/dev/null || true)" '| coding_sessions | 4 | 4 | n/a |'

CTT_VERIFY_FAIL=1
export CTT_VERIFY_FAIL
output=$(run_drill startfail "$fixture/live-values" "$fixture/restored-values" "$fixture/startfail-record.md" 2>&1)
status=$?
unset CTT_VERIFY_FAIL

startfail_red=$(record_path "$output")
case "$status" in
  0) fail_case 'a post-start failure fails the drill' 'it succeeded' ;;
  127) fail_case 'a post-start failure fails the drill' 'command not found' ;;
  *) pass ;;
esac
assert_contains 'a post-start failure writes one red record' "$(cat "$startfail_red" 2>/dev/null || true)" 'verdict: red'
assert_eq 'one red record is written for a post-start failure' 1 "$(count_records 'startfail-record-red-*.md')"
assert_contains 'the one-shot handler reports a generic reason' "$output" 'the drill failed before a verdict was reached'
assert_contains 'cleanup checks scratch cluster status' "$(cat "$fixture/startfail.pgctl")" ' status'
assert_contains 'cleanup stops a live scratch cluster after a failure' "$(cat "$fixture/startfail.pgctl")" '-m immediate -w stop'

: >"$fixture/guard.pgargs"
output=$(PATH="$bin:$pgbindir:$PATH" CTT_PG_TEST_ARGS="$fixture/guard.pgargs" \
  "$script" --pgdata /var/lib/postgresql/19/main \
  --target-type lsn --target '0/07000138' --yes 2>&1)
status=$?
assert_eq 'the live PostgreSQL data directory is refused' 2 "$status"
assert_not_contains 'no restore runs against the live data directory' "$(cat "$fixture/guard.pgargs")" 'restore'

: >"$fixture/guard.pgargs"
output=$(PATH="$bin:$pgbindir:$PATH" CTT_PG_TEST_ARGS="$fixture/guard.pgargs" \
  "$script" --pgdata /var/lib/postgresql/ctt-pgbackrest-drill-port \
  --target-type lsn --target '0/07000138' --port 05432 --yes 2>&1)
status=$?
assert_eq 'a leading-zero live port is refused' 2 "$status"
assert_not_contains 'no restore runs with a live port' "$(cat "$fixture/guard.pgargs")" 'restore'

mkdir -p "$fixture/docs" "$fixture/repo/docs"
ln -s "$fixture/docs" "$fixture/docs-link"
reject_record() {
  local label=$1 cwd=$2 target=$3
  : >"$fixture/guard.pgargs"
  local out status
  out=$(cd "$cwd" && PATH="$bin:$pgbindir:$PATH" CTT_PG_TEST_ARGS="$fixture/guard.pgargs" \
    "$script" --pgdata /var/lib/postgresql/ctt-pgbackrest-drill-recordguard \
    --target-type lsn --target '0/07000138' --yes --compare-counts \
    --record "$target" 2>&1)
  status=$?
  case "$status" in
    0) fail_case "$label" 'it succeeded' ;;
    127) fail_case "$label" 'command not found' ;;
    *) pass ;;
  esac
  assert_contains "$label: reason" "$out" 'outside a docs directory'
  assert_not_contains "$label: no restore ran" "$(cat "$fixture/guard.pgargs")" 'restore'
}
reject_record 'relative docs path is refused' "$fixture" './docs/leak.md'
reject_record 'absolute docs path is refused' "$fixture" "$fixture/repo/docs/leak.md"
reject_record 'docs symlink path is refused' "$fixture" "$fixture/docs-link/leak.md"
reject_record 'running inside docs is refused' "$fixture/docs" 'leak.md'
: >"$fixture/guard.pgargs"
output=$(cd "$fixture/docs" && PATH="$bin:$pgbindir:$PATH" CTT_PG_TEST_ARGS="$fixture/guard.pgargs" \
  "$script" --pgdata /var/lib/postgresql/ctt-pgbackrest-drill-recordguard \
  --target-type lsn --target '0/07000138' --yes --compare-counts 2>&1)
status=$?
case "$status" in
  0) fail_case 'the default record path is rejected from docs/' 'it succeeded' ;;
  127) fail_case 'the default record path is rejected from docs/' 'command not found' ;;
  *) pass ;;
esac
assert_contains 'default record path reason' "$output" 'outside a docs directory'

# The installed copy lives outside the repository, so its default template must
# be installed alongside it. Execute the installer's own template line against
# a stub install to prove both the destination and the installed default.
installer="$root/deploy/backup/install.sh"
installed="$fixture/installed"
mkdir -p "$installed/usr/local/bin"
cp "$script" "$installed/usr/local/bin/ctt-pgbackrest-restore-drill"
chmod +x "$installed/usr/local/bin/ctt-pgbackrest-restore-drill"
: >"$fixture/install-calls"
script_dir="$root/deploy/backup"
install() {
  local args=("$@")
  local count=${#args[@]} dest src
  dest=${args[count-1]}
  src=${args[count-2]}
  printf '%s\n' "$*" >>"$fixture/install-calls"
  mkdir -p "$installed$(dirname "$dest")"
  cp "$src" "$installed$dest"
}
template_line=$(grep -F 'restore-drill-record.md.example' "$installer" | grep '^install ' | head -1 || true)
[ -n "$template_line" ] && eval "$template_line"
installed_calls=$(cat "$fixture/install-calls")
assert_contains 'installer installs the record template' "$installed_calls" '/usr/local/templates/restore-drill-record.md.example'
assert_contains 'installed template uses safe mode and ownership' "$installed_calls" '-o root -g root -m 0644'
if [ -f "$installed/usr/local/templates/restore-drill-record.md.example" ]; then
  pass
else
  fail_case 'the installed record template exists' 'missing file'
fi
output=$(CTT_DRILL_BIN="$installed/usr/local/bin/ctt-pgbackrest-restore-drill" \
  run_drill installed "$fixture/live-values" "$fixture/restored-values" "$fixture/installed-record.md" 2>&1)
status=$?
installed_path=$(record_path "$output")
assert_eq 'installed drill passes with zero delta' 0 "$status"
assert_contains 'installed drill resolves the default record template' "$(cat "$installed_path" 2>/dev/null || true)" 'verdict: green'
assert_not_contains 'installed record has no unresolved template field' "$(cat "$installed_path" 2>/dev/null || true)" '{{'

printf '\n%d checks, %d failure(s)\n' "$checks" "$failures"
[ "$failures" -eq 0 ]
