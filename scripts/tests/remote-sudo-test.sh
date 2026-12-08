#!/usr/bin/env bash
# Behaviour tests for scripts/remote-sudo.sh without a real host or tmux.
set -uo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
script="$root/scripts/remote-sudo.sh"
failures=0
checks=0
pass() { checks=$((checks + 1)); }
fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s — %s\n' "$1" "$2" >&2
}
expect_failure() {
  local label=$1
  shift
  set +e
  "$@" >/dev/null 2>&1
  local status=$?
  set -e
  case "$status" in
    0|127) fail "$label" "unexpected exit $status" ;;
    *) pass ;;
  esac
}

[ -x "$script" ] && pass || fail 'remote-sudo script is executable' 'missing'
expect_failure 'missing --host is refused' "$script" --pane p:0.0 --command true
expect_failure 'missing --pane is refused' "$script" --host h --command true
expect_failure 'missing --command is refused' "$script" --host h --pane p:0.0
expect_failure 'unsafe pane is refused' \
  "$script" --host h --pane 'a;rm' --command true
expect_failure 'timeout must be numeric' \
  "$script" --host h --pane p:0.0 --command true --timeout abc

fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/bin"
cat >"$fixture/bin/ssh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$RS_SSH_LOG"
remote=$RS_REMOTE_DIR
for arg in "$@"; do
  case "$arg" in
    -o|BatchMode=yes|ConnectTimeout=8) continue ;;
  esac
  cmd=$arg
done
case "$cmd" in
  *"mkdir -p"*) mkdir -p "$remote"; exit 0 ;;
  *"base64 -d >"*)
    payload=$(printf '%s\n' "$cmd" | sed -n "s/.*printf %s '\([^']*\)'.*/\1/p")
    out=$(printf '%s\n' "$cmd" | sed -n "s/.*> '\([^']*\)'.*/\1/p")
    name=$(basename "$out")
    printf '%s' "$payload" | base64 -d >"$remote/$name"
    exit 0 ;;
  *"rm -f"*) exit 0 ;;
  *"tmux send-keys"*)
    sh "$remote/test-call.wrapper" >"$remote/test-call.out" 2>&1
    printf '%s\n' "$?" >"$remote/test-call.status"
    exit 0 ;;
  *test-call.status*) cat "$remote/test-call.status" 2>/dev/null || true; exit 0 ;;
  *test-call.out*) cat "$remote/test-call.out" 2>/dev/null || true; exit 0 ;;
esac
exit 0
EOF
chmod +x "$fixture/bin/ssh"

out=$(PATH="$fixture/bin:$PATH" RS_SSH_LOG="$fixture/ssh.log" \
  RS_REMOTE_DIR="$fixture/remote" "$script" \
  --host test-host --pane 'ctt-sudo:0.0' --workdir "$fixture/remote" \
  --label test-call --command 'echo remote-sudo-ok' 2>&1)
status=$?
assert_eq() {
  if [ "$2" = "$3" ]; then pass; else fail "$1" "expected [$2], got [$3]"; fi
}
assert_eq 'successful remote command exits zero' 0 "$status"
case "$out" in
  *remote-sudo-ok*) pass ;;
  *) fail 'remote command output is forwarded' "$out" ;;
esac
if grep -F "tmux send-keys -t 'ctt-sudo:0.0'" "$fixture/ssh.log" >/dev/null; then
  pass
else
  fail 'the command reaches the requested pane' "$(cat "$fixture/ssh.log")"
fi

printf '\n%d checks, %d failure(s)\n' "$checks" "$failures"
[ "$failures" -eq 0 ]
