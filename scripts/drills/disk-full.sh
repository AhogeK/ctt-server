#!/usr/bin/env bash
# Fault drill: fill a bounded filesystem and prove the host stays healthy.
#
# This drill never writes to the host root filesystem. It creates a private
# 32 MiB image under the temporary directory, formats it as ext4, mounts it on
# a throwaway directory, and fills the loop-backed filesystem until the kernel
# returns ENOSPC. The host root is only measured, before and after, so the
# evidence shows the drill stayed inside its bound and the application's
# readiness was not affected.
#
# What it records in evidence.md:
#   - the mounted source is a loop device, not a host path,
#   - a write fails with ENOSPC on the scratch filesystem,
#   - host root free space changes by no more than the bounded image plus
#     metadata, and stays above the configured floor,
#   - readiness and liveness stay 200 UP; the Docker daemon still answers,
#   - the mount, loop device, image and directory are removed on every exit.
#
# Requires Linux with root or passwordless sudo, and e2fsprogs.
#
# Usage: scripts/drills/disk-full.sh [--stack local|staging] [--allow-staging]
#        [--app-container NAME] [--size-mb N] [--min-host-free-mib N]
#        [--evidence DIR] [--timeout SECS] [--dry-run | --confirm]
# Exit: 0 green/dry-run; 1 red; 2 usage; 3 guard; 4 timeout; 5 cleanup incomplete.
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/common.sh
. "$script_dir/lib/common.sh"
# shellcheck source=lib/docker-guards.sh
. "$script_dir/lib/docker-guards.sh"

drill_init disk-full
drill_parse_common_args "$@"

drill_size_mb=32
drill_min_free_mib=$DRILL_DISK_MIN_HOST_FREE_MIB
while [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ]; do
  arg=${DRILL_EXTRA_ARGS[0]}
  DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
  case "$arg" in
    --size-mb)
      [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ] || drill_usage_error "--size-mb needs a value"
      drill_size_mb=${DRILL_EXTRA_ARGS[0]}
      DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
      ;;
    --size-mb=*) drill_size_mb=${arg#*=} ;;
    --min-host-free-mib)
      [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ] || drill_usage_error "--min-host-free-mib needs a value"
      drill_min_free_mib=${DRILL_EXTRA_ARGS[0]}
      DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
      ;;
    --min-host-free-mib=*) drill_min_free_mib=${arg#*=} ;;
    *) drill_usage_error "unexpected argument '$arg'" ;;
  esac
done
case "$drill_size_mb" in
  '' | *[!0-9]*) drill_usage_error "--size-mb needs a positive integer" ;;
esac
case "$drill_min_free_mib" in
  '' | *[!0-9]*) drill_usage_error "--min-host-free-mib needs a positive integer" ;;
esac
case "$DRILL_DISK_MAX_SIZE_MIB" in
  '' | *[!0-9]*) drill_usage_error "DRILL_DISK_MAX_SIZE_MIB is not numeric" ;;
esac
case "$DRILL_DISK_MIN_HOST_FREE_MIB" in
  '' | *[!0-9]*) drill_usage_error "DRILL_DISK_MIN_HOST_FREE_MIB is not numeric" ;;
esac
[ "$drill_size_mb" -ge 8 ] || drill_usage_error "--size-mb must be at least 8"
[ "$drill_size_mb" -le "$DRILL_DISK_MAX_SIZE_MIB" ] ||
  drill_usage_error "--size-mb must not exceed the hard cap of ${DRILL_DISK_MAX_SIZE_MIB}"
[ "$drill_min_free_mib" -ge "$DRILL_DISK_MIN_HOST_FREE_MIB" ] ||
  drill_usage_error "--min-host-free-mib cannot be lowered below the ${DRILL_DISK_MIN_HOST_FREE_MIB} MiB hard floor"
drill_resolve_stack

app_plan=${DRILL_APP_CONTAINER:-"<auto among: $DRILL_APP_CANDIDATES>"}

if [ "$DRILL_DRY_RUN" = 1 ]; then
  cat <<EOF
DRILL PLAN: disk-full
target stack: $DRILL_STACK
application container: $app_plan
bounded filesystem: ${drill_size_mb} MiB image (hard cap ${DRILL_DISK_MAX_SIZE_MIB} MiB) under \${TMPDIR:-/tmp}, mounted with -o loop
host floor: at least ${drill_min_free_mib} MiB free on / before and after (absolute floor ${DRILL_DISK_MIN_HOST_FREE_MIB} MiB; the flag may only raise it)
host root is only measured, never filled: the ENOSPC is produced on the loopback image
guards: Linux, root or passwordless sudo, loop/mount tooling, app allow-list and
        Compose project ownership, production-marker refusal
steps:
  1. df -Pm / (before); GET readiness -> 200 UP
  2. mktemp image; truncate -s ${drill_size_mb}M; mkfs.ext4; mktemp -d; mount -o loop,noatime
  3. confirm findmnt reports /dev/loop* as the source
  4. write the fill in 4 MiB chunks; after each chunk, abort if host root free
     falls below the floor; expect "No space left on device" from the fill or
     from a final 1 MiB overflow write
  5. df on the scratch mount (0 MiB free) and df -Pm / (bounded delta)
  6. GET readiness and liveness -> 200 UP; docker info answers
  7. remove the fill file, umount (retry once), delete the image and directory
evidence: $DRILL_EVIDENCE_ROOT/disk-full/<UTC>-<pid>/{evidence.md,logs/}
exit: 0 green, 1 red, 2 usage, 3 guard refusal (nothing touched), 4 timeout,
      5 cleanup incomplete
EOF
  exit 0
fi

drill_require_execution
[ "$(uname -s)" = Linux ] ||
  drill_refuse "disk-full mounts a loopback ext4 image and requires Linux"
drill_require_tool docker curl df awk dd truncate mkfs.ext4 mount umount findmnt mktemp mountpoint
guard_require_docker
guard_pick_app
guard_container "$DRILL_APP" "application"
guard_app_environment "$DRILL_APP"

SUDO=()
if [ "$(id -u)" -ne 0 ]; then
  command -v sudo >/dev/null 2>&1 || drill_refuse "root or passwordless sudo is required"
  sudo -n true 2>/dev/null ||
    drill_refuse "passwordless sudo is required so a loop mount can be created and removed"
  SUDO=(sudo -n)
fi

DRILL_IMAGE=
DRILL_MOUNT_DIR=
DRILL_MOUNTED=0

drill_cleanup() {
  local rc=0 attempt
  if [ "$DRILL_MOUNTED" = 1 ] && [ -n "$DRILL_MOUNT_DIR" ]; then
    rm -f "$DRILL_MOUNT_DIR/fill" "$DRILL_MOUNT_DIR/overflow" 2>/dev/null || true
    for attempt in 1 2; do
      if "${SUDO[@]}" umount "$DRILL_MOUNT_DIR" >>"$DRILL_LOG_DIR/cleanup.log" 2>&1; then
        DRILL_MOUNTED=0
        rc=0
        break
      fi
      if ! mountpoint -q "$DRILL_MOUNT_DIR"; then
        DRILL_MOUNTED=0
        rc=0
        break
      fi
      rc=1
      sleep 1
    done
    if [ "$DRILL_MOUNTED" = 1 ]; then
      drill_record "cleanup: umount failed twice; leaving $DRILL_MOUNT_DIR mounted and $DRILL_IMAGE in place"
      return 1
    fi
  fi
  if [ -n "$DRILL_MOUNT_DIR" ] && [ -d "$DRILL_MOUNT_DIR" ]; then
    rmdir "$DRILL_MOUNT_DIR" 2>/dev/null || rc=1
  fi
  if [ -n "$DRILL_IMAGE" ] && [ -f "$DRILL_IMAGE" ]; then
    rm -f "$DRILL_IMAGE" 2>/dev/null || rc=1
  fi
  if [ "$rc" = 0 ]; then
    drill_record "cleanup: mount, loop image and scratch directory removed"
  else
    drill_record "cleanup: incomplete; inspect $DRILL_IMAGE and $DRILL_MOUNT_DIR"
  fi
  return "$rc"
}

host_free_mib() {
  df -Pm / | awk 'NR == 2 { print $4 }'
}

drill_step "baseline: host headroom and application readiness"
free_before=$(host_free_mib)
drill_record "- host root free before: ${free_before} MiB (floor ${drill_min_free_mib} MiB)"
if [ -z "$free_before" ] || [ "$free_before" -lt "$drill_min_free_mib" ]; then
  drill_refuse "host root has ${free_before:-unknown} MiB free, below the ${drill_min_free_mib} MiB floor"
fi
if ! wait_http "baseline-readiness" "$DRILL_APP_READINESS_URL" 30 200 '"status":"UP"'; then
  drill_red_now "the application was not ready before the drill; nothing was filled"
fi

drill_step "setup: create and mount a bounded loopback filesystem"
DRILL_IMAGE=$(mktemp "${TMPDIR:-/tmp}/ctt-drill-disk-XXXXXX.img") ||
  drill_red_now "mktemp could not create the image"
DRILL_MOUNT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/ctt-drill-mnt-XXXXXX") ||
  drill_red_now "mktemp could not create the mount directory"
run_logged "image-truncate" 30 truncate -s "${drill_size_mb}M" "$DRILL_IMAGE" ||
  drill_red_now "could not truncate the image"
run_logged "image-mkfs" 120 mkfs.ext4 -q -F "$DRILL_IMAGE" ||
  drill_red_now "mkfs.ext4 failed"
DRILL_MOUNTED=1
if ! "${SUDO[@]}" mount -o loop,noatime "$DRILL_IMAGE" "$DRILL_MOUNT_DIR" \
  >>"$DRILL_LOG_DIR/image-mount.log" 2>&1; then
  DRILL_MOUNTED=0
  drill_red_now "mount -o loop failed"
fi
mount_source=$(findmnt -n -o SOURCE --target "$DRILL_MOUNT_DIR" 2>/dev/null || true)
drill_record "- scratch mount source: ${mount_source:-unknown}"
case "$mount_source" in
  /dev/loop*) ;;
  *) drill_red_now "the scratch mount is not backed by a loop device ('$mount_source')" ;;
esac

drill_step "injection: fill the scratch filesystem until ENOSPC (host floor enforced)"
fill_log="$DRILL_LOG_DIR/fill-dd.log"
: >"$fill_log"
: >"$DRILL_LOG_DIR/overflow-dd.log"
fill_rc=0
written=0
host_floor_breached=0
while [ "$written" -lt "$drill_size_mb" ]; do
  chunk=4
  remaining=$((drill_size_mb - written))
  [ "$chunk" -gt "$remaining" ] && chunk=$remaining
  printf '$ dd if=/dev/zero bs=1M count=%s >> %s/fill\n' "$chunk" "$DRILL_MOUNT_DIR" >>"$fill_log"
  if ! timeout "$DRILL_COMMAND_TIMEOUT" dd if=/dev/zero bs=1M count="$chunk" \
    >>"$DRILL_MOUNT_DIR/fill" 2>>"$fill_log"; then
    fill_rc=1
    break
  fi
  written=$((written + chunk))
  free_now=$(host_free_mib)
  if [ -z "$free_now" ] || [ "$free_now" -lt "$drill_min_free_mib" ]; then
    host_floor_breached=1
    drill_record "- ABORT: host root free ${free_now:-unknown} MiB fell below the ${drill_min_free_mib} MiB floor after ${written} MiB"
    break
  fi
done
drill_record "- fill wrote ${written} MiB; dd exit: $fill_rc; host floor breached: $host_floor_breached"
overflow_rc=0
enospc_observed=0
if [ "$host_floor_breached" = 1 ]; then
  drill_record "- RED: fill aborted at the host floor instead of the scratch ENOSPC"
else
  timeout "$DRILL_COMMAND_TIMEOUT" dd if=/dev/zero of="$DRILL_MOUNT_DIR/overflow" bs=1M count=1 \
    2>>"$DRILL_LOG_DIR/overflow-dd.log" || overflow_rc=$?
  if grep -q "No space left on device" "$fill_log" "$DRILL_LOG_DIR/overflow-dd.log" 2>/dev/null; then
    enospc_observed=1
    drill_record "- kernel reported ENOSPC on the scratch filesystem"
  else
    drill_record "- RED: no ENOSPC reported (fill exit $fill_rc, overflow exit $overflow_rc)"
  fi
fi
scratch_free=$(df -Pm "$DRILL_MOUNT_DIR" | awk 'NR == 2 { print $4 }')
drill_record "- scratch free after fill: ${scratch_free:-unknown} MiB"
if [ -z "$scratch_free" ] || [ "$scratch_free" -gt 1 ]; then
  drill_record "- RED: the scratch filesystem still reports ${scratch_free:-unknown} MiB free"
fi
if [ "$enospc_observed" = 1 ] && { [ -z "$scratch_free" ] || [ "$scratch_free" -gt 1 ]; }; then
  enospc_observed=0
  drill_record "- RED: ENOSPC was reported but the scratch filesystem is not full"
fi

drill_step "observation: the host and the application are unaffected"
free_after=$(host_free_mib)
drill_record "- host root free after: ${free_after:-unknown} MiB"
bounded=1
if [ "$host_floor_breached" = 1 ] || [ -z "$free_after" ] ||
  [ "$free_after" -lt "$drill_min_free_mib" ]; then
  bounded=0
elif [ $((free_before - free_after)) -gt $((drill_size_mb + 96)) ]; then
  bounded=0
fi
if [ "$bounded" != 1 ]; then
  drill_record "- RED: host free space left the bounded image budget or its floor"
fi
observation_rc=0
if ! wait_http "readiness-disk-full-scratch" "$DRILL_APP_READINESS_URL" 30 200 '"status":"UP"'; then
  observation_rc=$?
fi
if ! wait_http "liveness-disk-full-scratch" "$DRILL_APP_LIVENESS_URL" 15 200 '"status":"UP"'; then
  [ "$observation_rc" -ne 0 ] || observation_rc=$?
fi
if ! docker info >/dev/null 2>&1; then
  drill_record "- RED: docker info failed while the scratch filesystem was full"
  [ "$observation_rc" -ne 0 ] || observation_rc=$DRILL_EXIT_RED
fi

drill_step "recovery: remove the fill, unmount and delete the image"
cleanup_rc=0
drill_cleanup || cleanup_rc=$?
if [ "$cleanup_rc" -ne 0 ]; then
  drill_finish "$DRILL_EXIT_RECOVERY" RED "scratch filesystem cleanup incomplete"
elif [ "$enospc_observed" != 1 ] || [ "$bounded" != 1 ] || [ "$observation_rc" -ne 0 ]; then
  drill_finish "$DRILL_EXIT_RED" RED "bounded filesystem drill did not meet the contract; see logs"
else
  drill_finish 0 green "loopback ext4 filled to ENOSPC, host stayed above its floor, app and daemon healthy, scratch removed"
fi
