#!/usr/bin/env bash
# Behavior tests for the deployment-facts gate. No real credentials are used.
set -uo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
script="$root/scripts/check-deployment-facts.sh"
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

fixture=$(mktemp -d "${TMPDIR:-/tmp}/deployment-facts-test.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT

bad="$fixture/bad.txt"
home_prefix="/home/"
home_user="ahogek/.config/ctt-backup/SSH_HOST"
bad_home="$home_prefix$home_user"
ip_prefix="8.8."
ip_suffix="4.4"
bad_ip="$ip_prefix$ip_suffix"
chat_prefix=123456
chat_suffix=7890
bad_chat="$chat_prefix$chat_suffix"
token_prefix="ghp_"
token_mid="abcdefghijklmnopqrstuvwxyz"
token_suffix="0123456789"
bad_token="$token_prefix$token_mid$token_suffix"
tg_prefix="123456789:AA"
tg_suffix="abcdefghijklmnopqrstuvwxyz0123456789"
bad_tg="$tg_prefix$tg_suffix"
printf 'home=%s\npublic=%s\nTELEGRAM_CHAT_ID=%s\ntoken=%s\ntg=%s\ndoc=203.0.113.10\nloop=127.0.0.1\n' \
  "$bad_home" "$bad_ip" "$bad_chat" "$bad_token" "$bad_tg" >"$bad"

clean="$fixture/clean.txt"
cat >"$clean" <<'EOF'
home=/home/cttbackup/ctt-backups/prod
doc=203.0.113.10
loop=127.0.0.1
dns=1.1.1.1
version=1.2.3.4-SNAPSHOT
EOF

if output=$("$script" -- "$bad" 2>&1); then
  fail_case 'a bad fixture exits non-zero' 'the command succeeded'
  status=0
else
  status=$?
fi
[ "$status" -eq 1 ] || fail_case 'the bad fixture exits 1' "exit=$status"
assert_contains 'home path is reported' "$output" 'home-path'
assert_contains 'public IP is reported' "$output" 'public-ip'
assert_contains 'chat id is reported' "$output" 'chat-id'
assert_contains 'credential token is reported' "$output" 'credential-token'
assert_contains 'the file is named without a value' "$output" 'bad.txt:1'
assert_not_contains 'home value is never printed' "$output" "$bad_home"
assert_not_contains 'IP value is never printed' "$output" "$bad_ip"
assert_not_contains 'chat value is never printed' "$output" "$bad_chat"
assert_not_contains 'token value is never printed' "$output" "$bad_token"
assert_not_contains 'telegram token value is never printed' "$output" "$bad_tg"

if output=$("$script" -- "$clean" 2>&1); then
  pass
else
  fail_case 'allowed service paths and documentation IPs pass' "$output"
fi
[ -z "$output" ] || fail_case 'a clean scan prints nothing' "$output"

mixed="$fixture/mixed.txt"
printf 'version=1.2.3.4 host=%s\n' "$bad_ip" >"$mixed"
if output=$("$script" -- "$mixed" 2>&1); then
  fail_case 'real IP beside a version exits non-zero' 'the command succeeded'
else
  status=$?
  [ "$status" -eq 1 ] || fail_case 'mixed line exits 1' "exit=$status"
fi
assert_contains 'real IP beside a version is reported' "$output" 'public-ip'
assert_not_contains 'mixed IP value is never printed' "$output" "$bad_ip"

repo="$fixture/clean-repo"
repo_git="$repo/.git"
mkdir -p "$repo/scripts"
cp "$script" "$repo/scripts/check-deployment-facts.sh"
git --git-dir="$repo_git" --work-tree="$repo" init -q
git --git-dir="$repo_git" --work-tree="$repo" config --local user.email test@example.invalid
git --git-dir="$repo_git" --work-tree="$repo" config --local user.name test
printf 'safe\n' >"$repo/tracked.txt"
git --git-dir="$repo_git" --work-tree="$repo" add -- tracked.txt scripts/check-deployment-facts.sh
git --git-dir="$repo_git" --work-tree="$repo" commit -qm base
if output=$(cd "$repo" && ./scripts/check-deployment-facts.sh --base HEAD 2>&1); then
  pass
else
  fail_case 'clean repo with no untracked files passes' "$output"
fi

if "$script" --help >/dev/null 2>&1; then pass; else fail_case 'help exits 0' 'non-zero'; fi

echo "$checks checks, $failures failure(s)"
[ "$failures" -eq 0 ]
