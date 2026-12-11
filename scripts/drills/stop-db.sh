#!/usr/bin/env bash
# Fault drill: stop PostgreSQL under a running stack.
#
# What it records in evidence.md:
#   - readiness turns HTTP 503 OUT_OF_SERVICE while the database is down,
#   - liveness stays HTTP 200 UP, so an orchestrator does not kill a healthy JVM,
#   - the process keeps serving its in-memory public endpoint,
#   - the outage does not restart the application container,
#   - starting the database restores readiness without a redeploy.
#
# Isolation: the database and application must be running Compose containers of
# the local or staging stack. Production names, projects and datasources are
# refused before anything is stopped.
#
# Usage: scripts/drills/stop-db.sh [--stack local|staging] [--allow-staging]
#        [--app-container NAME] [--evidence DIR] [--timeout SECS]
#        [--dry-run | --confirm]
# Exit: 0 green/dry-run; 1 red; 2 usage; 3 guard; 4 timeout; 5 recovery incomplete.
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/common.sh
. "$script_dir/lib/common.sh"
# shellcheck source=lib/docker-guards.sh
. "$script_dir/lib/docker-guards.sh"

drill_init stop-db
drill_parse_common_args "$@"
if [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ]; then
  drill_usage_error "unexpected argument '${DRILL_EXTRA_ARGS[0]}'"
fi
drill_resolve_stack
drill_require_positive_integer DRILL_LIVENESS_DOWN_TIMEOUT "$DRILL_LIVENESS_DOWN_TIMEOUT"

app_plan=${DRILL_APP_CONTAINER:-"<auto among: $DRILL_APP_CANDIDATES>"}

if [ "$DRILL_DRY_RUN" = 1 ]; then
  cat <<EOF
DRILL PLAN: stop-db
target stack: $DRILL_STACK
database container: $DRILL_PG_CONTAINER
application container: $app_plan
guards: allow-listed names, Compose project ownership, production-marker refusal,
        same project for both containers, non-production datasource and profile,
        sandbox SMTP host
steps:
  1. docker stop --time 10 $DRILL_PG_CONTAINER
  2. within ${DRILL_READINESS_DOWN_TIMEOUT}s:
       GET http://127.0.0.1:<MANAGEMENT_PORT>/actuator/health/readiness -> 503 OUT_OF_SERVICE
       GET http://127.0.0.1:<MANAGEMENT_PORT>/actuator/health/liveness  -> 200 UP
       GET http://127.0.0.1:<SERVER_PORT>/ctt-server/api/v1/config/public -> 200
     and the application container keeps running with an unchanged RestartCount
  3. docker start $DRILL_PG_CONTAINER; wait healthy, then readiness 200 UP within
     ${DRILL_RECOVERY_TIMEOUT}s, and verify the application was not restarted
evidence: $DRILL_EVIDENCE_ROOT/stop-db/<UTC>-<pid>/{evidence.md,logs/}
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
guard_container "$DRILL_PG_CONTAINER" "database"
guard_app_environment "$DRILL_APP"

DRILL_INJECTED=0
DRILL_APP_RESTARTS_BEFORE=
DRILL_APP_STARTED_BEFORE=

# Restore the database on every exit path, including a timeout or a failed
# observation, so the stack is never left without its data plane.
drill_cleanup() {
  if [ "$DRILL_INJECTED" = 1 ]; then
    drill_record "cleanup: starting $DRILL_PG_CONTAINER"
    timeout "$DRILL_COMMAND_TIMEOUT" docker start "$DRILL_PG_CONTAINER" \
      >>"$DRILL_LOG_DIR/cleanup.log" 2>&1 ||
      drill_record "cleanup: docker start $DRILL_PG_CONTAINER failed; start it manually"
  fi
}

drill_step "baseline: readiness, liveness and the application endpoint are healthy"
if ! wait_http "baseline-readiness" "$DRILL_APP_READINESS_URL" 30 200 '"status":"UP"' ||
  ! wait_http "baseline-liveness" "$DRILL_APP_LIVENESS_URL" 15 200 '"status":"UP"' ||
  ! wait_http "baseline-api" "$DRILL_APP_API_URL" 15 200 ''; then
  drill_red_now "the application was not healthy before the drill; nothing was stopped"
fi
DRILL_APP_RESTARTS_BEFORE=$(container_restarts "$DRILL_APP")
DRILL_APP_STARTED_BEFORE=$(container_started_at "$DRILL_APP")
drill_record "- application restarts before: $DRILL_APP_RESTARTS_BEFORE, started at $DRILL_APP_STARTED_BEFORE"

drill_step "injection: stop the database container"
# Arm recovery before the stop attempt: a failed or partial `docker stop` must
# still leave the container running when this script exits.
DRILL_INJECTED=1
if ! run_logged "stop-db" 30 docker stop --time 10 "$DRILL_PG_CONTAINER"; then
  drill_red_now "docker stop $DRILL_PG_CONTAINER failed; the database may still be running"
fi
if ! wait_container_state "$DRILL_PG_CONTAINER" '{{.State.Status}}' exited 20 "database stopped"; then
  drill_record "database container did not report exited; continuing to observation"
fi

drill_step "observation: readiness degrades, liveness and process survive"
observation_rc=0
observation_reason=
wait_http "readiness-db-down" "$DRILL_APP_READINESS_URL" "$DRILL_READINESS_DOWN_TIMEOUT" \
  503 'OUT_OF_SERVICE' || {
  observation_rc=$?
  observation_reason="readiness never reported 503 OUT_OF_SERVICE while the database was down"
  drill_record "RED: $observation_reason"
}
wait_http "liveness-db-down" "$DRILL_APP_LIVENESS_URL" "$DRILL_LIVENESS_DOWN_TIMEOUT" \
  200 '"status":"UP"' || {
  probe_rc=$?
  [ "$observation_rc" -ne 0 ] || observation_rc=$probe_rc
  [ -n "$observation_reason" ] || observation_reason="liveness did not stay 200 UP while the database was down"
  drill_record "RED: liveness did not stay HTTP 200 UP while the database was down"
}
wait_http "api-db-down" "$DRILL_APP_API_URL" "$DRILL_LIVENESS_DOWN_TIMEOUT" 200 '' || {
  probe_rc=$?
  [ "$observation_rc" -ne 0 ] || observation_rc=$probe_rc
  [ -n "$observation_reason" ] || observation_reason="the public endpoint did not stay 200 while the database was down"
  drill_record "RED: the public endpoint did not stay HTTP 200 during the outage"
}
if [ "$observation_rc" -eq 0 ]; then
  drill_record "- confirmed: readiness 503 OUT_OF_SERVICE, liveness 200 UP, public endpoint 200"
fi

if ! container_running "$DRILL_APP"; then
  drill_record "RED: application container $DRILL_APP is no longer running"
  [ "$observation_rc" -ne 0 ] || observation_rc=$DRILL_EXIT_RED
  [ -n "$observation_reason" ] || observation_reason="the application container stopped while the database was down"
fi
app_restarts_during=$(container_restarts "$DRILL_APP")
drill_record "- application restarts during the outage: $app_restarts_during"
if [ "$app_restarts_during" != "$DRILL_APP_RESTARTS_BEFORE" ]; then
  drill_record "RED: application restarted while the database was down"
  [ "$observation_rc" -ne 0 ] || observation_rc=$DRILL_EXIT_RED
  [ -n "$observation_reason" ] || observation_reason="the application restarted while the database was down"
fi

drill_step "recovery: start the database and wait for readiness"
recovery_rc=0
if run_logged "start-db" 60 docker start "$DRILL_PG_CONTAINER"; then
  DRILL_INJECTED=0
  wait_container_healthy "$DRILL_PG_CONTAINER" 120 || recovery_rc=$DRILL_EXIT_RECOVERY
  wait_http "readiness-db-recovered" "$DRILL_APP_READINESS_URL" "$DRILL_RECOVERY_TIMEOUT" \
    200 '"status":"UP"' || recovery_rc=$DRILL_EXIT_RECOVERY
  wait_http "api-db-recovered" "$DRILL_APP_API_URL" 60 200 '' || recovery_rc=$DRILL_EXIT_RECOVERY
  app_restarts_after=$(container_restarts "$DRILL_APP")
  app_started_after=$(container_started_at "$DRILL_APP")
  drill_record "- application restarts after recovery: $app_restarts_after, started at $app_started_after"
  if [ "$app_restarts_after" != "$DRILL_APP_RESTARTS_BEFORE" ]; then
    drill_record "RED: the application restarted; the drill must not exercise recovery by restart"
    recovery_rc=$DRILL_EXIT_RECOVERY
  fi
else
  drill_record "RED: docker start $DRILL_PG_CONTAINER failed"
  recovery_rc=$DRILL_EXIT_RECOVERY
fi

if [ "$recovery_rc" -ne 0 ]; then
  drill_finish "$DRILL_EXIT_RECOVERY" RED "database recovery incomplete; start $DRILL_PG_CONTAINER manually"
elif [ "$observation_rc" -ne 0 ]; then
  drill_finish "$observation_rc" RED "${observation_reason:-observation failed}; see logs"
else
  drill_finish 0 green "readiness 503 OUT_OF_SERVICE, liveness 200 UP, process served during the outage, readiness restored"
fi
