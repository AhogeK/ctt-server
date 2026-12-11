#!/usr/bin/env bash
# Behavior tests for the deployment-facts gate. No real credentials are used.
set -uo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
script="$root/scripts/check-deployment-facts.sh"
checks=0
failures=0
# `git --git-dir` only replaces the git directory: GIT_INDEX_FILE, GIT_COMMON_DIR,
# GIT_NAMESPACE and the object directories still come from the environment a git
# hook exports for the checkout it runs in, and they would point the fixture
# repositories below at the invoking worktree. Unset all seven before any
# repository is touched.
sanitize_git_env() {
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_NAMESPACE \
    GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
}
sanitize_git_env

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
assert_clean() {
  local label=$1 file=$2 output status
  if output=$("$script" -- "$file" 2>&1); then
    pass
  else
    status=$?
    fail_case "$label" "exit=$status output=$output"
    return
  fi
  if [ -z "$output" ]; then pass; else fail_case "$label (empty output)" "$output"; fi
}
assert_reports() {
  local label=$1 file=$2 class=$3 line=$4 output status
  if output=$("$script" -- "$file" 2>&1); then
    fail_case "$label" 'the command succeeded'
    return
  else
    status=$?
  fi
  [ "$status" -eq 1 ] || fail_case "$label (exit 1)" "exit=$status"
  assert_contains "$label" "$output" "$class"$'\t'"$file:$line"
}
assert_class_count() {
  local label=$1 output=$2 class=$3 expected=$4 actual
  actual=$(printf '%s\n' "$output" | awk -F '\t' -v class="$class" '$1 == class { n++ } END { print n+0 }')
  if [ "$actual" -eq "$expected" ]; then pass; else fail_case "$label" "expected $expected $class hit(s), got $actual"; fi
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

api_routes="$fixture/api-routes.txt"
cat >"$api_routes" <<'EOF'
GET /users/me
DELETE /users/{id}
PATCH /users/me/passkey/{id}
EOF
assert_clean 'lowercase API user routes are not home paths' "$api_routes"

home_users="$fixture/home-users.txt"
mac_prefix="/Users/"
mac_user="alice/.config/ctt-backup/SSH_HOST"
printf '%s%s\n/home/%s/.ssh/config\n' "$mac_prefix" "$mac_user" 'dev-user' >"$home_users"
assert_reports 'macOS user home is reported' "$home_users" 'home-path' 1
assert_reports 'Linux user home is reported' "$home_users" 'home-path' 2

versions="$fixture/versions.txt"
cat >"$versions" <<'EOF'
JDK 21.0.7 released
Adoptium 25.0.5+8 released
JDK 21.0.7.1 build
JDK 25.0.4.1 -> 25.0.5
JDK 25.0.4 (25 GA latest; 25.0.4.1 rebuild only; 25 -> 26 needs review)
version=1.2.3.4-SNAPSHOT
EOF
assert_clean 'JDK and version tokens are not public IPs' "$versions"

ip_versions="$fixture/ip-versions.txt"
printf 'JDK 21.0.7.1 host=%s\nAdoptium 25.0.5+8 api=%s\n' "$bad_ip" "$bad_ip" >"$ip_versions"
if output=$("$script" -- "$ip_versions" 2>&1); then
  fail_case 'real IP beside version text exits non-zero' 'the command succeeded'
else
  status=$?
  [ "$status" -eq 1 ] || fail_case 'IP beside version text exits 1' "exit=$status"
fi
assert_class_count 'only real IPs beside version text are reported' "$output" 'public-ip' 2
assert_reports 'real IP on a JDK line is reported' "$ip_versions" 'public-ip' 1
assert_reports 'real IP on an Adoptium line is reported' "$ip_versions" 'public-ip' 2
assert_not_contains 'IP beside version text is never printed' "$output" "$bad_ip"

chat_noise="$fixture/chat-noise.txt"
cat >"$chat_noise" <<'EOF'
chat_id_file documented since v0.24.0; 2026-12-09 build 1234567
chat id docs: version 0.35.0 changed 20261209
EOF
assert_clean 'date and version text near chat_id is not a chat id' "$chat_noise"

chat_ids="$fixture/chat-ids.txt"
printf 'TELEGRAM_CHAT_ID=%s\nchat id: %s\nchatId=%s\nchat-id -%s\n' \
  "$bad_chat" "$bad_chat" "$bad_chat" "$bad_chat" >"$chat_ids"
if output=$("$script" -- "$chat_ids" 2>&1); then
  fail_case 'numeric chat IDs exit non-zero' 'the command succeeded'
else
  status=$?
  [ "$status" -eq 1 ] || fail_case 'numeric chat IDs exit 1' "exit=$status"
fi
assert_class_count 'all numeric chat ID forms are reported' "$output" 'chat-id' 4
assert_reports 'env-style chat ID is reported' "$chat_ids" 'chat-id' 1
assert_reports 'spelled chat id is reported' "$chat_ids" 'chat-id' 2
assert_reports 'camelCase chatId is reported' "$chat_ids" 'chat-id' 3
assert_reports 'negative chat-id is reported' "$chat_ids" 'chat-id' 4
assert_not_contains 'numeric chat ID values are never printed' "$output" "$bad_chat"

# Build the throwaway repository the gate probe runs in. git's command line only
# replaces --git-dir and --work-tree, so the sanitizer runs here too and the
# fixture proves it is the repository that received the writes. The optional
# keep-git-env mode exists only for the mutation proof below.
make_fixture_repo() {
  local repo=$1 mode=${2:-} repo_git
  repo_git="$repo/.git"
  [ "$mode" = keep-git-env ] || sanitize_git_env
  mkdir -p "$repo/scripts"
  cp "$script" "$repo/scripts/check-deployment-facts.sh"
  git --git-dir="$repo_git" --work-tree="$repo" init -q
  if [ "$(git --git-dir="$repo_git" --work-tree="$repo" rev-parse --absolute-git-dir)" != "$(cd "$repo" && pwd -P)/.git" ]; then
    printf 'FAIL: %s is not the repository the fixture writes to\n' "$repo" >&2
    exit 1
  fi
  git --git-dir="$repo_git" --work-tree="$repo" config --local user.email test@example.invalid
  git --git-dir="$repo_git" --work-tree="$repo" config --local user.name test
  printf 'safe\n' >"$repo/tracked.txt"
  printf 'sentinel\n' >"$repo/fixture-sentinel.txt"
  git --git-dir="$repo_git" --work-tree="$repo" add -- tracked.txt fixture-sentinel.txt scripts/check-deployment-facts.sh
  git --git-dir="$repo_git" --work-tree="$repo" commit -qm base
}

repo="$fixture/clean-repo"
make_fixture_repo "$repo"
if output=$(cd "$repo" && ./scripts/check-deployment-facts.sh --base HEAD 2>&1); then
  pass
else
  fail_case 'clean repo with no untracked files passes' "$output"
fi

# A git hook exports its repository's environment for the checkout it judges.
# `git --git-dir` does not undo GIT_INDEX_FILE and its companions, so with every
# redirection variable pointed at this worktree the fixture still has to leave
# both HEAD and the worktree untouched.
invoking_git_dir=$(git -C "$root" rev-parse --absolute-git-dir)
invoking_common_dir=$(git -C "$root" rev-parse --git-common-dir)
case $invoking_common_dir in
  /*) ;;
  *) invoking_common_dir="$root/$invoking_common_dir" ;;
esac
head_before=$(git -C "$root" rev-parse HEAD)
status_before=$(git -C "$root" status --porcelain)
export GIT_DIR="$invoking_git_dir" \
  GIT_WORK_TREE="$root" \
  GIT_INDEX_FILE="$invoking_git_dir/index" \
  GIT_COMMON_DIR="$invoking_common_dir" \
  GIT_NAMESPACE=deployment-facts-regression \
  GIT_OBJECT_DIRECTORY="$invoking_common_dir/objects" \
  GIT_ALTERNATE_OBJECT_DIRECTORIES="$invoking_common_dir/objects"
make_fixture_repo "$fixture/regression-repo"
if output=$(cd "$fixture/regression-repo" && ./scripts/check-deployment-facts.sh --base HEAD 2>&1); then
  pass
else
  fail_case 'an exported repository environment does not break the gate probe' "$output"
fi
sanitize_git_env
if [ "$(git -C "$root" rev-parse HEAD)" = "$head_before" ]; then
  pass
else
  fail_case 'the fixture committed into the invoking worktree' 'HEAD moved'
fi
if [ "$(git -C "$root" status --porcelain)" = "$status_before" ]; then
  pass
else
  fail_case 'the fixture changed the invoking worktree' 'git status differs'
fi

# Mutation proof: skipping the sanitizer with the same variables pointed at a
# disposable checkout must leak the fixture into that checkout, which is what
# turns the regression above red when the sanitizer is removed. The decoy keeps
# the unsanitized run away from the invoking worktree.
decoy="$fixture/decoy-checkout"
mkdir -p "$decoy"
git --git-dir="$decoy/.git" --work-tree="$decoy" init -q
git --git-dir="$decoy/.git" --work-tree="$decoy" config --local user.email test@example.invalid
git --git-dir="$decoy/.git" --work-tree="$decoy" config --local user.name test
printf 'decoy\n' >"$decoy/decoy.txt"
git --git-dir="$decoy/.git" --work-tree="$decoy" add -- decoy.txt
git --git-dir="$decoy/.git" --work-tree="$decoy" commit -qm base
decoy_git_dir=$(git --git-dir="$decoy/.git" --work-tree="$decoy" rev-parse --absolute-git-dir)
decoy_common_dir=$(git --git-dir="$decoy/.git" --work-tree="$decoy" rev-parse --git-common-dir)
case $decoy_common_dir in
  /*) ;;
  *) decoy_common_dir="$decoy/$decoy_common_dir" ;;
esac
decoy_files_before=$(git -C "$decoy" ls-files)
(
  export GIT_DIR="$decoy_git_dir" \
    GIT_WORK_TREE="$decoy" \
    GIT_INDEX_FILE="$decoy_git_dir/index" \
    GIT_COMMON_DIR="$decoy_common_dir" \
    GIT_NAMESPACE=deployment-facts-mutation \
    GIT_OBJECT_DIRECTORY="$decoy_common_dir/objects" \
    GIT_ALTERNATE_OBJECT_DIRECTORIES="$decoy_common_dir/objects"
  make_fixture_repo "$fixture/mutation-repo" keep-git-env
)
if [ "$(git -C "$decoy" ls-files)" = "$decoy_files_before" ]; then
  fail_case 'the unsanitized fixture leaks into the exported checkout' 'the decoy index stayed clean'
else
  pass
fi

if "$script" --help >/dev/null 2>&1; then pass; else fail_case 'help exits 0' 'non-zero'; fi

echo "$checks checks, $failures failure(s)"
[ "$failures" -eq 0 ]
