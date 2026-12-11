#!/usr/bin/env bash
# Fault drill: SIGKILL the application container.
#
# What it records in evidence.md:
#   - the container is killed with SIGKILL (exit 137, not an OOM kill),
#   - the Compose restart policy brings it back without an operator command,
#   - RestartCount increments and StartedAt changes,
#   - readiness returns 200 UP within the recovery timeout.
#
# The drill never stops the container through Compose: a stopped container is
# not restarted by a restart policy, which would drill the wrong behaviour.
#
# Usage: scripts/drills/kill-app.sh [--stack local|staging] [--allow-staging]
#        [--app-container NAME] [--evidence DIR] [--timeout SECS]
#        [--dry-run | --confirm]
# Exit: 0 green/dry-run; 1 red; 2 usage; 3 guard; 4 timeout; 5 recovery incomplete.
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/common.sh
. "$script_dir/lib/common.sh"
# shellcheck source=lib/docker-guards.sh
. "$script_dir/lib/docker-guards.sh"

drill_init kill-app
drill_parse_common_args "$@"
if [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ]; then
  drill_usage_error "unexpected argument '${DRILL_EXTRA_ARGS[0]}'"
fi
drill_resolve_stack

app_plan=${DRILL_APP_CONTAINER:-"<auto among: $DRILL_APP_CANDIDATES>"}

if [ "$DRILL_DRY_RUN" = 1 ]; then
  cat <<EOF
DRILL PLAN: kill-app
target stack: $DRILL_STACK
application container: $app_plan
guards: allow-listed name, Compose project ownership, production-marker refusal,
        non-production datasource and profile, sandbox SMTP host
steps:
  1. record docker inspect RestartCount and StartedAt
  2. docker kill --signal=KILL $app_plan
  3. within 60s: RestartCount > before (the restart policy acted)
     within ${DRILL_RECOVERY_TIMEOUT}s: GET http://127.0.0.1:<MANAGEMENT_PORT>/actuator/health/readiness -> 200 UP
     verify StartedAt changed and OOMKilled=false
  4. if the container is not running, docker start it and record that the policy
     did not act (red result, recovery still completed)
evidence: $DRILL_EVIDENCE_ROOT/kill-app/<UTC>-<pid>/{evidence.md,logs/}
exit: 0 green, 1 red, 2 usage, 3 guard refusal (nothing touched), 4 timeout,
      5 injected but recovery incomplete
EOF
  exit 0
fi

drill_require_execution
drill_require_tool docker curl
guard_require_docker
guard_pick_app
guard_container "$DRILL_APP" "application"
guard_app_environment "$DRILL_APP"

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

drill_step "injection: SIGKILL the application container"
# Arm recovery before the kill: if the signal is delivered but the process
# table is mid-restart, the EXIT trap must still leave a running container.
DRILL_INJECTED=1
if ! run_logged "kill-app" 30 docker kill --signal=KILL "$DRILL_APP"; then
  drill_red_now "docker kill -s KILL $DRILL_APP failed; nothing was restarted"
fi
observation_rc=0
state_after_kill=$(docker inspect -f '{{.State.Status}}|{{.State.ExitCode}}|{{.State.OOMKilled}}' "$DRILL_APP" 2>/dev/null || true)
kill_state= kill_exit= kill_oom=
IFS='|' read -r kill_state kill_exit kill_oom <<<"$state_after_kill"
drill_record "- state immediately after the kill: status=${kill_state:-unknown} exit=${kill_exit:-unknown} oom=${kill_oom:-unknown}"
if [ "$kill_oom" = true ]; then
  drill_record "RED: the container reports OOMKilled=true; this drill must only exercise SIGKILL"
  observation_rc=$DRILL_EXIT_RED
fi
case "$kill_state" in
  exited | dead)
    if [ "$kill_exit" != 137 ]; then
      drill_record "RED: the killed container exited $kill_exit, expected SIGKILL exit 137"
      [ "$observation_rc" -ne 0 ] || observation_rc=$DRILL_EXIT_RED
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
  if [ $((SECONDS - start_seconds)) -ge 60 ]; then
    drill_record "- RestartCount did not increment within 60s (last: ${restarts_now:-unknown})"
    break
  fi
  sleep 2
done

recovery_rc=0
if [ "$restart_observed" != 1 ]; then
  observation_rc=$DRILL_EXIT_RED
  if ! container_running "$DRILL_APP"; then
    drill_record "recovery: the restart policy did not bring the container back; starting it explicitly"
    if run_logged "recover-start-app" 60 docker start "$DRILL_APP"; then
      DRILL_INJECTED=0
    else
      recovery_rc=$DRILL_EXIT_RECOVERY
    fi
  else
    DRILL_INJECTED=0
  fi
else
  DRILL_INJECTED=0
fi

if [ "$recovery_rc" = 0 ]; then
  if ! wait_http "readiness-after-kill" "$DRILL_APP_READINESS_URL" "$DRILL_RECOVERY_TIMEOUT" \
    200 '"status":"UP"'; then
    observation_rc=$DRILL_EXIT_TIMEOUT
  fi
  drill_record "- restarts after: $(container_restarts "$DRILL_APP"), started at $(container_started_at "$DRILL_APP")"
  if [ "$(container_started_at "$DRILL_APP")" = "$DRILL_STARTED_BEFORE" ]; then
    drill_record "RED: StartedAt did not change; the container may not have restarted"
    [ "$observation_rc" -ne 0 ] || observation_rc=$DRILL_EXIT_RED
  fi
fi

kill_detail="oom=${kill_oom:-unknown}"
case "$kill_state" in
  exited | dead) kill_detail="$kill_detail, exit=$kill_exit" ;;
  running | restarting) kill_detail="$kill_detail, exit not observed after restart" ;;
  *) kill_detail="$kill_detail, state=${kill_state:-unknown}" ;;
esac

if [ "$recovery_rc" -ne 0 ]; then
  drill_finish "$DRILL_EXIT_RECOVERY" RED "the application did not come back; start $DRILL_APP manually"
elif [ "$observation_rc" -ne 0 ]; then
  drill_finish "$observation_rc" RED "SIGKILL recovery did not meet the contract; see logs"
elif [ "$restart_observed" != 1 ]; then
  drill_finish "$DRILL_EXIT_RED" RED "the restart policy did not restart the container; manual start recovered it"
else
  drill_finish 0 green "SIGKILL accepted ($kill_detail), Compose restart policy recovered, readiness 200 UP"
fi
