#!/usr/bin/env bash
# Fault drill: reproduce an undrained mail outbox and verify its detection.
#
# The drill inserts synthetic PENDING rows backdated past the alert threshold,
# so the oldest-awaiting gauge and the MailOutboxStalled rule condition become
# true while the backlog is visible. Delivery cannot leave the sandbox: the
# application's SMTP host must be Mailpit (guard_app_environment refuses a real
# provider), and every row is marked in payload so recovery deletes exactly
# what the drill wrote.
#
# What it records in evidence.md:
#   - the baseline backlog age and readiness,
#   - the inserted row count, the gauge samples above the threshold, and the
#     pending backlog while the rows exist,
#   - the Prometheus rule condition, when Prometheus is reachable,
#   - the row count after deletion and the restored gauge/readiness.
#
# Usage: scripts/drills/outbox-stuck.sh [--stack local|staging] [--allow-staging]
#        [--app-container NAME] [--rows N] [--min-age-seconds N]
#        [--evidence DIR] [--timeout SECS] [--dry-run | --confirm]
# Exit: 0 green/dry-run; 1 red; 2 usage; 3 guard; 4 timeout; 5 cleanup incomplete.
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/common.sh
. "$script_dir/lib/common.sh"
# shellcheck source=lib/docker-guards.sh
. "$script_dir/lib/docker-guards.sh"

drill_init outbox-stuck
drill_parse_common_args "$@"

drill_rows=60
drill_min_age=$((DRILL_OUTBOX_ALERT_THRESHOLD + 60))
while [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ]; do
  arg=${DRILL_EXTRA_ARGS[0]}
  DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
  case "$arg" in
    --rows)
      [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ] || drill_usage_error "--rows needs a value"
      drill_rows=${DRILL_EXTRA_ARGS[0]}
      DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
      ;;
    --rows=*) drill_rows=${arg#*=} ;;
    --min-age-seconds)
      [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ] || drill_usage_error "--min-age-seconds needs a value"
      drill_min_age=${DRILL_EXTRA_ARGS[0]}
      DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
      ;;
    --min-age-seconds=*) drill_min_age=${arg#*=} ;;
    *) drill_usage_error "unexpected argument '$arg'" ;;
  esac
done
case "$drill_rows" in
  '' | *[!0-9]*) drill_usage_error "--rows needs a positive integer" ;;
esac
case "$drill_min_age" in
  '' | *[!0-9]*) drill_usage_error "--min-age-seconds needs a positive integer" ;;
esac
[ "$drill_rows" -gt 0 ] || drill_usage_error "--rows must be positive"
[ "$drill_min_age" -gt "$DRILL_OUTBOX_ALERT_THRESHOLD" ] ||
  drill_usage_error "--min-age-seconds must exceed the alert threshold ($DRILL_OUTBOX_ALERT_THRESHOLD)"
drill_resolve_stack

app_plan=${DRILL_APP_CONTAINER:-"<auto among: $DRILL_APP_CANDIDATES>"}
marker_where="payload->>'drill' = 'p5-3' AND payload->>'run' = '$DRILL_RUN_ID'"

if [ "$DRILL_DRY_RUN" = 1 ]; then
  cat <<EOF
DRILL PLAN: outbox-stuck
target stack: $DRILL_STACK
application container: $app_plan
database container: $DRILL_PG_CONTAINER (used only as the SQL entry point)
marker: payload->>'drill'='p5-3' AND payload->>'run'='$DRILL_RUN_ID'
guards: allow-listed names, Compose project ownership, production-marker refusal,
        same project for app and database, application datasource names the
        target database, SMTP host is a sandbox (Mailpit)
steps:
  1. baseline: GET readiness -> 200 UP; scrape $DRILL_OUTBOX_GAUGE
  2. insert $drill_rows PENDING mail_outbox rows with created_at backdated
     $drill_min_age seconds; subject/recipient carry the run marker
  3. within 30s: scrape $DRILL_OUTBOX_GAUGE > $drill_min_age
     after 4s: scrape again, still > $drill_min_age; count PENDING drill rows
     if CTT_PROMETHEUS_URL is set: query "$DRILL_OUTBOX_GAUGE > $DRILL_OUTBOX_ALERT_THRESHOLD"
  4. delete the marked rows; wait until none remain, the gauge is back to its
     baseline, and readiness is 200 UP
evidence: $DRILL_EVIDENCE_ROOT/outbox-stuck/<UTC>-<pid>/{evidence.md,logs/}
note: rows may be delivered to the sandbox Mailpit before deletion; delivery is
      bounded by --rows and leaves MAIL_SENT audit rows in the target stack
exit: 0 green, 1 red, 2 usage, 3 guard refusal (nothing touched), 4 timeout,
      5 cleanup incomplete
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
guard_postgres_credentials "$DRILL_PG_CONTAINER"

DRILL_INJECTED=0

psql_scalar() {
  timeout 30 docker exec -i "$DRILL_PG_CONTAINER" \
    psql -X -qAt -v ON_ERROR_STOP=1 -U "$DRILL_DB_USER" -d "$DRILL_DB_NAME" \
    -c "$1" 2>>"$DRILL_LOG_DIR/sql.err"
}

psql_file() {
  local label=$1 file=$2
  local log="$DRILL_LOG_DIR/$label.log" rc=0
  {
    printf '$ docker exec -i %s psql < %s\n' "$DRILL_PG_CONTAINER" "$file"
    timeout "$DRILL_COMMAND_TIMEOUT" docker exec -i "$DRILL_PG_CONTAINER" \
      psql -X -q -v ON_ERROR_STOP=1 -U "$DRILL_DB_USER" -d "$DRILL_DB_NAME" <"$file"
  } >>"$log" 2>&1 || rc=$?
  ev "- psql \`$(basename "$file")\` -> exit $rc (logs/$label.log)"
  return "$rc"
}

drill_cleanup() {
  if [ "$DRILL_INJECTED" = 1 ] && [ -n "${DRILL_DB_NAME:-}" ]; then
    drill_record "cleanup: deleting marked mail_outbox rows"
    printf 'DELETE FROM mail_outbox WHERE %s;\n' "$marker_where" \
      >"$DRILL_LOG_DIR/cleanup.sql"
    if ! psql_file "cleanup-delete" "$DRILL_LOG_DIR/cleanup.sql"; then
      sleep 1
      psql_file "cleanup-delete-retry" "$DRILL_LOG_DIR/cleanup.sql" ||
        drill_record "cleanup: deleting marked rows failed twice; remove them by payload marker"
    fi
  fi
}

drill_step "baseline: readiness and the current backlog age"
if ! wait_http "baseline-readiness" "$DRILL_APP_READINESS_URL" 30 200 '"status":"UP"'; then
  drill_red_now "the application was not ready before the drill; nothing was inserted"
fi
gauge_baseline=$(metric_value "$DRILL_OUTBOX_GAUGE" || true)
: "${gauge_baseline:=0}"
drill_record "- $DRILL_OUTBOX_GAUGE baseline: $gauge_baseline"
rows_before=$(psql_scalar "SELECT count(*) FROM mail_outbox WHERE $marker_where;") ||
  drill_red_now "could not query mail_outbox before the drill"
drill_record "- pre-existing rows with the run marker: ${rows_before:-unknown}"

drill_step "injection: insert $drill_rows backdated PENDING rows"
cat >"$DRILL_LOG_DIR/insert-outbox.sql" <<SQL
BEGIN;
INSERT INTO mail_outbox (id, version, biz_type, recipient, subject,
                         body_text, body_html, template_code, payload,
                         status, retry_count, max_retries, created_at, updated_at)
SELECT gen_random_uuid(), 0, 'DRILL_OUTBOX_STUCK',
       'drill-p5-3-' || g || '-${DRILL_RUN_ID}@example.invalid',
       'P5.3 outbox drill ${DRILL_RUN_ID}',
       'drill fixture', '<p>drill fixture</p>', 'drill',
       jsonb_build_object('drill', 'p5-3', 'run', '${DRILL_RUN_ID}'),
       'PENDING', 0, 3,
       now() - interval '${drill_min_age} seconds',
       now()
FROM generate_series(1, ${drill_rows}) AS g;
COMMIT;
SQL
DRILL_INJECTED=1
if ! psql_file "insert-outbox" "$DRILL_LOG_DIR/insert-outbox.sql"; then
  drill_red_now "inserting the outbox fixture failed"
fi

drill_step "observation: the backlog age crosses the alert threshold"
observation_rc=0
gauge_sample=
start_seconds=$SECONDS
while :; do
  value=$(metric_value "$DRILL_OUTBOX_GAUGE" || true)
  if [ -n "$value" ] && awk -v v="$value" -v t="$drill_min_age" 'BEGIN { exit !(v > t) }'; then
    gauge_sample=$value
    drill_record "- $DRILL_OUTBOX_GAUGE sample: $value seconds (> $drill_min_age)"
    break
  fi
  if [ $((SECONDS - start_seconds)) -ge 30 ]; then
    drill_record "- TIMEOUT: $DRILL_OUTBOX_GAUGE did not exceed $drill_min_age within 30s (last: ${value:-unreadable})"
    observation_rc=$DRILL_EXIT_TIMEOUT
    break
  fi
  sleep 2
done

sleep 4
gauge_second=$(metric_value "$DRILL_OUTBOX_GAUGE" || true)
drill_record "- $DRILL_OUTBOX_GAUGE after 4s: ${gauge_second:-unreadable}"
if [ "$observation_rc" -eq 0 ]; then
  if [ -z "$gauge_second" ] ||
    ! awk -v v="$gauge_second" -v t="$drill_min_age" 'BEGIN { exit !(v > t) }'; then
    drill_record "- RED: the backlog drained before the threshold could be observed twice"
    observation_rc=$DRILL_EXIT_RED
  fi
fi
pending_rows=$(psql_scalar \
  "SELECT count(*) FROM mail_outbox WHERE status = 'PENDING' AND $marker_where;") ||
  pending_rows=unknown
drill_record "- PENDING drill rows while observed: ${pending_rows:-unknown}"

if [ -n "${CTT_PROMETHEUS_URL:-}" ] && command -v jq >/dev/null 2>&1; then
  DRILL_PROMETHEUS_URL=$CTT_PROMETHEUS_URL
  prom_file="$DRILL_LOG_DIR/prometheus-rule-condition.json"
  if prom_query "$DRILL_OUTBOX_GAUGE > $DRILL_OUTBOX_ALERT_THRESHOLD" "$prom_file"; then
    matches=$(jq '.data.result | length' "$prom_file" 2>/dev/null || echo 0)
    drill_record "- Prometheus rule condition ($DRILL_OUTBOX_GAUGE > $DRILL_OUTBOX_ALERT_THRESHOLD) matched $matches series"
    if [ "${matches:-0}" -lt 1 ]; then
      drill_record "- note: Prometheus did not match yet; the direct scrape above is authoritative"
    fi
  else
    drill_record "- note: Prometheus at $CTT_PROMETHEUS_URL was unreachable; direct scrape used"
  fi
else
  drill_record "- note: CTT_PROMETHEUS_URL unset or jq missing; rule condition not queried"
fi

drill_step "recovery: delete the marked rows and restore the baseline"
recovery_rc=0
printf 'DELETE FROM mail_outbox WHERE %s;\n' "$marker_where" \
  >"$DRILL_LOG_DIR/delete-outbox.sql"
if ! psql_file "delete-outbox" "$DRILL_LOG_DIR/delete-outbox.sql"; then
  recovery_rc=$DRILL_EXIT_RECOVERY
  drill_record "RED: deleting the marked rows failed"
fi

remaining=unknown
start_seconds=$SECONDS
while :; do
  remaining=$(psql_scalar "SELECT count(*) FROM mail_outbox WHERE $marker_where;" || true)
  [ "$remaining" = 0 ] && break
  if [ $((SECONDS - start_seconds)) -ge 60 ]; then
    drill_record "- TIMEOUT: marked rows still present after 60s (${remaining:-unknown})"
    recovery_rc=$DRILL_EXIT_RECOVERY
    break
  fi
  sleep 2
done
if [ "$remaining" = 0 ]; then
  DRILL_INJECTED=0
else
  drill_record "- cleanup remains armed: marked rows are still present"
fi
drill_record "- rows with the run marker after deletion: ${remaining:-unknown}"

gauge_after=$(metric_value "$DRILL_OUTBOX_GAUGE" || true)
drill_record "- $DRILL_OUTBOX_GAUGE after deletion: ${gauge_after:-unreadable}"
if ! awk -v v="${gauge_after:-0}" -v b="${gauge_baseline:-0}" 'BEGIN { exit !(v <= b + 10) }'; then
  drill_record "- RED: the backlog age did not return to its baseline"
  recovery_rc=$DRILL_EXIT_RECOVERY
fi
if ! wait_http "readiness-outbox-recovered" "$DRILL_APP_READINESS_URL" 60 200 '"status":"UP"'; then
  recovery_rc=$DRILL_EXIT_RECOVERY
fi

if [ "$recovery_rc" -ne 0 ]; then
  drill_finish "$DRILL_EXIT_RECOVERY" RED "outbox fixture cleanup incomplete; remove rows with payload->>'drill'='p5-3'"
elif [ "$observation_rc" -ne 0 ]; then
  drill_finish "$observation_rc" RED "the backlog age did not stay above the threshold; see logs"
else
  drill_finish 0 green "backdated backlog crossed ${drill_min_age}s, was visible twice as ${gauge_sample}s and ${gauge_second}s, then deleted"
fi
