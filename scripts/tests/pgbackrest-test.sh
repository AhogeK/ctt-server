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

mkdir -p "$fixture/bin"
cat >"$fixture/bin/pgbackrest" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" >"$PG_TEST_ARGS"
exit "${PG_TEST_EXIT:-0}"
EOF
chmod +x "$fixture/bin/pgbackrest"

if [ -x "$root/deploy/backup/bin/command_rotate" ]; then
  PATH="$fixture/bin:$PATH" PG_TEST_ARGS="$fixture/args" \
    "$root/deploy/backup/bin/command_rotate" /wal/segment >/dev/null 2>&1 || true
  expected=$(printf '%s\n' '--stanza=ctt-prod' archive-push /wal/segment)
  actual=$(cat "$fixture/args" 2>/dev/null || true)
  assert_eq 'archive wrapper calls pgBackRest archive-push with the stanza' "$expected" "$actual"

  set +e
  PATH="$fixture/bin:$PATH" PG_TEST_EXIT=7 PG_TEST_ARGS="$fixture/args-fail" \
    "$root/deploy/backup/bin/command_rotate" /wal/segment >/dev/null 2>&1
  status=$?
  set -e
  assert_eq 'archive wrapper preserves a failed archive exit code' 7 "$status"
else
  fail_case 'the archive wrapper is executable' 'missing file'
fi

# --- backup flow -----------------------------------------------------------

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
  PATH="$fixture/bin:$PATH" PG_TEST_LOG="$fixture/flow" \
    "$root/deploy/backup/bin/backup.sh" --type full --pgbackrest-bin pgbackrest-flow \
    >/dev/null 2>&1 || true
  flow=$(cat "$fixture/flow" 2>/dev/null || true)
  case "$flow" in
    *'backup'*'verify'*'expire'*) pass ;;
    *) fail_case 'a successful full runs backup, verify, then expire' "$flow" ;;
  esac

  : >"$fixture/flow-fail"
  set +e
  PATH="$fixture/bin:$PATH" PG_TEST_LOG="$fixture/flow-fail" PG_TEST_VERIFY_EXIT=3 \
    "$root/deploy/backup/bin/backup.sh" --type full --pgbackrest-bin pgbackrest-flow \
    >/dev/null 2>&1
  status=$?
  set -e
  assert_eq 'a failed verify makes the backup flow fail' 3 "$status"
  if grep -q expire "$fixture/flow-fail"; then
    fail_case 'a failed verify never expires old backups' 'expire ran'
  else
    pass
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
      { "type": "full", "timestamp": { "seconds": 1765123200 } },
      { "type": "diff", "timestamp": { "seconds": 1765209600 } }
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
    >/dev/null 2>&1 || true
  metrics=$(cat "$fixture/textfile/pgbackrest.prom" 2>/dev/null || true)
  case "$metrics" in
    *'ctt_pgbackrest_status'*) pass ;;
    *) fail_case 'metrics contain stanza status' "$metrics" ;;
  esac
  case "$metrics" in
    *'ctt_pgbackrest_full_backup_age_seconds'*) pass ;;
    *) fail_case 'metrics contain full backup age' "$metrics" ;;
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

if [ -x "$root/deploy/secrets/pgbackrest-cipher.sh" ]; then
  rendered_out=$(PATH="$fixture/bin:$PATH" TMPDIR="$fixture/tmp" \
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
PATH="$installed_dir:$PATH" PG_TEST_LOG="$fixture/installed-flow" \
  "$installed_dir/ctt-pgbackrest-backup" --type full >/dev/null 2>&1 || true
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
mkdir -p "$stub_dir"
for tool in install chown; do
  printf '#!/bin/sh\nexit 0\n' >"$stub_dir/$tool"
  chmod +x "$stub_dir/$tool"
done
cat >"$stub_dir/pgbackrest" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$stub_dir/runuser" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$CTT_STUB_LOG"
case "$*" in
  *psql*) exit 1 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$stub_dir/pgbackrest" "$stub_dir/runuser"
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
  "$root/deploy/secrets/pgbackrest-cipher.sh" 2>&1 || true)
staged=$(printf '%s\n' "$rendered_out" | sed -n 's/^staged at //p' | awk '{print $1}')
case "$(basename "$staged")" in
  pgbackrest-cipher.conf.??????) pass ;;
  *) fail_case 'cipher staging uses an unpredictable mktemp path' "$(basename "$staged")" ;;
esac
printf '\n%d checks, %d failure(s)\n' "$checks" "$failures"
[ "$failures" -eq 0 ]
