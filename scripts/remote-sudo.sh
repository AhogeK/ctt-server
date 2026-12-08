#!/usr/bin/env bash
# Run one command through an already-authenticated tmux pane on a remote host.
#
# The pane owns the sudo timestamp; this script never stores a password. Each
# call gets a unique prefix, captures stdout/stderr and the exit status, polls
# once per second, prints the output and removes every temporary file.
set -uo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/remote-sudo.sh --host HOST --pane TARGET --command COMMAND \
         [--workdir DIR] [--label LABEL] [--timeout SECONDS] [--help]

Required:
  --host HOST       ssh host alias or address
  --pane TARGET     tmux pane that already holds a sudo timestamp
  --command CMD     command to run in that pane (normally starts with sudo -n)
Optional:
  --workdir DIR     remote scratch directory (default: /tmp/ctt-remote-sudo)
  --label LABEL     unique call label (default: shell-PID)
  --timeout N       seconds to wait for the status file (default: 120)
EOF
}

host=""
pane=""
command_text=""
workdir="/tmp/ctt-remote-sudo"
label="shell-$$"
timeout=120

while [ $# -gt 0 ]; do
  case "$1" in
    --host)
      [ $# -ge 2 ] || { echo "--host needs a value" >&2; exit 2; }
      host=$2; shift 2 ;;
    --pane)
      [ $# -ge 2 ] || { echo "--pane needs a value" >&2; exit 2; }
      pane=$2; shift 2 ;;
    --command)
      [ $# -ge 2 ] || { echo "--command needs a value" >&2; exit 2; }
      command_text=$2; shift 2 ;;
    --workdir)
      [ $# -ge 2 ] || { echo "--workdir needs a value" >&2; exit 2; }
      workdir=$2; shift 2 ;;
    --label)
      [ $# -ge 2 ] || { echo "--label needs a value" >&2; exit 2; }
      label=$2; shift 2 ;;
    --timeout)
      [ $# -ge 2 ] || { echo "--timeout needs a value" >&2; exit 2; }
      timeout=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

for name in host pane command_text; do
  [ -n "${!name}" ] || { echo "--${name%_text} is required" >&2; exit 2; }
done
case "$host" in
  *[!A-Za-z0-9._@-]*) echo "--host contains unsafe characters" >&2; exit 2 ;;
esac
case "$pane" in
  *[!A-Za-z0-9:._-]*) echo "--pane contains unsafe characters" >&2; exit 2 ;;
esac
case "$workdir" in
  /*) ;;
  *) echo "--workdir must be absolute" >&2; exit 2 ;;
esac
case "$workdir" in
  *[!A-Za-z0-9/._-]*) echo "--workdir contains unsafe characters" >&2; exit 2 ;;
esac
case "$label" in
  *[!A-Za-z0-9._-]*) echo "--label contains unsafe characters" >&2; exit 2 ;;
esac
case "$timeout" in
  ''|*[!0-9]*) echo "--timeout must be a positive integer" >&2; exit 2 ;;
  0) echo "--timeout must be a positive integer" >&2; exit 2 ;;
esac

prefix="$workdir/$label"
cmd_file="$prefix.command"
wrapper_file="$prefix.wrapper"
out_file="$prefix.out"
status_file="$prefix.status"

ssh_cmd() {
  ssh -o BatchMode=yes -o ConnectTimeout=8 "$host" "$1"
}

cleanup() {
  ssh_cmd "rm -f '$cmd_file' '$wrapper_file' '$out_file' '$status_file'" >/dev/null 2>&1 || true
}
trap cleanup EXIT

ssh_cmd "mkdir -p '$workdir'" >/dev/null || exit 1

command_b64=$(printf '%s' "$command_text" | base64 | tr -d '\n')
wrapper=$(cat <<EOF
printf %s '$command_b64' | base64 -d > '$cmd_file'
sh '$cmd_file' > '$out_file' 2>&1
echo \$? > '$status_file'
EOF
)
wrapper_b64=$(printf '%s' "$wrapper" | base64 | tr -d '\n')
ssh_cmd "printf %s '$wrapper_b64' | base64 -d > '$wrapper_file'" >/dev/null || exit 1
ssh_cmd "rm -f '$out_file' '$status_file'" >/dev/null || exit 1

# tmux receives one line. The wrapper path is validated above, so no nested
# quoting is needed here.
ssh_cmd "tmux send-keys -t '$pane' 'sh $wrapper_file' Enter" >/dev/null || exit 1

status=""
i=0
while [ "$i" -lt "$timeout" ]; do
  status=$(ssh_cmd "cat '$status_file' 2>/dev/null || true" 2>/dev/null || true)
  [ -n "$status" ] && break
  i=$((i + 1))
  sleep 1
done
if [ -z "$status" ]; then
  echo "remote-sudo: no status from $host:$pane after ${timeout}s" >&2
  exit 124
fi
case "$status" in
  ''|*[!0-9]*) echo "remote-sudo: invalid status [$status]" >&2; exit 125 ;;
esac

ssh_cmd "cat '$out_file' 2>/dev/null || true"
exit "$status"
