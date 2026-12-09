#!/usr/bin/env bash
# Behaviour tests for the encrypted offsite pg_dump scripts (P4.2).
# No PostgreSQL server, age binary or network peer is required: the binaries
# are stubs so the tests observe argv, stream handling and publishing order.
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
assert_contains() {
  case "$2" in
    *"$3"*) pass ;;
    *) fail_case "$1" "missing [$3] in [$2]" ;;
  esac
}
assert_not_contains() {
  case "$2" in
    *"$3"*) fail_case "$1" "unexpected [$3] in [$2]" ;;
    *) pass ;;
  esac
}
assert_fails() {
  local label=$1 status
  shift
  "$@" >/dev/null 2>&1 || status=$?
  status=${status:-0}
  case "$status" in
    0) fail_case "$label" 'the command succeeded' ;;
    127) fail_case "$label" 'the command was not found (127)' ;;
    *) pass ;;
  esac
}

fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/bin" "$fixture/metrics" "$fixture/remote"

# A dedicated recipient must be pinned in the repository and differ from the
# SOPS recipient; a backup encrypted to the SOPS key would inherit every
# decryptor the deployment host already has.
recipient_file="$root/deploy/backup/keys/pg-dump-offsite.age.pub"
if [ -f "$recipient_file" ]; then
  recipient=$(tr -d '\r\n' <"$recipient_file")
  case "$recipient" in
    age1*) pass ;;
    *) fail_case 'the pinned recipient is an age public key' "$recipient" ;;
  esac
  sops_recipient=$(sed -n 's/^[[:space:]]*age:[[:space:]]*//p' "$root/.sops.yaml" | head -1)
  if [ "$recipient" = "$sops_recipient" ]; then
    fail_case 'the backup recipient differs from the SOPS recipient' 'both are the same key'
  else
    pass
  fi
else
  fail_case 'the pinned backup recipient exists' 'missing file'
fi

# Pure helpers are tested directly so malformed remote names and digests are
# rejected before they can become SSH arguments.
helper="$root/scripts/lib/pg-dump-offsite.sh"
if [ -f "$helper" ]; then
  # shellcheck source=scripts/lib/pg-dump-offsite.sh
  . "$helper"
  if pg_dump_offsite_validate_name ctt-prod-20261209T120000Z.dump.age 2>/dev/null; then pass; else fail_case 'a valid artifact name is accepted' ''; fi
  assert_fails 'a traversal artifact name is refused' pg_dump_offsite_validate_name ../etc/passwd
  assert_fails 'a semicolon in an artifact name is refused' pg_dump_offsite_validate_name 'x;rm'
  if pg_dump_offsite_validate_digest 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef 2>/dev/null; then pass; else fail_case 'a valid sha256 digest is accepted' ''; fi
  expected_name=$(date -u -r 1600000000 +ctt-prod-%Y%m%dT%H%M%SZ.dump.age 2>/dev/null || date -u -d @1600000000 +ctt-prod-%Y%m%dT%H%M%SZ.dump.age)
  generated_name=$(pg_dump_offsite_artifact_name 1600000000 2>/dev/null || true)
  assert_eq 'artifact names are UTC and portable' "$expected_name" "$generated_name"
  metrics=$(pg_dump_offsite_render_metrics 1 1600000000 4 2>/dev/null || true)
  assert_contains 'success metrics include status' "$metrics" 'ctt_offsite_dump_status{artifact="offsite"} 1'
  assert_contains 'success metrics include last success' "$metrics" 'ctt_offsite_dump_last_success_timestamp_seconds{artifact="offsite"} 1600000000'
  assert_contains 'success metrics include count' "$metrics" 'ctt_offsite_dump_count{artifact="offsite"} 4'
  assert_not_contains 'metrics carry no host path' "$metrics" '/root/ctt-backups'
  assert_not_contains 'metrics carry no hostname' "$metrics" '203.0.113.10'
else
  fail_case 'the shared offsite helper exists' 'missing file'
fi

# Stub tools: pg_dump writes to stdout, age records recipient and output path,
# ssh records argv and feeds stdin to the receiver in test mode.
cat >"$fixture/bin/pg_dump" <<'EOF'
#!/bin/sh
printf '%s' 'fake production dump payload'
exit "${PG_DUMP_EXIT:-0}"
EOF
cat >"$fixture/bin/age" <<'EOF'
#!/bin/sh
while [ $# -gt 0 ]; do
  case "$1" in
    -r)
      printf '%s\n' "$2" >"$AGE_RECIPIENT_LOG"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
cat
exit "${AGE_EXIT:-0}"
EOF
cat >"$fixture/bin/ssh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >"$SSH_ARGS_LOG"
if [ "${SSH_UNREACHABLE:-0}" = 1 ]; then
  echo 'ssh: connect to host: Connection timed out' >&2
  exit 124
fi
receiver=$SSH_RECEIVER
command=${@: -1}
if [ "${SSH_LIST_FAIL:-0}" = 1 ] && [ "$command" = list ]; then
  echo 'ssh: list failed' >&2
  exit 124
fi
if [ "${SSH_LIST_EMPTY:-0}" = 1 ] && [ "$command" = list ]; then
  echo 'no verified offsite dumps'
  exit 0
fi
case "$command" in
  list)
    "$receiver" --root "$REMOTE_ROOT" list
    ;;
  put\ *)
    staged=$(mktemp)
    cat >"$staged"
    digest=$(sha256sum "$staged" | awk '{print $1}')
    name=$(printf '%s\n' "$command" | awk '{print $(NF-1)}')
    "$receiver" --root "$REMOTE_ROOT" put "$name" "$digest" <"$staged"
    status=$?
    rm -f -- "$staged"
    exit "$status"
    ;;
esac
EOF
chmod +x "$fixture/bin/"*

script="$root/deploy/backup/bin/pg-dump-offsite.sh"
receiver="$root/deploy/backup/bin/offsite-receive.sh"
if [ -f "$script" ] && [ -f "$receiver" ]; then
  export PATH="$fixture/bin:$PATH"
  export AGE_RECIPIENT_LOG="$fixture/age-recipient" AGE_OUTPUT_LOG="$fixture/age-output"
  export SSH_ARGS_LOG="$fixture/ssh-args" SSH_RECEIVER="$receiver" REMOTE_ROOT="$fixture/remote"
  export SSH_NAME=ctt-prod-20261209T120000Z.dump.age SSH_DIGEST=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
  export SSH_MODE=put
  password_file="$fixture/DB_PASSWORD"
  printf 'test-password\n' >"$password_file"
  : >"$fixture/sshkey"
  printf '203.0.113.10 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBrw4Pw7KmfwU2om87bpvKDAnE/hhe468dAWbhQWUKyD test\n' >"$fixture/known_hosts"
  pin_file="$fixture/pinned.age.pub"
  cp "$recipient_file" "$pin_file"
  printf 'age1wrongrecipientpin\n' >"$fixture/wrong-recipient.pub"

  if "$script" --recipient-file "$recipient_file" --pin-file "$pin_file" --metrics-dir "$fixture/metrics" --state-file "$fixture/offsite.state" \
      --age-bin "$fixture/bin/age" --db-password-file "$password_file" --now 1600000000 --ssh-host 203.0.113.10 --ssh-user cttbackup \
      --ssh-key "$fixture/sshkey" --known-hosts "$fixture/known_hosts" >/dev/null 2>"$fixture/err"; then
    pass
  else
    fail_case 'a successful encrypted dump exits 0' "$(cat "$fixture/err")"
  fi
  recipient_used=$(cat "$fixture/age-recipient" 2>/dev/null || true)
  assert_eq 'age receives the pinned recipient' "$recipient" "$recipient_used"
  assert_contains 'ssh forces batch mode' "$(cat "$fixture/ssh-args" 2>/dev/null || true)" 'BatchMode=yes'
  assert_contains 'ssh refuses unknown hosts' "$(cat "$fixture/ssh-args" 2>/dev/null || true)" 'StrictHostKeyChecking=yes'
  if grep -Fq -- "$receiver list" "$fixture/ssh-args"; then fail_case 'the remote command omits the receiver path' 'receiver path leaked into SSH argv'; else pass; fi
  metrics_file="$fixture/metrics/offsite-dump.prom"
  if grep -Eq -- '--db-password-file[= ]|DB_PASSWORD|ctt_app|ctt_server_prod' "$fixture/ssh-args"; then fail_case 'SSH argv carries no database identity' 'found in ssh argv'; else pass; fi
  if [ -f "$metrics_file" ]; then
    assert_contains 'success publishes status 1' "$(cat "$metrics_file")" 'ctt_offsite_dump_status{artifact="offsite"} 1'
  else
    fail_case 'success publishes a metrics file' 'missing file'
  fi

  if "$script" --recipient-file "$fixture/missing-recipient.pub" --pin-file "$pin_file" --metrics-dir "$fixture/metrics" --state-file "$fixture/offsite.state" \
      --age-bin "$fixture/bin/age" --db-password-file "$password_file" --now 1600000300 --ssh-host 203.0.113.10 --ssh-user cttbackup \
      --ssh-key "$fixture/sshkey" --known-hosts "$fixture/known_hosts" >/dev/null 2>"$fixture/early-err"; then
    fail_case 'a missing recipient fails early' 'the command succeeded'
  else
    pass
  fi
  assert_contains 'early validation publishes status 0' "$(cat "$metrics_file")" 'ctt_offsite_dump_status{artifact="offsite"} 0'
  assert_contains 'early validation keeps the previous last-success' "$(cat "$metrics_file")" '1600000000'

  if "$script" --recipient-file "$fixture/wrong-recipient.pub" --pin-file "$pin_file" --metrics-dir "$fixture/metrics" --state-file "$fixture/offsite.state" \
      --age-bin "$fixture/bin/age" --db-password-file "$password_file" --now 1600000400 --ssh-host 203.0.113.10 --ssh-user cttbackup \
      --ssh-key "$fixture/sshkey" --known-hosts "$fixture/known_hosts" >/dev/null 2>"$fixture/pin-err"; then
    fail_case 'a recipient different from the committed pin is refused' 'the command succeeded'
  else
    pass
  fi
  export SSH_UNREACHABLE=1
  if "$script" --recipient-file "$recipient_file" --pin-file "$pin_file" --metrics-dir "$fixture/metrics" --state-file "$fixture/offsite.state" \
      --age-bin "$fixture/bin/age" --db-password-file "$password_file" --now 1600000100 --ssh-host 203.0.113.10 --ssh-user cttbackup \
      --ssh-key "$fixture/sshkey" --known-hosts "$fixture/known_hosts" >/dev/null 2>"$fixture/err2"; then
    fail_case 'an unreachable target fails the unit' 'the command succeeded'
  else
    pass
  fi
  assert_contains 'failure publishes status 0' "$(cat "$metrics_file")" 'ctt_offsite_dump_status{artifact="offsite"} 0'
  assert_contains 'failure keeps the previous last-success' "$(cat "$metrics_file")" '1600000000'
  export SSH_LIST_FAIL=1
  if "$script" --recipient-file "$recipient_file" --pin-file "$pin_file" --metrics-dir "$fixture/metrics" --state-file "$fixture/offsite.state" \
      --age-bin "$fixture/bin/age" --db-password-file "$password_file" --now 1600000200 --ssh-host 203.0.113.10 --ssh-user cttbackup \
      --ssh-key "$fixture/sshkey" --known-hosts "$fixture/known_hosts" >/dev/null 2>"$fixture/err3"; then
    fail_case 'a failed listing does not report success' 'the command succeeded'
  else
    pass
  fi
  assert_contains 'failed listing publishes status 0' "$(cat "$metrics_file")" 'ctt_offsite_dump_status{artifact="offsite"} 0'
  assert_contains 'failed listing keeps the previous last-success' "$(cat "$metrics_file")" '1600000000'
  export SSH_LIST_FAIL=0
  export SSH_LIST_EMPTY=1
  if "$script" --recipient-file "$recipient_file" --pin-file "$pin_file" --metrics-dir "$fixture/metrics" --state-file "$fixture/offsite.state" \
      --age-bin "$fixture/bin/age" --db-password-file "$password_file" --now 1600000500 --ssh-host 203.0.113.10 --ssh-user cttbackup \
      --ssh-key "$fixture/sshkey" --known-hosts "$fixture/known_hosts" >/dev/null 2>"$fixture/empty-list-err"; then
    fail_case 'a listing without the published artifact is not success' 'the command succeeded'
  else
    pass
  fi
  assert_contains 'empty listing publishes status 0' "$(cat "$metrics_file")" 'ctt_offsite_dump_status{artifact="offsite"} 0'
  assert_contains 'empty listing keeps the previous last-success' "$(cat "$metrics_file")" '1600000000'
  export SSH_LIST_EMPTY=0

  # Retention is only safe after a verified publish: five verified copies leave
  # four, while a bad digest must leave the remote tree untouched.
  rm -rf "$fixture/remote"
  mkdir -p "$fixture/remote"
  for n in 01 02 03 04 05; do
    payload="payload-$n"
    digest=$(printf '%s' "$payload" | sha256sum | awk '{print $1}')
    printf '%s' "$payload" | "$receiver" --root "$fixture/remote" put "ctt-prod-202612${n}T120000Z.dump.age" "$digest" >/dev/null
  done
  count=$(find "$fixture/remote" -maxdepth 1 -type f -name '*.dump.age' | wc -l | tr -d ' ')
  assert_eq 'retention keeps four verified copies' '4' "$count"
  unverified="ctt-prod-20261299T120000Z.dump.age"
  printf 'unverified' >"$fixture/remote/$unverified"
  sixth_digest=$(printf 'payload-06' | sha256sum | awk '{print $1}')
  printf 'payload-06' | "$receiver" --root "$fixture/remote" put ctt-prod-20261206T120000Z.dump.age "$sixth_digest" >/dev/null
  verified_count=$(find "$fixture/remote" -maxdepth 1 -type f -name '*.dump.age' -exec sh -c 'test -f "$1.sha256"' _ {} \; -print | wc -l | tr -d ' ')
  assert_eq 'unverified files do not count toward retention' '4' "$verified_count"
  [ -f "$fixture/remote/$unverified" ] && pass || fail_case 'an unverified file is never mistaken for a retention candidate' 'removed'
  before=$(find "$fixture/remote" -maxdepth 1 -type f | sort | tr '\n' ' ')
  wrong_digest=$(printf 'different' | sha256sum | awk '{print $1}')
  if printf 'tampered' | "$receiver" --root "$fixture/remote" put ctt-prod-20261209T999999Z.dump.age "$wrong_digest" >/dev/null 2>&1; then
    fail_case 'a digest mismatch is refused' 'the receiver accepted bad data'
  else
    pass
  fi
  after=$(find "$fixture/remote" -maxdepth 1 -type f | sort | tr '\n' ' ')
  assert_eq 'a failed publish does not prune or add' "$before" "$after"

  listing=$("$receiver" --root "$fixture/remote" list 2>/dev/null || true)
  assert_contains 'listing shows remote artifacts' "$listing" 'ctt-prod-'
  assert_not_contains 'listing hides local paths' "$listing" "$REMOTE_ROOT"
  assert_not_contains 'listing hides host addresses' "$listing" '203.0.113.10'

  # The forced command supplies only --root; the action and arguments arrive
  # in SSH_ORIGINAL_COMMAND. Installed scripts cannot rely on a repo checkout.
  installed_home="$fixture/home"
  mkdir -p "$installed_home/.local/lib/ctt-backup" "$installed_home/.local/bin" "$fixture/remote-installed"
  cp "$helper" "$installed_home/.local/lib/ctt-backup/pg-dump-offsite.sh"
  cp "$recipient_file" "$installed_home/.local/lib/ctt-backup/pg-dump-offsite.age.pub"
  cp "$receiver" "$installed_home/.local/bin/ctt-offsite-receive"
  installed_digest=$(printf 'installed payload' | sha256sum | awk '{print $1}')
  if printf 'installed payload' | HOME="$installed_home" SSH_ORIGINAL_COMMAND="put ctt-prod-20261206T120000Z.dump.age $installed_digest" \
      bash "$installed_home/.local/bin/ctt-offsite-receive" --root "$fixture/remote-installed" \
      >/dev/null 2>"$fixture/forced-err"; then
    pass
  else
    fail_case 'the forced command path accepts SSH_ORIGINAL_COMMAND' "$(cat "$fixture/forced-err")"
  fi
  installed_listing=$(HOME="$installed_home" SSH_ORIGINAL_COMMAND='list' \
    bash "$installed_home/.local/bin/ctt-offsite-receive" --root "$fixture/remote-installed" 2>/dev/null || true)
  assert_contains 'the installed receiver can list without a repo checkout' "$installed_listing" 'ctt-prod-'

  # The installed producer resolves the same helper from the user lib path.
  cp "$script" "$installed_home/.local/bin/ctt-pg-dump-offsite"
  cp "$password_file" "$installed_home/.config/ctt-backup/DB_PASSWORD" 2>/dev/null || {
    mkdir -p "$installed_home/.config/ctt-backup"
    cp "$password_file" "$installed_home/.config/ctt-backup/DB_PASSWORD"
  }
  cp "$recipient_file" "$installed_home/.config/ctt-backup/age/recipient" 2>/dev/null || {
    mkdir -p "$installed_home/.config/ctt-backup/age"
    cp "$recipient_file" "$installed_home/.config/ctt-backup/age/recipient"
  }
  if HOME="$installed_home" PATH="$fixture/bin:$PATH" \
      SSH_ARGS_LOG="$fixture/installed-ssh-args" SSH_RECEIVER="$receiver" REMOTE_ROOT="$fixture/remote-installed" \
      bash "$installed_home/.local/bin/ctt-pg-dump-offsite" --metrics-dir "$installed_home/.local/state/ctt-backup/metrics" --state-file "$installed_home/.local/state/ctt-backup/offsite.state" \
      --now 1600000200 --ssh-host 203.0.113.10 --ssh-user cttbackup \
      --ssh-key "$installed_home/.ssh/ctt_offsite_ed25519" --known-hosts "$installed_home/.ssh/known_hosts_offsite" >/dev/null 2>"$fixture/installed-err"; then
    fail_case 'the installed producer needs explicit test tool paths' 'unexpectedly succeeded'
  else
    pass
  fi
  assert_contains 'the installed producer loads its helper' "$(cat "$fixture/installed-err")" 'the dedicated SSH key is missing'
else
  fail_case 'the offsite and receiver scripts exist' 'missing file'
fi

# list-backups must show both layers without exposing paths or credentials.
list_script="$root/deploy/backup/bin/list-backups.sh"
if [ -f "$list_script" ]; then
  printf '%s\n' \
    '# HELP ctt_pgbackrest_status Stanza and last check status; 1 when ok.' \
    '# TYPE ctt_pgbackrest_status gauge' \
    'ctt_pgbackrest_status{stanza="ctt-prod"} 1' \
    'ctt_pgbackrest_full_backup_age_seconds{stanza="ctt-prod"} 3600' \
    >"$fixture/metrics/pgbackrest.prom"
  SSH_MODE=list
  listing=$("$list_script" --metrics-dir "$fixture/metrics" --ssh-host 203.0.113.10 \
    --ssh-user cttbackup --ssh-key "$fixture/sshkey" --known-hosts "$fixture/known_hosts" 2>/dev/null || true)
  assert_contains 'listing includes local pgBackRest' "$listing" 'pgBackRest'
  if grep -Fq 'ctt-offsite-receive list' "$fixture/ssh-args"; then fail_case 'the listing command omits the receiver path' 'receiver path leaked into SSH argv'; else pass; fi
  if printf '%s\n' "$listing" | grep -q 'stanza=ctt-prod status=1'; then pass; else fail_case 'the unified list reads pgBackRest metrics' "$listing"; fi
  assert_contains 'listing includes offsite artifacts' "$listing" 'offsite'
  assert_not_contains 'listing hides absolute paths' "$listing" '/home/cttbackup'
else
  fail_case 'the unified list script exists' 'missing file'
fi

# The root pgBackRest installer must not install the user-level offsite unit.
if grep -q 'ctt-pg-dump-offsite' "$root/deploy/backup/install.sh" && ! sed -n '54,60p' "$root/deploy/backup/install.sh" | grep -q 'ctt-pg-dump-offsite\.\*'; then
  fail_case 'the root installer excludes user-level offsite units' 'no exclusion guard found'
else
  pass
fi

printf '\n%d checks, %d failure(s)\n' "$checks" "$failures"
[ "$failures" -eq 0 ]
