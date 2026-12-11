#!/usr/bin/env bash
# Shared runtime for the P5.3 fault drills.
#
# Sourced by every scripts/drills/*.sh, never run directly. It owns the parts
# all six drills must agree on: argument handling, the isolation guards in
# lib/docker-guards.sh, evidence, bounded waits and a cleanup that runs on
# every exit path, including a timeout or an interrupt.
#
# The execution contract:
#   --dry-run prints the plan and exits 0 without touching anything.
#   --confirm is required to run; without it the script refuses with exit 3,
#   so a copied command cannot start a drill by accident.
#
# shellcheck shell=bash

DRILL_EXIT_OK=0
DRILL_EXIT_RED=1
DRILL_EXIT_USAGE=2
DRILL_EXIT_GUARD=3
DRILL_EXIT_TIMEOUT=4
DRILL_EXIT_RECOVERY=5
DRILL_EXIT_BLOCKED=6

drill_init() {
  DRILL_NAME=${1:?drill name is required}
  local script_dir
  script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[1]}")" && pwd)
  DRILL_ROOT=$(cd -- "$script_dir/../.." && pwd)
  cd "$DRILL_ROOT" || exit "$DRILL_EXIT_USAGE"

  # shellcheck disable=SC1091
  . deploy/drills/drills.conf
  DRILL_STACK=${CTT_DRILL_STACK:-$DRILL_STACK}
  DRILL_ALLOW_STAGING=${CTT_DRILL_ALLOW_STAGING:-$DRILL_ALLOW_STAGING}
  DRILL_APP_CONTAINER=${CTT_DRILL_APP_CONTAINER:-}
  DRILL_EVIDENCE_ROOT=${CTT_DRILL_EVIDENCE_ROOT:-$DRILL_EVIDENCE_ROOT}
  DRILL_TIMEOUT=${CTT_DRILL_TIMEOUT_SECONDS:-$DRILL_TIMEOUT}

  DRILL_CONFIRM=0
  DRILL_DRY_RUN=0
  DRILL_EXTRA_ARGS=()
  DRILL_FINALIZED=0
  DRILL_CLEANUP_ARMED=0
  DRILL_INJECTED=0
  DRILL_STARTED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  DRILL_RUN_ID=${CTT_DRILL_RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)-$$}
  DRILL_RUN_ID=$(printf '%s' "$DRILL_RUN_ID" | tr -c 'A-Za-z0-9._-' '-')
  DRILL_EVIDENCE_DIR=
  DRILL_LOG_DIR=
  DRILL_PROJECT=
  DRILL_PROJECT_EXPECTED=
  DRILL_WATCHDOG_PID=
  PROBE_CODE=000
  DRILL_LAST_BODY=/dev/null

  if ! [ -f deploy/drills/drills.conf ]; then
    printf 'missing deploy/drills/drills.conf; nothing was done\n' >&2
    exit "$DRILL_EXIT_USAGE"
  fi

  trap 'drill_on_exit' EXIT
  trap 'drill_on_signal INT' INT
  trap 'drill_on_signal TERM' TERM
}

drill_print_usage() {
  awk 'NR >= 2 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "$0"
}

drill_usage_error() {
  printf 'DRILL: usage error: %s\n' "$*" >&2
  printf 'run %s --help for usage\n' "$0" >&2
  exit "$DRILL_EXIT_USAGE"
}

drill_refuse() {
  printf 'DRILL GUARD: refused: %s\n' "$*" >&2
  printf 'DRILL: refused (%s)\n' "$DRILL_NAME"
  ev "GUARD: refused: $*"
  exit "$DRILL_EXIT_GUARD"
}

drill_parse_common_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --stack)
        [ $# -ge 2 ] || drill_usage_error "--stack needs a value"
        DRILL_STACK=$2
        shift 2
        ;;
      --stack=*)
        DRILL_STACK=${1#*=}
        shift
        ;;
      --allow-staging)
        DRILL_ALLOW_STAGING=1
        shift
        ;;
      --confirm)
        DRILL_CONFIRM=1
        shift
        ;;
      --dry-run)
        DRILL_DRY_RUN=1
        shift
        ;;
      --app-container)
        [ $# -ge 2 ] || drill_usage_error "--app-container needs a value"
        DRILL_APP_CONTAINER=$2
        shift 2
        ;;
      --app-container=*)
        DRILL_APP_CONTAINER=${1#*=}
        shift
        ;;
      --evidence | --evidence-dir)
        [ $# -ge 2 ] || drill_usage_error "$1 needs a value"
        DRILL_EVIDENCE_ROOT=$2
        shift 2
        ;;
      --evidence=* | --evidence-dir=*)
        DRILL_EVIDENCE_ROOT=${1#*=}
        shift
        ;;
      --timeout)
        [ $# -ge 2 ] || drill_usage_error "--timeout needs a value"
        DRILL_TIMEOUT=$2
        shift 2
        ;;
      --timeout=*)
        DRILL_TIMEOUT=${1#*=}
        shift
        ;;
      -h | --help)
        drill_print_usage
        exit 0
        ;;
      --)
        shift
        while [ $# -gt 0 ]; do
          DRILL_EXTRA_ARGS+=("$1")
          shift
        done
        ;;
      *)
        DRILL_EXTRA_ARGS+=("$1")
        shift
        ;;
    esac
  done

  case "$DRILL_TIMEOUT" in
    '' | *[!0-9]*) drill_usage_error "--timeout needs a positive integer" ;;
  esac
  [ "$DRILL_TIMEOUT" -gt 0 ] || drill_usage_error "--timeout needs a positive integer"
}

# Refuse a non-numeric or zero tunable before a comparison or a sleep depends
# on it. The message names the variable so the operator can fix the source.
drill_require_positive_integer() {
  local name=$1 value=$2
  case "$value" in
    '' | *[!0-9]*) drill_usage_error "$name must be a positive integer" ;;
  esac
  [ "$value" -gt 0 ] || drill_usage_error "$name must be a positive integer"
}

# Refuse every target that is not one of the two disposable stacks. The check
# runs before any Docker call so a wrong --stack cannot touch even a stopped
# container, and production is refused by name rather than by the absence of a
# stack file.
drill_resolve_stack() {
  case "$DRILL_STACK" in
    local)
      DRILL_PG_CONTAINER=$DRILL_LOCAL_PG_CONTAINER
      DRILL_REDIS_CONTAINER=$DRILL_LOCAL_REDIS_CONTAINER
      DRILL_APP_CANDIDATES=$DRILL_LOCAL_APP_CANDIDATES
      DRILL_PROJECT_EXPECTED=$DRILL_LOCAL_EXPECTED_PROJECT
      DRILL_EXPECTED_DB=$DRILL_LOCAL_DB
      ;;
    staging)
      if [ "$DRILL_ALLOW_STAGING" != 1 ]; then
        drill_refuse "staging requires --allow-staging; nothing was touched"
      fi
      DRILL_PG_CONTAINER=$DRILL_STAGING_PG_CONTAINER
      DRILL_REDIS_CONTAINER=$DRILL_STAGING_REDIS_CONTAINER
      DRILL_APP_CANDIDATES=$DRILL_STAGING_APP_CANDIDATES
      DRILL_PROJECT_EXPECTED=$DRILL_STAGING_EXPECTED_PROJECT
      DRILL_EXPECTED_DB=$DRILL_STAGING_DB
      ;;
    prod | production)
      drill_refuse "the production stack is out of scope for the P5.3 drills"
      ;;
    *)
      drill_usage_error "unknown stack '$DRILL_STACK' (local|staging)"
      ;;
  esac
}

drill_require_execution() {
  [ "$DRILL_DRY_RUN" = 0 ] || return 0
  if [ "$DRILL_CONFIRM" != 1 ]; then
    drill_refuse "execution requires --confirm; run with --dry-run to print the plan"
  fi
  command -v timeout >/dev/null 2>&1 ||
    drill_refuse "timeout(1) is required to bound every external command"
  drill_evidence_begin
  DRILL_CLEANUP_ARMED=1
  drill_start_watchdog
  drill_step "run $DRILL_RUN_ID against the $DRILL_STACK stack"
}

drill_evidence_begin() {
  DRILL_EVIDENCE_DIR="$DRILL_EVIDENCE_ROOT/$DRILL_NAME/$DRILL_RUN_ID"
  DRILL_LOG_DIR="$DRILL_EVIDENCE_DIR/logs"
  mkdir -p "$DRILL_LOG_DIR" || {
    printf 'cannot create evidence directory %s\n' "$DRILL_EVIDENCE_DIR" >&2
    exit "$DRILL_EXIT_USAGE"
  }
  : >"$DRILL_EVIDENCE_DIR/evidence.md"
  ev "# Fault drill: $DRILL_NAME"
  ev ""
  ev "- run id: \`$DRILL_RUN_ID\`"
  ev "- started (UTC): $DRILL_STARTED_AT"
  ev "- target stack: $DRILL_STACK"
  ev "- script: \`$0\`"
  ev "- host: $(uname -srm)"
  ev ""
  evs "Isolation guards"
}

ev() {
  [ -n "$DRILL_EVIDENCE_DIR" ] || return 0
  printf '%s\n' "$*" >>"$DRILL_EVIDENCE_DIR/evidence.md"
}

evs() {
  [ -n "$DRILL_EVIDENCE_DIR" ] || return 0
  printf '\n## %s\n\n' "$*" >>"$DRILL_EVIDENCE_DIR/evidence.md"
}

drill_step() {
  printf '==> %s\n' "$*"
  ev ""
  ev "### $*"
  ev ""
}

drill_guard_ok() {
  printf 'guard: %s\n' "$*"
  ev "- guard: $*"
}

drill_record() {
  printf '%s\n' "$*"
  ev "$*"
}

drill_red_now() {
  drill_finish "$DRILL_EXIT_RED" RED "$*"
}

drill_start_watchdog() {
  (
    sleeper=
    trap '[ -n "${sleeper:-}" ] && kill "$sleeper" 2>/dev/null; exit 0' TERM
    sleep "$DRILL_TIMEOUT" &
    sleeper=$!
    wait "$sleeper" || exit 0
    sleeper=
    printf '\nDRILL: wall-clock timeout after %ss\n' "$DRILL_TIMEOUT" >&2
    kill -TERM $$ 2>/dev/null
  ) &
  DRILL_WATCHDOG_PID=$!
}

drill_cleanup_watchdog() {
  if [ -n "${DRILL_WATCHDOG_PID:-}" ]; then
    kill "$DRILL_WATCHDOG_PID" 2>/dev/null || true
    wait "$DRILL_WATCHDOG_PID" 2>/dev/null || true
    DRILL_WATCHDOG_PID=
  fi
}

drill_on_signal() {
  printf '\nDRILL: %s; cleaning up\n' "$1" >&2
  ev ""
  ev "- signal received: $1"
  exit "$DRILL_EXIT_TIMEOUT"
}

# Overridden by each drill when it has state to restore (a stopped dependency,
# a mounted image, a stopped systemd unit). Runs on success and on every
# failure path, so a drill cannot leave the thing it broke behind.
drill_cleanup() {
  :
}

drill_on_exit() {
  local rc=$?
  drill_cleanup_watchdog
  if [ "$DRILL_CLEANUP_ARMED" = 1 ]; then
    drill_cleanup
    DRILL_CLEANUP_ARMED=0
  fi
  if [ "$DRILL_FINALIZED" = 0 ] && [ -n "$DRILL_EVIDENCE_DIR" ]; then
    ev ""
    ev "## Verdict"
    ev ""
    ev "- RED: the drill aborted before reaching a verdict (exit $rc)"
    printf 'DRILL: RED (%s aborted, exit %s)\n' "$DRILL_NAME" "$rc"
    printf 'evidence: %s\n' "$DRILL_EVIDENCE_DIR"
  fi
}

drill_finish() {
  local rc=$1 verdict=$2 note=${3:-}
  drill_cleanup_watchdog
  if [ "$DRILL_CLEANUP_ARMED" = 1 ]; then
    drill_cleanup
    DRILL_CLEANUP_ARMED=0
  fi
  if [ -n "$DRILL_EVIDENCE_DIR" ]; then
    ev ""
    ev "## Verdict"
    ev ""
    ev "- $verdict ($DRILL_NAME)"
    [ -n "$note" ] && ev "- note: $note"
    ev "- finished (UTC): $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    ev "- exit code: $rc"
  fi
  DRILL_FINALIZED=1
  printf 'DRILL: %s (%s)\n' "$verdict" "$DRILL_NAME"
  if [ -n "$DRILL_EVIDENCE_DIR" ]; then
    printf 'evidence: %s\n' "$DRILL_EVIDENCE_DIR"
  fi
  exit "$rc"
}

# Run a command with a ceiling, keeping its output in the evidence tree.
run_logged() {
  local label=$1 seconds=$2
  shift 2
  local log="$DRILL_LOG_DIR/$label.log" rc=0
  {
    printf '$ %s\n' "$*"
    timeout "$seconds" "$@"
  } >>"$log" 2>&1 || rc=$?
  ev "- \`$*\` -> exit $rc (logs/$label.log)"
  return "$rc"
}

drill_require_tool() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || drill_refuse "required tool '$tool' is not installed"
  done
}

drill_http_probe() {
  local label=$1 url=$2
  label=${label//[^A-Za-z0-9._-]/-}
  DRILL_LAST_BODY="$DRILL_LOG_DIR/http-$label.body"
  local err="$DRILL_LOG_DIR/http-$label.err"
  PROBE_CODE=$(curl -sS --max-time 10 -o "$DRILL_LAST_BODY" -w '%{http_code}' "$url" 2>"$err") ||
    PROBE_CODE=000
  printf '%s\t%s\t%s\n' "$(date -u +%H:%M:%SZ)" "$PROBE_CODE" "$url" >>"$DRILL_LOG_DIR/http.log"
}

# Wait for one HTTP state. $4 is the status code, $5 an optional body pattern
# (empty means any body). Returns 0 when observed, 4 on timeout.
wait_http() {
  local desc=$1 url=$2 limit=$3 code=$4 pattern=${5:-}
  local start=$SECONDS attempts=0
  while :; do
    attempts=$((attempts + 1))
    drill_http_probe "$desc" "$url"
    if [ "$PROBE_CODE" = "$code" ] &&
      { [ -z "$pattern" ] || grep -q -- "$pattern" "$DRILL_LAST_BODY" 2>/dev/null; }; then
      ev "- observed: $desc (HTTP $PROBE_CODE) after $((SECONDS - start))s, $attempts probes"
      return 0
    fi
    if [ $((SECONDS - start)) -ge "$limit" ]; then
      ev "- TIMEOUT: $desc not observed within ${limit}s ($attempts probes); last HTTP $PROBE_CODE"
      return "$DRILL_EXIT_TIMEOUT"
    fi
    sleep 2
  done
}

wait_container_state() {
  local name=$1 field=$2 expected=$3 limit=$4 desc=$5
  local start=$SECONDS attempts=0 actual
  while :; do
    attempts=$((attempts + 1))
    actual=$(docker inspect -f "$field" "$name" 2>/dev/null || true)
    if [ "$actual" = "$expected" ]; then
      ev "- observed: $desc ($name $field=$actual) after $((SECONDS - start))s, $attempts checks"
      return 0
    fi
    if [ $((SECONDS - start)) -ge "$limit" ]; then
      ev "- TIMEOUT: $desc not observed within ${limit}s ($attempts checks); last $field=$actual"
      return "$DRILL_EXIT_TIMEOUT"
    fi
    sleep 2
  done
}

wait_container_healthy() {
  wait_container_state "$1" '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' \
    healthy "$2" "container healthy"
}

container_env() {
  docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" 2>/dev/null |
    sed -n "s/^$2=//p" | head -n 1
}

container_label() {
  docker inspect -f "{{index .Config.Labels \"$2\"}}" "$1" 2>/dev/null
}

container_started_at() {
  docker inspect -f '{{.State.StartedAt}}' "$1" 2>/dev/null || true
}

container_restarts() {
  docker inspect -f '{{.RestartCount}}' "$1" 2>/dev/null || true
}

container_running() {
  [ "$(docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null || true)" = running ]
}

metric_value() {
  local name=$1 body
  body="$DRILL_LOG_DIR/metric-$name.txt"
  curl -sS --max-time 10 \
    "http://127.0.0.1:$DRILL_APP_MANAGEMENT_PORT/actuator/prometheus" \
    -o "$body" 2>"$body.err" || return 1
  awk -v n="$name" '$1 == n { print $2; found = 1; exit } END { exit found ? 0 : 1 }' "$body"
}

prom_query() {
  local expr=$1 outfile=$2
  curl -sS --max-time 10 --get --data-urlencode "query=$expr" \
    "$DRILL_PROMETHEUS_URL/api/v1/query" -o "$outfile" 2>"$outfile.err"
}
