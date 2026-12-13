#!/usr/bin/env bash
# Behaviour tests for the pgBackRest host scripts (P4.1). No network and no
# PostgreSQL server: the pgbackrest binary is a stub that records its argv so
# the tests assert what PostgreSQL would actually invoke.
set -uo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
failures=0
checks=0

pass() { checks=$((checks + 1)); }
fail_case() {
  failures=$((failures + 1))
  printf 'FAIL: %s — %s\n' "$1" "$2" >&2
}
assert_eq() {
  if [ "$2" = "$3" ]; then pass; else fail_case "$1" "expected [$2], got [$3]"; fi
}
assert_fails() {
  local label=$1
  shift
  set +e
  "$@" >/dev/null 2>&1
  local status=$?
  set -e
  case "$status" in
    0) fail_case "$label" 'the command succeeded' ;;
    127) fail_case "$label" 'the command was not found (127)' ;;
    *) pass ;;
  esac
}

fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT

# --- config rendering ------------------------------------------------------

# shellcheck source=scripts/lib/pgbackrest.sh
if [ -f "$root/scripts/lib/pgbackrest.sh" ]; then
  . "$root/scripts/lib/pgbackrest.sh"
fi

template="$root/deploy/backup/templates/pgbackrest.conf.example"
if [ -f "$template" ]; then
  rendered=$(pgbackrest_render_config "$template" /var/lib/postgresql/19/main 2>/dev/null || true)
  case "$rendered" in
    *'pg1-path=/var/lib/postgresql/19/main'*) pass ;;
    *) fail_case 'the config renderer substitutes the real PGDATA' "$rendered" ;;
  esac
  case "$rendered" in
    *'<PGDATA>'*) fail_case 'the rendered config has no placeholder left' "$rendered" ;;
    *) pass ;;
  esac
else
  fail_case 'the non-secret pgBackRest config template exists' 'missing file'
fi

if command -v pgbackrest_render_cipher_config >/dev/null 2>&1; then
  cipher=$(printf 'aB3+/secret=\n' | pgbackrest_render_cipher_config 2>/dev/null || true)
  assert_eq 'cipher include has one section' '[global]' "$(printf '%s\n' "$cipher" | sed -n 1p)"
  assert_eq 'cipher include names the pgBackRest option' \
    'repo1-cipher-pass=aB3+/secret=' \
    "$(printf '%s\n' "$cipher" | sed -n 2p)"
else
  fail_case 'the cipher include renderer exists' 'missing function'
fi

# --- archive wrapper -------------------------------------------------------

# pgBackRest refuses an archive_command that does not contain the literal
# "pgbackrest", even when the command is a correct wrapper. The installed name
# is part of the contract, not cosmetics.
if [ -x "$root/deploy/backup/bin/pgbackrest-archive-push" ]; then
  pass
else
  fail_case 'archive wrapper is named pgbackrest-archive-push' 'missing executable'
fi
if command -v pgbackrest_render_postgres_config >/dev/null 2>&1; then
  postgres_config=$(pgbackrest_render_postgres_config)
  assert_eq 'installed archive_command contains pgbackrest' \
    "archive_command = '/usr/local/bin/pgbackrest-archive-push %p'" \
    "$(printf '%s\n' "$postgres_config" | grep '^archive_command')"
else
  fail_case 'the PostgreSQL archive config renderer exists' 'missing function'
fi

mkdir -p "$fixture/bin"
cat >"$fixture/bin/pgbackrest" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" >"$PG_TEST_ARGS"
exit "${PG_TEST_EXIT:-0}"
EOF
chmod +x "$fixture/bin/pgbackrest"

if [ -x "$root/deploy/backup/bin/pgbackrest-archive-push" ]; then
  PATH="$fixture/bin:$PATH" PG_TEST_ARGS="$fixture/args" \
    "$root/deploy/backup/bin/pgbackrest-archive-push" /wal/segment >/dev/null 2>&1 || true
  expected=$(printf '%s\n' '--stanza=ctt-prod' archive-push /wal/segment)
  actual=$(cat "$fixture/args" 2>/dev/null || true)
  assert_eq 'archive wrapper calls pgBackRest archive-push with the stanza' "$expected" "$actual"

  set +e
  PATH="$fixture/bin:$PATH" PG_TEST_EXIT=7 PG_TEST_ARGS="$fixture/args-fail" \
    "$root/deploy/backup/bin/pgbackrest-archive-push" /wal/segment >/dev/null 2>&1
  status=$?
  set -e
  assert_eq 'archive wrapper preserves a failed archive exit code' 7 "$status"
else
  fail_case 'the archive wrapper is executable' 'missing file'
fi

# --- backup flow -----------------------------------------------------------
cat >"$fixture/bin/metrics-stub" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >"$METRICS_ARGS"
exit 0
EOF
chmod +x "$fixture/bin/metrics-stub"

cat >"$fixture/bin/pgbackrest-flow" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$PG_TEST_LOG"
case "$*" in
  *' verify '*) exit "${PG_TEST_VERIFY_EXIT:-0}" ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$fixture/bin/pgbackrest-flow"

if [ -x "$root/deploy/backup/bin/backup.sh" ]; then
  : >"$fixture/backup-metrics"
  PATH="$fixture/bin:$PATH" PG_TEST_LOG="$fixture/flow" \
    METRICS_ARGS="$fixture/backup-metrics" \
    "$root/deploy/backup/bin/backup.sh" --type full --pgbackrest-bin pgbackrest-flow \
    --metrics-bin metrics-stub >/dev/null 2>&1 || true
  flow=$(cat "$fixture/flow" 2>/dev/null || true)
  case "$flow" in
    *'backup'*'verify'*'expire'*) pass ;;
    *) fail_case 'a successful full runs backup, verify, then expire' "$flow" ;;
  esac
  if grep -F -- '--verify-status 1' "$fixture/backup-metrics" >/dev/null; then
    pass
  else
    fail_case 'a successful backup publishes verify status 1' "$(cat "$fixture/backup-metrics")"
  fi

  : >"$fixture/flow-fail"
  : >"$fixture/backup-metrics-fail"
  set +e
  PATH="$fixture/bin:$PATH" PG_TEST_LOG="$fixture/flow-fail" PG_TEST_VERIFY_EXIT=3 \
    METRICS_ARGS="$fixture/backup-metrics-fail" \
    "$root/deploy/backup/bin/backup.sh" --type full --pgbackrest-bin pgbackrest-flow \
    --metrics-bin metrics-stub >/dev/null 2>&1
  status=$?
  set -e
  assert_eq 'a failed verify makes the backup flow fail' 1 "$status"
  if grep -q expire "$fixture/flow-fail"; then
    fail_case 'a failed verify never expires old backups' 'expire ran'
  else
    pass
  fi
  if grep -F -- '--verify-status 0' "$fixture/backup-metrics-fail" >/dev/null; then
    pass
  else
    fail_case 'a failed backup publishes verify status 0' "$(cat "$fixture/backup-metrics-fail")"
  fi
else
  fail_case 'the backup flow script is executable' 'missing file'
fi

# --- restore guard ---------------------------------------------------------

if [ -x "$root/deploy/backup/bin/restore-drill.sh" ]; then
  assert_fails 'restore refuses the live PostgreSQL data directory' \
    "$root/deploy/backup/bin/restore-drill.sh" --pgdata /var/lib/postgresql/19/main --target '2026-12-08 12:00:00+08' --yes
  assert_fails 'restore refuses a scratch path without the drill prefix' \
    "$root/deploy/backup/bin/restore-drill.sh" --pgdata /tmp/not-a-drill --target '2026-12-08 12:00:00+08' --yes
else
  fail_case 'the restore drill script is executable' 'missing file'
fi

# --- metrics ---------------------------------------------------------------

cat >"$fixture/info.json" <<'EOF'
[
  {
    "name": "ctt-prod",
    "status": { "code": 0, "message": "ok" },
    "backup": [
      { "type": "full", "timestamp": { "start": 1765123180, "stop": 1765123200 } },
      { "type": "diff", "timestamp": { "start": 1765209580, "stop": 1765209600 } }
    ]
  }
]
EOF
cat >"$fixture/bin/pgbackrest-info" <<EOF
#!/bin/sh
cat '$fixture/info.json'
EOF
chmod +x "$fixture/bin/pgbackrest-info"

if [ -x "$root/deploy/backup/bin/metrics.sh" ]; then
  PATH="$fixture/bin:$PATH" "$root/deploy/backup/bin/metrics.sh" \
    --textfile-dir "$fixture/textfile" --pgbackrest-bin pgbackrest-info \
    --now 1765305600 >/dev/null 2>&1 || true
  metrics=$(cat "$fixture/textfile/pgbackrest.prom" 2>/dev/null || true)
  case "$metrics" in
    *'ctt_pgbackrest_status'*) pass ;;
    *) fail_case 'metrics contain stanza status' "$metrics" ;;
  esac
  case "$metrics" in
    *'ctt_pgbackrest_full_backup_age_seconds{stanza="ctt-prod"} 182400'*) pass ;;
    *) fail_case 'full backup age uses the JSON stop timestamp' "$metrics" ;;
  esac
  case "$metrics" in
    *'ctt_pgbackrest_last_backup_timestamp_seconds{stanza="ctt-prod"} 1765209600'*) pass ;;
    *) fail_case 'last backup timestamp uses the JSON stop timestamp' "$metrics" ;;
  esac
  PATH="$fixture/bin:$PATH" "$root/deploy/backup/bin/metrics.sh" \
    --textfile-dir "$fixture/textfile" --pgbackrest-bin pgbackrest-info \
    --verify-status 0 --now 1765305600 >/dev/null 2>&1 || true
  verify_metrics=$(cat "$fixture/textfile/pgbackrest.prom" 2>/dev/null || true)
  case "$verify_metrics" in
    *'ctt_pgbackrest_verify_status{stanza="ctt-prod"} 0'*) pass ;;
    *) fail_case 'a failed verify publishes status 0' "$verify_metrics" ;;
  esac
else
  fail_case 'the metrics script is executable' 'missing file'
fi

# --- check failure propagation --------------------------------------------

cat >"$fixture/bin/pgbackrest-check-fail" <<'EOF'
#!/bin/sh
exit 4
EOF
cat >"$fixture/bin/metrics-stub" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >"$METRICS_ARGS"
EOF
chmod +x "$fixture/bin/pgbackrest-check-fail" "$fixture/bin/metrics-stub"

if [ -x "$root/deploy/backup/bin/check.sh" ]; then
  set +e
  PATH="$fixture/bin:$PATH" METRICS_ARGS="$fixture/metrics-args" \
    "$root/deploy/backup/bin/check.sh" \
    --pgbackrest-bin pgbackrest-check-fail --metrics-bin metrics-stub \
    >/dev/null 2>&1
  status=$?
  set -e
  assert_eq 'a failed check makes the wrapper fail' 1 "$status"
  args=$(cat "$fixture/metrics-args" 2>/dev/null || true)
  case "$args" in
    *'--status 0'*) pass ;;
    *) fail_case 'a failed check publishes status 0' "$args" ;;
  esac
else
  fail_case 'the check wrapper is executable' 'missing file'
fi

# --- cipher renderer -------------------------------------------------------

cat >"$fixture/bin/sops" <<'EOF'
#!/bin/sh
printf '%s\n' 'aB3+/secret='
EOF
chmod +x "$fixture/bin/sops"
mkdir -p "$fixture/tmp"
printf 'test-only age identity placeholder\n' >"$fixture/age-key.txt"

if [ -x "$root/deploy/secrets/pgbackrest-cipher.sh" ]; then
  rendered_out=$(PATH="$fixture/bin:$PATH" TMPDIR="$fixture/tmp" \
    SOPS_AGE_KEY_FILE="$fixture/age-key.txt" \
    "$root/deploy/secrets/pgbackrest-cipher.sh" 2>&1 || true)
  staged=$(printf '%s\n' "$rendered_out" | sed -n 's/^staged at //p' | awk '{print $1}')
  if [ -n "$staged" ] && [ -f "$staged" ]; then
    assert_eq 'cipher renderer writes the passphrase section' '[global]' "$(sed -n 1p "$staged")"
    assert_eq 'cipher renderer writes the pgBackRest option' \
      'repo1-cipher-pass=aB3+/secret=' "$(sed -n 2p "$staged")"
    mode=$(stat -c '%a' "$staged" 2>/dev/null || stat -f '%Lp' "$staged")
    assert_eq 'cipher staging is mode 600' 600 "$mode"
  else
    fail_case 'cipher renderer stages a 600 file when not root' "$rendered_out"
  fi
else
  fail_case 'the cipher renderer is executable' 'missing file'
fi

# --- installed layout ------------------------------------------------------

# The host installer copies scripts to /usr/local/bin. A script that only works
# from its source directory would fail at 02:00 under systemd, so run copies
# from a different directory with no repository tree nearby.
installed_dir="$fixture/installed"
mkdir -p "$installed_dir"
cp "$root/deploy/backup/bin/backup.sh" "$installed_dir/ctt-pgbackrest-backup"
cp "$root/deploy/backup/bin/check.sh" "$installed_dir/ctt-pgbackrest-check"
cp "$root/deploy/backup/bin/metrics.sh" "$installed_dir/ctt-pgbackrest-metrics"
chmod +x "$installed_dir"/*

cat >"$installed_dir/pgbackrest" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$PG_TEST_LOG"
case "$*" in
  *' info '*) cat "$PG_TEST_INFO" ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$installed_dir/pgbackrest"
cp "$fixture/info.json" "$fixture/installed-info.json"

: >"$fixture/installed-flow"
: >"$fixture/installed-backup-metrics"
PATH="$installed_dir:$PATH" PG_TEST_LOG="$fixture/installed-flow" \
  METRICS_ARGS="$fixture/installed-backup-metrics" \
  "$installed_dir/ctt-pgbackrest-backup" --type full --metrics-bin "$fixture/bin/metrics-stub" >/dev/null 2>&1 || true
flow=$(cat "$fixture/installed-flow" 2>/dev/null || true)
case "$flow" in
  *'backup'*'verify'*'expire'*) pass ;;
  *) fail_case 'the installed backup script runs outside the repository' "$flow" ;;
esac
: >"$fixture/installed-metrics"
PATH="$installed_dir:$PATH" PG_TEST_INFO="$fixture/installed-info.json" \
  METRICS_ARGS="$fixture/installed-metrics" \
  "$installed_dir/ctt-pgbackrest-check" >/dev/null 2>&1 || true
expected_metrics="$fixture/textfile/pgbackrest.prom"
if [ -f "$expected_metrics" ]; then
  pass
else
  fail_case 'the installed check script finds the installed metrics binary' 'no metric file'
fi

# --- review regressions ----------------------------------------------------

# A failed `pgbackrest info` must not leave the last green sample in place.
cat >"$fixture/bin/pgbackrest-info-fail" <<'EOF'
#!/bin/sh
echo 'repository unreadable' >&2
exit 1
EOF
chmod +x "$fixture/bin/pgbackrest-info-fail"
PATH="$fixture/bin:$PATH" "$root/deploy/backup/bin/metrics.sh" \
  --textfile-dir "$fixture/textfile-fail" --pgbackrest-bin pgbackrest-info-fail \
  >/dev/null 2>&1 || true
fail_metrics=$(cat "$fixture/textfile-fail/pgbackrest.prom" 2>/dev/null || true)
case "$fail_metrics" in
  *'ctt_pgbackrest_status{stanza="ctt-prod"} 0'*) pass ;;
  *) fail_case 'an unreadable repository publishes status 0' "$fail_metrics" ;;
esac
case "$fail_metrics" in
  *'ctt_pgbackrest_full_backup_age_seconds{stanza="ctt-prod"} +Inf'*) pass ;;
  *) fail_case 'an unreadable repository publishes an infinite full age' "$fail_metrics" ;;
esac

# No full backup at all must be stale, not a harmless -1.
cat >"$fixture/no-full.json" <<'EOF'
[{"name":"ctt-prod","status":{"code":0,"message":"ok"},"backup":[]}]
EOF
cat >"$fixture/bin/pgbackrest-info-empty" <<EOF
#!/bin/sh
cat '$fixture/no-full.json'
EOF
chmod +x "$fixture/bin/pgbackrest-info-empty"
PATH="$fixture/bin:$PATH" "$root/deploy/backup/bin/metrics.sh" \
  --textfile-dir "$fixture/textfile-empty" --pgbackrest-bin pgbackrest-info-empty \
  >/dev/null 2>&1 || true
empty_metrics=$(cat "$fixture/textfile-empty/pgbackrest.prom" 2>/dev/null || true)
case "$empty_metrics" in
  *'ctt_pgbackrest_full_backup_age_seconds{stanza="ctt-prod"} +Inf'*) pass ;;
  *) fail_case 'a stanza with no full backup publishes an infinite age' "$empty_metrics" ;;
esac

# A failed verification must still stop the scratch cluster.
stub_dir="$fixture/stubs"
early_bindir="$fixture/early-bindir"
mkdir -p "$stub_dir" "$early_bindir"
for tool in install chown; do
  printf '#!/bin/sh\nexit 0\n' >"$stub_dir/$tool"
  chmod +x "$stub_dir/$tool"
done
cat >"$stub_dir/pg_config" <<EOF
#!/bin/sh
case "\$1" in
  --version) echo 'PostgreSQL 19.0 (test)' ;;
  *) echo '$early_bindir' ;;
esac
EOF
for tool in pg_ctl psql; do
  printf '#!/bin/sh\nexit 0\n' >"$early_bindir/$tool"
  chmod +x "$early_bindir/$tool"
done
cat >"$stub_dir/pgbackrest" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$stub_dir/runuser" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$CTT_STUB_LOG"
if [ -n "${CTT_PGCTL_LOG:-}" ]; then
  printf '%s\n' "$*" >>"$CTT_PGCTL_LOG"
fi
if [ -n "${CTT_CONFIG_COPY:-}" ]; then
  config=$(printf '%s\n' "$*" | sed -n 's/.*-c config_file=\([^ ]*\).*/\1/p')
  if [ -n "$config" ]; then
    cp "$config" "$CTT_CONFIG_COPY" 2>/dev/null || true
  fi
fi
case "$*" in
  *psql*) exit 1 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$stub_dir/pgbackrest" "$stub_dir/pg_config" "$stub_dir/runuser"
: >"$fixture/scratch-log"
PATH="$stub_dir:$PATH" CTT_STUB_LOG="$fixture/scratch-log" \
  "$root/deploy/backup/bin/restore-drill.sh" \
  --pgdata /var/lib/postgresql/ctt-pgbackrest-drill-test \
  --target '2026-12-08 12:00:00+08' --yes >/dev/null 2>&1 || true
if grep -E 'pg_ctl -D .*ctt-pgbackrest-drill-test.*stop' "$fixture/scratch-log" >/dev/null; then
  pass
else
  fail_case 'a failed verification stops the scratch cluster' "$(cat "$fixture/scratch-log")"
fi

# A path that resolves into live PGDATA through .. must be refused before any
# install or restore command runs.
: >"$fixture/traversal-install"
cat >"$stub_dir/install" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$CTT_INSTALL_LOG"
EOF
chmod +x "$stub_dir/install"
set +e
PATH="$stub_dir:$PATH" CTT_INSTALL_LOG="$fixture/traversal-install" \
  "$root/deploy/backup/bin/restore-drill.sh" \
  --pgdata /var/lib/postgresql/ctt-pgbackrest-drill-x/../../19/main \
  --target '2026-12-08 12:00:00+08' --yes >/dev/null 2>&1
status=$?
set -e
case "$status" in 0) fail_case 'path traversal into live PGDATA is refused' 'it succeeded' ;; *) pass ;; esac
if [ -s "$fixture/traversal-install" ]; then
  fail_case 'path traversal is refused before install' "$(cat "$fixture/traversal-install")"
else
  pass
fi

# Cipher staging must use mktemp, not a predictable fixed path.
rendered_out=$(PATH="$fixture/bin:$PATH" TMPDIR="$fixture/tmp" \
  SOPS_AGE_KEY_FILE="$fixture/age-key.txt" \
  "$root/deploy/secrets/pgbackrest-cipher.sh" 2>&1 || true)
staged=$(printf '%s\n' "$rendered_out" | sed -n 's/^staged at //p' | awk '{print $1}')
case "$(basename "$staged")" in
  pgbackrest-cipher.conf.??????) pass ;;
  *) fail_case 'cipher staging uses an unpredictable mktemp path' "$(basename "$staged")" ;;
esac

# PostgreSQL binaries are not on PATH on Ubuntu; restore must discover the
# versioned bindir through pg_config and invoke pg_ctl by absolute path.
pgbindir="$fixture/pgbindir"
mkdir -p "$pgbindir"
cat >"$stub_dir/pg_config" <<EOF
#!/bin/sh
case "\$1" in
  --version) echo 'PostgreSQL 19.0 (test)' ;;
  *) echo '$pgbindir' ;;
esac
EOF
cat >"$pgbindir/pg_ctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$CTT_PGCTL_LOG"
EOF
cat >"$pgbindir/psql" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$CTT_PSQL_LOG"
EOF
chmod +x "$stub_dir/pg_config" "$pgbindir/pg_ctl" "$pgbindir/psql"
: >"$fixture/pgctl-log"
: >"$fixture/psql-log"
PATH="$stub_dir:$PATH" CTT_STUB_LOG="$fixture/pgctl-path-log" \
  CTT_INSTALL_LOG="$fixture/pgctl-install-log" \
  CTT_PGCTL_LOG="$fixture/pgctl-log" CTT_PSQL_LOG="$fixture/psql-log" \
  "$root/deploy/backup/bin/restore-drill.sh" \
  --pgdata /var/lib/postgresql/ctt-pgbackrest-drill-path \
  --target '2026-12-08 12:00:00+08' --yes >/dev/null 2>&1 || true
if grep -F "$pgbindir/pg_ctl" "$fixture/pgctl-log" >/dev/null &&
   grep -F 'ctt-pgbackrest-drill-path' "$fixture/pgctl-log" >/dev/null &&
   grep -F 'start' "$fixture/pgctl-log" >/dev/null; then
  pass
else
  fail_case 'restore drill invokes pg_ctl by absolute path' "$(cat "$fixture/pgctl-log" 2>/dev/null)"
fi

# Debian keeps postgresql.conf outside PGDATA. The drill must write its own
# config into the scratch socket directory instead of loading production paths.
cat >"$pgbindir/pg_ctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$CTT_PGCTL_LOG"
for arg in "$@"; do
  case "$arg" in
    -c\ config_file=*)
      config=${arg#-c config_file=}
      config=${config%% *}
      cp "$config" "$CTT_CONFIG_COPY" 2>/dev/null || true
      ;;
  esac
done
EOF
: >"$fixture/pgctl-argv"
PATH="$stub_dir:$PATH" CTT_STUB_LOG="$fixture/config-stub-log" \
  CTT_INSTALL_LOG="$fixture/config-install-log" \
  CTT_PGCTL_LOG="$fixture/pgctl-argv" CTT_PSQL_LOG="$fixture/config-psql-log" \
  CTT_CONFIG_COPY="$fixture/scratch-postgresql.conf" \
  "$root/deploy/backup/bin/restore-drill.sh" \
  --pgdata /var/lib/postgresql/ctt-pgbackrest-drill-config \
  --target '2026-12-08 12:00:00+08' --yes >/dev/null 2>&1 || true
config=$(sed -n 's/.*-c config_file=\([^ ]*\).*/\1/p' "$fixture/pgctl-argv" | head -1)
case "$config" in
  /*) pass ;;
  *) fail_case 'pg_ctl receives an absolute scratch config path' "$config" ;;
esac
drill_config_dir=$(python3 -c 'import os; print(os.path.realpath("/var/lib/postgresql/ctt-pgbackrest-drill-config"))')
for setting in "data_directory = '$drill_config_dir'" \
               "hba_file = '/etc/postgresql/19/main/pg_hba.conf'" \
               "ident_file = '/etc/postgresql/19/main/pg_ident.conf'" \
               'listen_addresses = '\''127.0.0.1'\''' \
               'port = 55432' \
               'unix_socket_directories =' \
               'external_pid_file =' \
               'ssl = off'; do
  if grep -F "$setting" "$fixture/scratch-postgresql.conf" >/dev/null 2>&1; then
    pass
  else
    fail_case "scratch config pins $setting" "$(cat "$fixture/scratch-postgresql.conf" 2>/dev/null)"
  fi
done

# A time target is unusable when the archived WAL ends before it. LSN targets
# address a real WAL record and must be accepted and forwarded verbatim.
set +e
PATH="$stub_dir:$PATH" CTT_STUB_LOG="$fixture/type-stub" \
  CTT_INSTALL_LOG="$fixture/type-install" \
  "$root/deploy/backup/bin/restore-drill.sh" \
  --pgdata /var/lib/postgresql/ctt-pgbackrest-drill-type \
  --target-type xid --target '0/07000138' --yes >/dev/null 2>&1
status=$?
set -e
case "$status" in
  0) fail_case 'an unsupported target type is refused' 'it succeeded' ;;
  127) fail_case 'an unsupported target type is refused' 'command not found' ;;
  *) pass ;;
esac

: >"$fixture/lsn-log"
cat >"$stub_dir/pgbackrest-lsn" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$PG_TEST_ARGS"
exit 0
EOF
chmod +x "$stub_dir/pgbackrest-lsn"
PATH="$stub_dir:$PATH" PG_TEST_ARGS="$fixture/lsn-log" \
  CTT_STUB_LOG="$fixture/lsn-stub" \
  CTT_INSTALL_LOG="$fixture/lsn-install" \
  CTT_PGCTL_LOG="$fixture/lsn-pgctl" CTT_PSQL_LOG="$fixture/lsn-psql" \
  "$root/deploy/backup/bin/restore-drill.sh" \
  --pgdata /var/lib/postgresql/ctt-pgbackrest-drill-lsn \
  --pgbackrest-bin pgbackrest-lsn \
  --target-type lsn --target '0/07000138' --yes >/dev/null 2>&1 || true
if grep -F -- '--type=lsn' "$fixture/lsn-log" >/dev/null &&
   grep -F -- '--target=0/07000138' "$fixture/lsn-log" >/dev/null; then
  pass
else
  fail_case 'an LSN target is forwarded to pgBackRest' "$(cat "$fixture/lsn-log" 2>/dev/null)"
fi
cat >"$fixture/expected-tables" <<'EOF'
audit_logs
users
EOF
cat >"$fixture/verify-values" <<'EOF'
flyway=20261105120000
audit_logs=1
coding_sessions=0
tables=2
table=audit_logs
table=users
EOF
cat >"$stub_dir/runuser-verify" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$CTT_STUB_LOG"
case "$*" in
  *psql*) cat "$CTT_VERIFY_VALUES" ;;
esac
exit 0
EOF
cat >"$stub_dir/verify-runuser" <<EOF
#!/bin/sh
exec '$stub_dir/runuser-verify' "\$@"
EOF
chmod +x "$stub_dir/runuser-verify" "$stub_dir/verify-runuser"
cp "$stub_dir/runuser" "$fixture/runuser-normal"
cp "$stub_dir/verify-runuser" "$stub_dir/runuser"
chmod +x "$stub_dir/runuser"
: >"$fixture/verify-stub"
PATH="$stub_dir:$PATH" CTT_STUB_LOG="$fixture/verify-stub" \
  CTT_INSTALL_LOG="$fixture/verify-install" \
  CTT_PGCTL_LOG="$fixture/verify-pgctl" CTT_PSQL_LOG="$fixture/verify-psql" \
  CTT_VERIFY_VALUES="$fixture/verify-values" \
  "$root/deploy/backup/bin/restore-drill.sh" \
  --pgdata /var/lib/postgresql/ctt-pgbackrest-drill-verify \
  --target-type lsn --target '0/07000138' --yes \
  --expect-flyway 20261105120000 --expect-audit-rows 1 \
  --expect-session-rows 0 --expect-tables 2 \
  --expect-table-list "$fixture/expected-tables" >/dev/null 2>&1
status=$?
assert_eq 'matching restore expectations pass' 0 "$status"

sed 's/^audit_logs=1$/audit_logs=7/' "$fixture/verify-values" >"$fixture/verify-wrong"
set +e
PATH="$stub_dir:$PATH" CTT_STUB_LOG="$fixture/verify-stub" \
  CTT_INSTALL_LOG="$fixture/verify-install" \
  CTT_PGCTL_LOG="$fixture/verify-pgctl" CTT_PSQL_LOG="$fixture/verify-psql" \
  CTT_VERIFY_VALUES="$fixture/verify-wrong" \
  "$root/deploy/backup/bin/restore-drill.sh" \
  --pgdata /var/lib/postgresql/ctt-pgbackrest-drill-mismatch \
  --target-type lsn --target '0/07000138' --yes \
  --expect-audit-rows 1 >/dev/null 2>&1
status=$?
set -e
case "$status" in
  0) fail_case 'a mismatched audit row count fails the drill' 'it succeeded' ;;
  127) fail_case 'a mismatched audit row count fails the drill' 'command not found' ;;
  *) pass ;;
esac
cp "$fixture/runuser-normal" "$stub_dir/runuser"
chmod +x "$stub_dir/runuser"
printf '\n%d checks, %d failure(s)\n' "$checks" "$failures"
[ "$failures" -eq 0 ]
