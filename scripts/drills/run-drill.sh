#!/usr/bin/env bash
# Entrypoint for the P5.3 fault drills.
#
# Usage: scripts/drills/run-drill.sh <drill|all> [flags]
#
#   stop-db            stop the PostgreSQL container, prove degraded readiness
#   stop-redis         stop the Redis container, prove degraded readiness
#   kill-app           host SIGKILL the application process, prove the restart policy
#   disk-full          fill a bounded loopback filesystem, prove the host is safe
#   outbox-stuck       reproduce an undated mail backlog, prove its detection
#   frpc-disconnect    host-only: stop the frp client and prove tunnel recovery
#   all                dry-run every drill (validation only; never executes)
#
# Flags are the drill's own; each script documents them with --help. Common
# flags: --dry-run, --confirm, --stack local|staging, --allow-staging,
# --app-container NAME, --evidence DIR, --timeout SECS.
#
# Exit codes are the drill's: 0 green/dry-run, 1 red, 2 usage, 3 guard refusal,
# 4 timeout/interrupted, 5 injected but recovery incomplete, 6 blocked (no safe
# host SIGKILL path; nothing was touched).
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)

usage() {
  awk 'NR >= 2 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "$0"
}

[ $# -ge 1 ] || {
  usage >&2
  exit 2
}

drill=$1
shift

case "$drill" in
  stop-db | stop-redis | kill-app | disk-full | outbox-stuck | frpc-disconnect)
    exec "$script_dir/$drill.sh" "$@"
    ;;
  all)
    for arg in "$@"; do
      if [ "$arg" = --dry-run ]; then
        dry_run=1
      fi
      if [ "$arg" = --confirm ]; then
        confirm=1
      fi
    done
    if [ "${dry_run:-0}" != 1 ]; then
      printf 'DRILL: usage error: "all" is a dry-run/validation target; run each drill individually with --confirm\n' >&2
      exit 2
    fi
    if [ "${confirm:-0}" = 1 ]; then
      printf 'DRILL: usage error: "all" cannot be combined with --confirm\n' >&2
      exit 2
    fi
    rc=0
    for name in stop-db stop-redis kill-app disk-full outbox-stuck frpc-disconnect; do
      printf '\n=== %s ===\n' "$name"
      "$script_dir/$name.sh" "$@" || rc=$?
    done
    exit "$rc"
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    printf 'unknown drill: %s\n' "$drill" >&2
    usage >&2
    exit 2
    ;;
esac
