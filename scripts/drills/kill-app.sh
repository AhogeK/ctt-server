#!/usr/bin/env bash
# Fault drill: SIGKILL the application's main process on the Docker host.
#
# What it records in evidence.md:
#   - the container's host PID is proven to belong to it with `docker top`,
#   - the host process receives SIGKILL; an observable exit is 137 and not OOM,
#   - the Compose restart policy brings the container back without an operator
#     command: RestartCount increments and StartedAt changes,
#   - readiness returns 200 UP within the recovery timeout.
#
# `docker kill` is never used: Docker treats it as a manual stop, cancels the
# restart policy, and it therefore cannot prove restart recovery. SIGKILL has to
# reach the host process, which needs root on the Docker host. The drill uses
# local root, passwordless sudo, or the tmux-pane sudo bridge in
# scripts/remote-sudo.sh selected with --remote-sudo-host/--remote-sudo-pane.
# The engine name reported by `docker info` must match the host that receives
# the signal, so a pid is never killed on the wrong machine. When no safe path
# exists the drill records BLOCKED (exit 6), touches nothing, and never claims
# the restart policy was exercised.
#
# Usage: scripts/drills/kill-app.sh [--stack local|staging] [--allow-staging]
#        [--app-container NAME] [--evidence DIR] [--timeout SECS]
#        [--remote-sudo-host HOST --remote-sudo-pane PANE]
#        [--dry-run | --confirm]
# Exit: 0 green/dry-run; 1 red; 2 usage; 3 guard; 4 timeout;
#       5 recovery incomplete; 6 blocked (no safe host SIGKILL path).
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/common.sh
. "$script_dir/lib/common.sh"
# shellcheck source=lib/docker-guards.sh
. "$script_dir/lib/docker-guards.sh"

drill_init kill-app
drill_parse_common_args "$@"
DRILL_REMOTE_SUDO_HOST=${DRILL_REMOTE_SUDO_HOST:-}
DRILL_REMOTE_SUDO_PANE=${DRILL_REMOTE_SUDO_PANE:-}
while [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ]; do
  arg=${DRILL_EXTRA_ARGS[0]}
  DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
  case "$arg" in
    --remote-sudo-host)
      [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ] || drill_usage_error "--remote-sudo-host needs a value"
      DRILL_REMOTE_SUDO_HOST=${DRILL_EXTRA_ARGS[0]}
      DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
      ;;
    --remote-sudo-host=*) DRILL_REMOTE_SUDO_HOST=${arg#*=} ;;
    --remote-sudo-pane)
      [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ] || drill_usage_error "--remote-sudo-pane needs a value"
      DRILL_REMOTE_SUDO_PANE=${DRILL_EXTRA_ARGS[0]}
      DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
      ;;
    --remote-sudo-pane=*) DRILL_REMOTE_SUDO_PANE=${arg#*=} ;;
    *) drill_usage_error "unexpected argument '$arg'" ;;
  esac
done
if { [ -n "$DRILL_REMOTE_SUDO_HOST" ] && [ -z "$DRILL_REMOTE_SUDO_PANE" ]; } ||
  { [ -z "$DRILL_REMOTE_SUDO_HOST" ] && [ -n "$DRILL_REMOTE_SUDO_PANE" ]; }; then
  drill_usage_error "--remote-sudo-host and --remote-sudo-pane must be given together"
fi
drill_require_positive_integer DRILL_RESTART_OBSERVE_TIMEOUT "$DRILL_RESTART_OBSERVE_TIMEOUT"
drill_resolve_stack

app_plan=${DRILL_APP_CONTAINER:-"<auto among: $DRILL_APP_CANDIDATES>"}

if [ "$DRILL_DRY_RUN" = 1 ]; then
  cat <<EOF
DRILL PLAN: kill-app
target stack: $DRILL_STACK
application container: $app_plan
injection: SIGKILL the container's main host PID after proving it with docker top
  host path: local root, passwordless sudo, or --remote-sudo-host/--remote-sudo-pane
  docker kill is a manual stop that cancels the restart policy; it is never used
  no safe path -> BLOCKED (exit 6), nothing is killed
guards: allow-listed name, Compose project ownership, production-marker refusal,
        non-production datasource and profile, sandbox SMTP host, and a
        restartable policy (always, unless-stopped or on-failure)
steps:
  1. record docker inspect RestartCount and StartedAt
  2. match the Docker engine name to the host that will receive the signal
  3. prove {{.State.Pid}} appears in docker top for the container
  4. SIGKILL that host PID (never docker kill)
  5. within ${DRILL_RESTART_OBSERVE_TIMEOUT}s: RestartCount > before (the restart policy acted)
     within ${DRILL_RECOVERY_TIMEOUT}s: GET http://127.0.0.1:<MANAGEMENT_PORT>/actuator/health/readiness -> 200 UP
     verify StartedAt changed and OOMKilled=false
  6. if the container is not running, docker start it and record that the policy
     did not act (red result, recovery still completed)
evidence: $DRILL_EVIDENCE_ROOT/kill-app/<UTC>-<pid>/{evidence.md,logs/}
exit: 0 green, 1 red, 2 usage, 3 guard refusal (nothing touched), 4 timeout,
      5 injected but recovery incomplete, 6 blocked (no safe host SIGKILL path)
EOF
  exit 0
fi

drill_require_execution
drill_require_tool docker curl
guard_require_docker
guard_pick_app
guard_container "$DRILL_APP" "application"
guard_app_environment "$DRILL_APP"

restart_policy=$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$DRILL_APP" 2>/dev/null || true)
case "$restart_policy" in
  always | unless-stopped | on-failure) ;;
  *)
    drill_red_now "container $DRILL_APP has restart policy '${restart_policy:-none}'; SIGKILL cannot prove restart recovery"
    ;;
esac
drill_record "- Compose restart policy: $restart_policy"

docker_engine=$(docker info -f '{{.Name}}' 2>/dev/null | head -n 1 || true)
docker_engine=$(printf '%s' "$docker_engine" | tr -d '[:space:]')
docker_engine=${docker_engine%%.*}

DRILL_HOST_KILL_MODE=none
DRILL_HOST_KILL_BLOCKED=
DRILL_REMOTE_SUDO_LABEL="kill-app-$DRILL_RUN_ID"

remote_sudo_run() {
  timeout "$DRILL_COMMAND_TIMEOUT" bash "$DRILL_ROOT/scripts/remote-sudo.sh" \
    --host "$DRILL_REMOTE_SUDO_HOST" --pane "$DRILL_REMOTE_SUDO_PANE" \
    --label "$DRILL_REMOTE_SUDO_LABEL" --timeout "$DRILL_COMMAND_TIMEOUT" \
    --command "$1"
}

host_kill_pid() {
  local pid=$1
  case "$DRILL_HOST_KILL_MODE" in
    root) timeout "$DRILL_COMMAND_TIMEOUT" kill -9 "$pid" ;;
    sudo) timeout "$DRILL_COMMAND_TIMEOUT" sudo -n kill -9 "$pid" ;;
    remote-sudo) remote_sudo_run "sudo -n kill -9 $pid" ;;
    *) return 1 ;;
  esac
}

# Resolve a path that can deliver SIGKILL to the engine's host process, and
# prove the path runs on the engine's host. A pid from a remote engine must
# never be signalled by the local machine: the same number may belong to an
# unrelated local process.
resolve_host_kill() {
  local local_name remote_name
  if [ -n "$DRILL_REMOTE_SUDO_HOST" ]; then
    if [ ! -f "$DRILL_ROOT/scripts/remote-sudo.sh" ]; then
      DRILL_HOST_KILL_BLOCKED="scripts/remote-sudo.sh is missing"
      return 0
    fi
    remote_name=$(remote_sudo_run 'hostname' 2>>"$DRILL_LOG_DIR/host-kill-path.log" || true)
    remote_name=$(printf '%s' "$remote_name" | head -n 1 | tr -d '[:space:]')
    remote_name=${remote_name%%.*}
    if [ -z "$docker_engine" ] || [ "$remote_name" != "$docker_engine" ]; then
      DRILL_HOST_KILL_BLOCKED="--remote-sudo-host '${DRILL_REMOTE_SUDO_HOST}' reports hostname '${remote_name:-unknown}', not the Docker engine '${docker_engine:-unknown}'"
      return 0
    fi
    DRILL_HOST_KILL_MODE=remote-sudo
    return 0
  fi

  local_name=$(uname -n 2>/dev/null || hostname 2>/dev/null || true)
  local_name=$(printf '%s' "$local_name" | head -n 1 | tr -d '[:space:]')
  local_name=${local_name%%.*}
  if [ -z "$docker_engine" ] || [ "$local_name" != "$docker_engine" ]; then
    DRILL_HOST_KILL_BLOCKED="the Docker engine '${docker_engine:-unknown}' is not this host '${local_name:-unknown}'; pass --remote-sudo-host/--remote-sudo-pane"
    return 0
  fi
  if [ "$(id -u)" -eq 0 ]; then
    DRILL_HOST_KILL_MODE=root
  elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    DRILL_HOST_KILL_MODE=sudo
  else
    DRILL_HOST_KILL_BLOCKED="no local root and no passwordless sudo on the Docker host"
  fi
}

drill_step "preflight: resolve a safe host SIGKILL path"
drill_record "- Docker engine: ${docker_engine:-unknown}"
resolve_host_kill
if [ "$DRILL_HOST_KILL_MODE" = none ]; then
  drill_record "BLOCKED: $DRILL_HOST_KILL_BLOCKED"
  drill_record "BLOCKED: docker kill is a manual stop in Docker; it cancels the restart policy and is not restart-policy proof"
  drill_finish "$DRILL_EXIT_BLOCKED" BLOCKED "no safe host SIGKILL path; the restart policy was not exercised"
fi
drill_record "- host SIGKILL path: $DRILL_HOST_KILL_MODE"

DRILL_INJECTED=0
DRILL_RESTARTS_BEFORE=
DRILL_STARTED_BEFORE=

drill_cleanup() {
  if [ "$DRILL_INJECTED" = 1 ] && ! container_running "$DRILL_APP"; then
    drill_record "cleanup: starting $DRILL_APP"
    timeout "$DRILL_COMMAND_TIMEOUT" docker start "$DRILL_APP" \
      >>"$DRILL_LOG_DIR/cleanup.log" 2>&1 ||
      drill_record "cleanup: docker start $DRILL_APP failed; start it manually"
  fi
}

drill_step "baseline: the application is ready and running"
if ! wait_http "baseline-readiness" "$DRILL_APP_READINESS_URL" 30 200 '"status":"UP"'; then
  drill_red_now "the application was not ready before the drill; nothing was killed"
fi
DRILL_RESTARTS_BEFORE=$(container_restarts "$DRILL_APP")
DRILL_STARTED_BEFORE=$(container_started_at "$DRILL_APP")
drill_record "- restarts before: $DRILL_RESTARTS_BEFORE, started at $DRILL_STARTED_BEFORE"

drill_step "injection: SIGKILL the application's main host process"
host_pid=$(docker inspect -f '{{.State.Pid}}' "$DRILL_APP" 2>/dev/null || true)
case "$host_pid" in
  '' | 0 | *[!0-9]*) drill_red_now "cannot read the host PID of $DRILL_APP; nothing was killed" ;;
esac
if ! run_logged "docker-top" 30 docker top "$DRILL_APP"; then
  drill_red_now "docker top $DRILL_APP failed; cannot prove PID $host_pid belongs to the container"
fi
if ! awk -v pid="$host_pid" 'NR > 1 && $2 == pid { found = 1 } END { exit !found }' \
  "$DRILL_LOG_DIR/docker-top.log"; then
  drill_red_now "host PID $host_pid does not appear in docker top for $DRILL_APP; nothing was killed"
fi
# Re-read immediately before the signal: a restart between the proof and the
# kill would leave host PID reassigned to an unrelated process.
host_pid_now=$(docker inspect -f '{{.State.Pid}}' "$DRILL_APP" 2>/dev/null || true)
if [ "$host_pid_now" != "$host_pid" ]; then
  drill_red_now "the container changed its host PID while the drill was verifying it; nothing was killed"
fi
kill_rc=0
DRILL_INJECTED=1
host_kill_pid "$host_pid" >>"$DRILL_LOG_DIR/kill-app-host.log" 2>&1 || kill_rc=$?
ev "- host SIGKILL ($DRILL_HOST_KILL_MODE) of PID $host_pid -> exit $kill_rc (logs/kill-app-host.log)"
if [ "$kill_rc" -ne 0 ]; then
  drill_red_now "host SIGKILL of PID $host_pid failed (exit $kill_rc); the restart policy was not exercised"
fi
drill_record "- SIGKILL delivered to host PID $host_pid via $DRILL_HOST_KILL_MODE"

observation_rc=0
kill_red_reason=
state_after_kill=$(docker inspect -f '{{.State.Status}}|{{.State.ExitCode}}|{{.State.OOMKilled}}' "$DRILL_APP" 2>/dev/null || true)
kill_state= kill_exit= kill_oom=
IFS='|' read -r kill_state kill_exit kill_oom <<<"$state_after_kill"
drill_record "- state immediately after the kill: status=${kill_state:-unknown} exit=${kill_exit:-unknown} oom=${kill_oom:-unknown}"
if [ "$kill_oom" = true ]; then
  drill_record "RED: the container reports OOMKilled=true; this drill must only exercise SIGKILL"
  observation_rc=$DRILL_EXIT_RED
  kill_red_reason="OOMKilled=true"
fi
case "$kill_state" in
  exited | dead)
    if [ "$kill_exit" != 137 ]; then
      drill_record "RED: the killed container exited $kill_exit, expected SIGKILL exit 137"
      [ "$observation_rc" -ne 0 ] || observation_rc=$DRILL_EXIT_RED
      kill_red_reason=${kill_red_reason:-"exit $kill_exit instead of SIGKILL exit 137"}
    fi
    ;;
  running | restarting)
    drill_record "- the container had already restarted; the kill exit code is not observable"
    ;;
esac

drill_step "observation: the restart policy restarts the container"
restart_observed=0
start_seconds=$SECONDS
while :; do
  restarts_now=$(container_restarts "$DRILL_APP")
  if [ -n "$restarts_now" ] && [ "$restarts_now" -gt "$DRILL_RESTARTS_BEFORE" ] 2>/dev/null; then
    restart_observed=1
    drill_record "- RestartCount after the kill: $restarts_now (was $DRILL_RESTARTS_BEFORE)"
    break
  fi
  if [ $((SECONDS - start_seconds)) -ge "$DRILL_RESTART_OBSERVE_TIMEOUT" ]; then
    drill_record "- RestartCount did not increment within ${DRILL_RESTART_OBSERVE_TIMEOUT}s (last: ${restarts_now:-unknown})"
    break
  fi
  sleep 2
done

recovery_rc=0
if [ "$restart_observed" = 1 ]; then
  # The policy acted. A container still restarting is settling, not stopped:
  # wait for the state instead of masking it with a manual start.
  if ! wait_container_state "$DRILL_APP" '{{.State.Status}}' running "$DRILL_RECOVERY_TIMEOUT" \
    "restarted container running"; then
    drill_record "RED: the container did not settle into running after the restart policy acted; not starting it manually"
    recovery_rc=$DRILL_EXIT_RECOVERY
    kill_red_reason=${kill_red_reason:-"the container did not settle into running after the restart policy acted"}
  fi
  DRILL_INJECTED=0
else
  [ "$observation_rc" -ne 0 ] || observation_rc=$DRILL_EXIT_RED
  kill_red_reason=${kill_red_reason:-"the restart policy did not restart the container"}
  if ! container_running "$DRILL_APP"; then
    drill_record "recovery: the restart policy did not restart the container; starting it explicitly"
    if run_logged "recover-start-app" 60 docker start "$DRILL_APP"; then
      DRILL_INJECTED=0
    else
      recovery_rc=$DRILL_EXIT_RECOVERY
    fi
  else
    DRILL_INJECTED=0
  fi
fi

if [ "$recovery_rc" = 0 ]; then
  wait_http "readiness-after-kill" "$DRILL_APP_READINESS_URL" "$DRILL_RECOVERY_TIMEOUT" \
    200 '"status":"UP"' || {
    wait_rc=$?
    [ "$observation_rc" -ne 0 ] || observation_rc=$wait_rc
    kill_red_reason=${kill_red_reason:-"readiness did not return 200 UP after recovery"}
  }
  drill_record "- restarts after: $(container_restarts "$DRILL_APP"), started at $(container_started_at "$DRILL_APP")"
  if [ "$(container_started_at "$DRILL_APP")" = "$DRILL_STARTED_BEFORE" ]; then
    drill_record "RED: StartedAt did not change; the container may not have restarted"
    [ "$observation_rc" -ne 0 ] || observation_rc=$DRILL_EXIT_RED
    kill_red_reason=${kill_red_reason:-"StartedAt did not change"}
  fi
fi

kill_detail="host-pid=$host_pid, oom=${kill_oom:-unknown}"
case "$kill_state" in
  exited | dead) kill_detail="$kill_detail, exit=$kill_exit" ;;
  running | restarting) kill_detail="$kill_detail, exit not observed after restart" ;;
  *) kill_detail="$kill_detail, state=${kill_state:-unknown}" ;;
esac

if [ "$recovery_rc" -ne 0 ]; then
  drill_finish "$DRILL_EXIT_RECOVERY" RED "${kill_red_reason:-the application did not come back}; operator action is required"
elif [ "$observation_rc" -ne 0 ]; then
  drill_finish "$observation_rc" RED "${kill_red_reason:-SIGKILL recovery did not meet the contract}; see logs"
else
  drill_finish 0 green "host SIGKILL accepted ($kill_detail), Compose restart policy recovered, readiness 200 UP"
fi
