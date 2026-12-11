#!/usr/bin/env bash
# Behaviour tests for the P5.2 cutover-under-load wrapper.
#
# No k6, no Docker and no staging stack: the wrapper is pointed at a stub load
# runner, a stub release and a stub curl that answers the Prometheus API with
# values the test controls. That keeps the ordering (load before the cutover,
# load alive through the window), the baseline/threshold arithmetic, the
# evidence files, the cleanup and the exit codes deterministic.
set -uo pipefail

for prefix in CTT_ FAKE_; do
  for name in $(env | sed -n "s/^\(${prefix}[A-Za-z0-9_]*\)=.*/\1/p"); do
    unset "$name"
  done
done

root=$(git rev-parse --show-toplevel)
cd "$root"
script="$root/scripts/load/release-under-load.sh"
failures=0
checks=0

pass() { checks=$((checks + 1)); }
fail_case() {
  failures=$((failures + 1))
  printf 'FAIL: %s — %s\n' "$1" "$2" >&2
}
assert_eq() {
  if [ "$2" = "$3" ]; then pass; else fail_case "$1" "expected [$2], got [$3]"; fi
}
assert_status() {
  if [ "$status" -eq "$2" ]; then pass; else fail_case "$1" "expected exit $2, got $status: $output"; fi
}
assert_contains() {
  case "$output" in
    *"$2"*) pass ;;
    *) fail_case "$1" "output does not contain [$2]: $output" ;;
  esac
}
assert_not_contains() {
  case "$output" in
    *"$2"*) fail_case "$1" "output unexpectedly contains [$2]: $output" ;;
    *) pass ;;
  esac
}
assert_file_exists() {
  if [ -e "$2" ]; then pass; else fail_case "$1" "missing $2"; fi
}
assert_file_absent() {
  if [ -e "$2" ]; then fail_case "$1" "unexpected file $2"; else pass; fi
}
assert_file_contains() {
  if grep -Fq -- "$2" "$3" 2>/dev/null; then pass; else fail_case "$1" "file $3 does not contain [$2]"; fi
}
assert_file_not_contains() {
  if grep -Fq -- "$2" "$3" 2>/dev/null; then
    fail_case "$1" "file $3 unexpectedly contains [$2]"
  else
    pass
  fi
}
assert_pid_stopped() {
  local pid=$1 deadline=$((SECONDS + 3)) state
  while [ "$SECONDS" -lt "$deadline" ]; do
    state=$(ps -o stat= -p "$pid" 2>/dev/null | tr -d '[:space:]')
    case "$state" in
      '' | Z*) pass; return ;;
    esac
    sleep 0.1
  done
  fail_case "$2" "pid $pid is still running ($state)"
}
assert_pid_file_stopped() {
  if [ ! -s "$2" ]; then
    fail_case "$1" "missing pid file $2"
    return
  fi
  assert_pid_stopped "$(cat "$2")" "$1"
}

fixture=$(mktemp -d "${TMPDIR:-/tmp}/ctt-cutover-test.XXXXXX")
trap 'rm -rf "$fixture"' EXIT

fake_curl="$fixture/fake-curl"
cat >"$fake_curl" <<'STUB'
#!/usr/bin/env bash
# Stub for the wrapper's curl calls: Prometheus query, readiness and edge status.
set -u
marker=${FAKE_CURL_RELEASE_MARKER:-/nonexistent-marker}
query=''
last=''
for arg in "$@"; do
  [ "$last" = '--data-urlencode' ] && query=$arg
  last=$arg
done
printf '%s\n' "$*" >>"${FAKE_CURL_ARGS_LOG:-/dev/null}"

case "$*" in
  *'/-/ready'*)
    [ "${FAKE_CURL_PROM_READY:-1}" = '1' ] || exit 7
    exit 0
    ;;
esac

case "$*" in
  *'%{http_code}'*)
    if [ -f "$marker" ] && [ -n "${FAKE_CURL_EDGE_CODE_OBS:-}" ]; then
      printf '%s' "$FAKE_CURL_EDGE_CODE_OBS"
    else
      printf '%s' "${FAKE_CURL_EDGE_CODE:-200}"
    fi
    exit 0
    ;;
esac

if [ -z "$query" ]; then
  printf '{"status":"success","data":{"resultType":"vector","result":[]}}\n'
  exit 0
fi
printf '%s\n' "$query" >>"${FAKE_CURL_QUERY_LOG:-/dev/null}"

obs=0
[ -f "$marker" ] && obs=1
pick() {
  local base=$1 name=$2
  if [ "$obs" = 1 ] && [ -n "${!name:-}" ]; then
    printf '%s' "${!name}"
  else
    printf '%s' "$base"
  fi
}
emit() {
  case "$1" in
    '' | MISSING) ;;
    NaN) printf '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1,"NaN"]}]}}\n' ;;
    *) printf '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1,"%s"]}]}}\n' "$1" ;;
  esac
}
case "$query" in
  *probe_success*) emit "$(pick "${FAKE_CURL_PROBE:-1}" FAKE_CURL_PROBE_OBS)" ;;
  *'status=~"5.."'*) emit "$(pick "${FAKE_CURL_5XX:-0}" FAKE_CURL_5XX_OBS)" ;;
  *histogram_quantile*) emit "$(pick "${FAKE_CURL_P95:-40}" FAKE_CURL_P95_OBS)" ;;
  *'rate(http_server_requests_seconds_count'*) emit "$(pick "${FAKE_CURL_RATE:-1}" FAKE_CURL_RATE_OBS)" ;;
  *) emit "${FAKE_CURL_OTHER:-0}" ;;
esac
exit 0
STUB
chmod +x "$fake_curl"

fake_load="$fixture/fake-load"
cat >"$fake_load" <<'STUB'
#!/usr/bin/env bash
# Stub for the P5.1 runner: records the invocation and environment, starts a
# child so cleanup can be proven to take the whole group, then stays alive.
set -u
printf '%s\n' "$*" >"${FAKE_LOAD_ARGS_FILE:?}"
env | grep '^CTT_LOAD_' | sort >"${FAKE_LOAD_ENV_FILE:?}"
printf '%s\n' "$$" >"${FAKE_LOAD_PID_FILE:?}"
printf '%s\n' 'stub load started'
sleep 60 &
child=$!
printf '%s\n' "$child" >"${FAKE_LOAD_CHILD_FILE:?}"
if [ -n "${FAKE_LOAD_EXIT_AFTER:-}" ]; then
  sleep "$FAKE_LOAD_EXIT_AFTER"
  exit "${FAKE_LOAD_EXIT:-1}"
fi
trap 'kill "$child" 2>/dev/null; exit 143' TERM INT
wait "$child"
STUB
chmod +x "$fake_load"

fake_release="$fixture/fake-release"
cat >"$fake_release" <<'STUB'
#!/usr/bin/env bash
# Stub release: records the arguments, marks when the "deployment" starts so
# curl can switch values, and can kill the load runner inside the window.
set -u
printf '%s\n' "$*" >"${FAKE_RELEASE_ARGS_FILE:?}"
printf 'stub release: %s\n' "$*"
if [ -n "${FAKE_CURL_RELEASE_MARKER:-}" ]; then
  : >"$FAKE_CURL_RELEASE_MARKER"
fi
if [ -n "${FAKE_RELEASE_KILL_LOAD_AFTER:-}" ]; then
  (
    sleep "$FAKE_RELEASE_KILL_LOAD_AFTER"
    kill "$(cat "${FAKE_LOAD_PID_FILE:?}")" 2>/dev/null || true
  ) &
fi
sleep "${FAKE_RELEASE_SLEEP:-1.5}"
exit "${FAKE_RELEASE_EXIT:-0}"
STUB
chmod +x "$fake_release"

api_key='cttak_cutover_test_key_0123456789'
device='3f2a1b4c-5d6e-4f7a-8b9c-0d1e2f3a4b5c'

run_cmd() {
  output=$("$@" 2>&1)
  status=$?
}

start_case() {
  local name=$1
  local start_timeout=${2:-3}
  local release_sleep=${3:-1.5}
  case_dir="$fixture/$name"
  mkdir -p "$case_dir"
  out="$(cd "$case_dir" && pwd -P)/out"
  load_args="$case_dir/load.args"
  load_env="$case_dir/load.env"
  load_pid="$case_dir/load.pid"
  load_child="$case_dir/load.child"
  release_args="$case_dir/release.args"
  marker="$case_dir/release.started"
  curl_queries="$case_dir/queries.log"
  curl_args="$case_dir/curl.args"
  common=(
    "CTT_CUTOVER_CURL_BIN=$fake_curl"
    "CTT_CUTOVER_BASELINE_S=1"
    "CTT_CUTOVER_SAMPLE_INTERVAL_S=1"
    "CTT_CUTOVER_LOAD_START_TIMEOUT_S=$start_timeout"
    "CTT_CUTOVER_LOAD_STOP_TIMEOUT_S=2"
    "CTT_CUTOVER_MIN_REQUEST_RATE=0.2"
    "CTT_LOAD_API_KEY=$api_key"
    "CTT_LOAD_DEVICE_ID=$device"
    "FAKE_LOAD_ARGS_FILE=$load_args"
    "FAKE_LOAD_ENV_FILE=$load_env"
    "FAKE_LOAD_PID_FILE=$load_pid"
    "FAKE_LOAD_CHILD_FILE=$load_child"
    "FAKE_RELEASE_ARGS_FILE=$release_args"
    "FAKE_RELEASE_SLEEP=$release_sleep"
    "FAKE_CURL_RELEASE_MARKER=$marker"
    "FAKE_CURL_QUERY_LOG=$curl_queries"
    "FAKE_CURL_ARGS_LOG=$curl_args"
  )
}

# --- usage and configuration refusal --------------------------------------

run_cmd "$script" --help
assert_status 'help exits zero' 0
assert_contains 'help names the staging stack' 'deploy/staging/stack.env'
assert_contains 'help names the allowed colours' 'blue|green'
assert_contains 'help explains the baseline rule' 'baseline'
assert_contains 'help explains the 5xx rule' '5xx'
assert_contains 'help shows the verdict contract' 'CUTOVER: PASS'

run_cmd "$script"
assert_status 'a missing colour is a usage error' 2

run_cmd env "$script" purple
assert_status 'an unknown colour is a usage error' 2
assert_contains 'the allowed colours are named' 'blue|green'

run_cmd env CTT_STACK_FILE=deploy/local/stack.env "$script" green
assert_status 'a non-staging stack is refused' 2
assert_contains 'the staging stack is the only accepted file' 'deploy/staging/stack.env'

cp deploy/staging/stack.env "$fixture/staging-copy.env"
run_cmd env CTT_STACK_FILE="$fixture/staging-copy.env" "$script" green
assert_status 'a stack file outside deploy/staging is refused' 2

env_file="$fixture/local.env"
printf 'CTT_STACK_FILE=deploy/local/stack.env\n' >"$env_file"
run_cmd env "$script" green --env "$env_file"
assert_status 'the env file is sourced before the stack check' 2

run_cmd env "$script" green --env "$fixture/does-not-exist.env"
assert_status 'a missing env file is a usage error' 2

run_cmd env "$script" green --observe 0
assert_status 'a zero observation window is a usage error' 2

run_cmd env CTT_CUTOVER_P95_FACTOR=abc "$script" green
assert_status 'a non-numeric p95 factor is a usage error' 2

run_cmd env "$script" green -- --observe 10
assert_status 'the release window cannot be overridden twice' 2

run_cmd env "$script" green -- --rollback
assert_status 'a rollback is not a forward cutover' 2

run_cmd env "$script" green -- --next
assert_status 'the colour must be explicit' 2

run_cmd env "$script" green -- --first-release
assert_status 'a first release has no serving colour to load' 2

run_cmd env CTT_LOAD_BASE_URL='http://127.0.0.1:18080/ctt-server' "$script" green
assert_status 'a load target on another stack port is refused' 2
assert_contains 'the staging edge port is named' '28080'

run_cmd env CTT_LOAD_DURATION=1s "$script" green --observe 1
assert_status 'a load shorter than baseline plus window is refused' 2

run_cmd env "$script" --bogus
assert_status 'an unknown option is a usage error' 2

start_case missing-release
run_cmd env "${common[@]}" "$script" green --observe 1 --release "$fixture/no-release" \
  --load-runner "$fake_load"
assert_status 'a missing release command is a dependency failure' 3
assert_file_absent 'no load starts when the release is missing' "$load_args"

start_case missing-runner
run_cmd env "${common[@]}" "$script" green --observe 1 --release "$fake_release" \
  --load-runner "$fixture/no-runner"
assert_status 'a missing load runner is a dependency failure' 3

start_case missing-curl
run_cmd env "${common[@]}" "CTT_CUTOVER_CURL_BIN=$fixture/no-curl" "$script" green \
  --observe 1 --release "$fake_release" --load-runner "$fake_load"
assert_status 'a missing curl is a dependency failure' 3
assert_file_absent 'no load starts when curl is missing' "$load_args"

# --- pass ----------------------------------------------------------------

start_case pass
run_cmd env "${common[@]}" "$script" green --observe 1 --out-dir "$out" \
  --release "$fake_release" --load-runner "$fake_load" -- --no-jar
assert_status 'a clean cutover under load exits zero' 0
assert_contains 'the pass verdict is printed' 'CUTOVER: PASS'
assert_contains 'the pass verdict names the colour' 'colour=green'
assert_contains 'the pass verdict names the evidence directory' "evidence=$out"

assert_file_contains 'the P5.1 steady scenario is the load' '--scenario steady' "$load_args"
assert_file_contains 'the load targets the staging edge' '--base-url http://127.0.0.1:28080/ctt-server' "$load_args"
assert_file_contains 'the load keeps its summary inside evidence' "--out-dir $out/load" "$load_args"
assert_file_contains 'the load duration spans the window' 'CTT_LOAD_DURATION=1h' "$load_env"
assert_file_contains 'the release gets the chosen colour and window' 'green --observe 1' "$release_args"
assert_file_contains 'release arguments pass through after --' '--no-jar' "$release_args"
assert_file_contains 'the evidence records the staging stack' 'stack_file=deploy/staging/stack.env' "$out/environment.txt"
assert_file_contains 'the evidence records the baseline' 'baseline_p95_ms=40.000' "$out/verdict.txt"
assert_file_contains 'the p95 limit is explicit' 'p95_limit_ms=110.000' "$out/verdict.txt"
assert_file_contains 'the p95 rule is explicit' 'p95_rule=min(max_ms, median_baseline_ms*factor+allowance_ms)' "$out/verdict.txt"
assert_file_contains 'the 5xx rule is explicit' 'fivexx_rule=' "$out/verdict.txt"
assert_file_contains 'the verdict is pass' 'verdict=PASS' "$out/verdict.txt"
assert_file_contains 'the observation sampled the window' 'samples=' "$out/verdict.txt"
assert_file_exists 'the sample series is retained' "$out/samples.tsv"
assert_file_exists 'the baseline series is retained' "$out/baseline.tsv"
assert_file_exists 'the queries are retained' "$out/queries.txt"
assert_file_exists 'the release log is retained' "$out/release.log"
assert_file_exists 'the load log is retained' "$out/load.log"
assert_file_contains 'the query evidence names the 5xx query' 'status=~"5.."' "$out/queries.txt"
assert_file_contains 'the query evidence names the p95 query' 'histogram_quantile(0.95' "$out/queries.txt"
assert_file_contains 'the query evidence names the request rate' 'rate(http_server_requests_seconds_count' "$out/queries.txt"
if awk -F'\t' 'NR > 1 && ($2 + 0) != 0 { exit 1 }' "$out/samples.tsv"; then
  pass
else
  fail_case 'every observation sample reports zero 5xx' 'a sample was not zero'
fi
assert_not_contains 'the API key is never printed' "$api_key"
if grep -R -q -- "$api_key" "$out" 2>/dev/null; then
  fail_case 'the API key is absent from the evidence' 'found the key in the evidence directory'
else
  pass
fi
assert_pid_file_stopped 'the load runner is stopped after the window' "$load_pid"
assert_pid_file_stopped 'the load child is stopped after the window' "$load_child"

# --- breaches -------------------------------------------------------------

start_case p95-spike
run_cmd env "${common[@]}" FAKE_CURL_P95_OBS=150 "$script" green --observe 1 \
  --out-dir "$out" --release "$fake_release" --load-runner "$fake_load"
assert_status 'an observation p95 spike exits non-zero' 1
assert_contains 'the spike is red' 'CUTOVER: RED'
assert_contains 'the spike names p95' 'p95_spike'
assert_file_contains 'the evidence keeps the spike reason' 'p95_spike' "$out/verdict.txt"
assert_file_contains 'the evidence keeps the baseline' 'baseline_p95_ms=40.000' "$out/verdict.txt"
assert_file_contains 'the evidence keeps the limit' 'p95_limit_ms=110.000' "$out/verdict.txt"
assert_pid_file_stopped 'the load runner is stopped after a p95 breach' "$load_pid"

start_case fivexx
run_cmd env "${common[@]}" FAKE_CURL_5XX_OBS=2 "$script" green --observe 1 \
  --out-dir "$out" --release "$fake_release" --load-runner "$fake_load"
assert_status 'an observation 5xx exits non-zero' 1
assert_contains 'the 5xx is red' 'CUTOVER: RED'
assert_contains 'the 5xx reason is named' 'fivexx'
assert_file_contains 'the evidence keeps the 5xx reason' 'fivexx' "$out/verdict.txt"
assert_pid_file_stopped 'the load runner is stopped after a 5xx breach' "$load_pid"

start_case baseline-fivexx
run_cmd env "${common[@]}" FAKE_CURL_5XX=1 "$script" green --observe 1 \
  --out-dir "$out" --release "$fake_release" --load-runner "$fake_load"
assert_status 'a 5xx before the cutover exits non-zero' 1
assert_contains 'a baseline 5xx is red' 'CUTOVER: RED'
assert_file_absent 'the release does not start after a baseline 5xx' "$release_args"
assert_pid_file_stopped 'the load runner is stopped after a baseline breach' "$load_pid"

start_case baseline-missing
run_cmd env "${common[@]}" FAKE_CURL_P95=MISSING "$script" green --observe 1 \
  --out-dir "$out" --release "$fake_release" --load-runner "$fake_load"
assert_status 'a missing baseline p95 exits non-zero' 1
assert_contains 'a missing baseline is red' 'CUTOVER: RED'
assert_contains 'the missing baseline names p95' 'p95'
assert_file_absent 'the release does not start without a baseline' "$release_args"
assert_pid_file_stopped 'the load runner is stopped after a missing baseline' "$load_pid"

start_case probe
run_cmd env "${common[@]}" FAKE_CURL_PROBE_OBS=0 "$script" green --observe 1 \
  --out-dir "$out" --release "$fake_release" --load-runner "$fake_load"
assert_status 'a probe failure in the window exits non-zero' 1
assert_contains 'the probe failure is red' 'CUTOVER: RED'
assert_contains 'the probe failure names the probe' 'probe'
assert_pid_file_stopped 'the load runner is stopped after a probe breach' "$load_pid"

start_case edge
run_cmd env "${common[@]}" FAKE_CURL_EDGE_CODE_OBS=502 "$script" green --observe 1 \
  --out-dir "$out" --release "$fake_release" --load-runner "$fake_load"
assert_status 'an edge 5xx in the window exits non-zero' 1
assert_contains 'the edge failure is red' 'CUTOVER: RED'
assert_contains 'the edge failure names the status' 'edge_http'
assert_pid_file_stopped 'the load runner is stopped after an edge breach' "$load_pid"

start_case missing-observation
run_cmd env "${common[@]}" FAKE_CURL_P95_OBS=MISSING "$script" green --observe 1 \
  --out-dir "$out" --release "$fake_release" --load-runner "$fake_load"
assert_status 'an unmeasured observation p95 exits non-zero' 1
assert_contains 'the unmeasured window is red' 'CUTOVER: RED'
assert_contains 'the unmeasured window names p95' 'p95_unavailable'

start_case release-failure
run_cmd env "${common[@]}" FAKE_RELEASE_EXIT=1 "$script" green --observe 1 \
  --out-dir "$out" --release "$fake_release" --load-runner "$fake_load"
assert_status 'a failed release exits non-zero' 1
assert_contains 'the failure is red' 'CUTOVER: RED'
assert_contains 'the failed release names its exit' 'release_exit:1'
assert_file_contains 'the evidence keeps the release exit' 'release_exit=1' "$out/verdict.txt"
assert_pid_file_stopped 'the load runner is stopped after a release failure' "$load_pid"

start_case load-death
run_cmd env "${common[@]}" FAKE_RELEASE_KILL_LOAD_AFTER=0.3 "$script" green --observe 1 \
  --out-dir "$out" --release "$fake_release" --load-runner "$fake_load"
assert_status 'a load that ends inside the window exits non-zero' 1
assert_contains 'a dead load is red' 'CUTOVER: RED'
assert_contains 'the dead load is named' 'load_exited'
assert_pid_file_stopped 'the orphaned load child is cleaned up' "$load_child"

start_case prometheus
run_cmd env "${common[@]}" FAKE_CURL_PROM_READY=0 "$script" green --observe 1 \
  --out-dir "$out" --release "$fake_release" --load-runner "$fake_load"
assert_status 'a Prometheus that does not answer exits non-zero' 1
assert_contains 'the Prometheus failure is red' 'CUTOVER: RED'
assert_contains 'the Prometheus failure names the dependency' 'prometheus'
assert_file_absent 'no load starts without Prometheus' "$load_args"

# --- inherited environment must not decide the result ---------------------

if [ "${LOAD_TEST_NO_RECURSE:-0}" != '1' ]; then
  run_cmd env CTT_STACK_FILE=deploy/local/stack.env CTT_CUTOVER_BASELINE_S=bad \
    CTT_LOAD_API_KEY=not-a-key FAKE_CURL_PROM_READY=0 LOAD_TEST_NO_RECURSE=1 \
    "$root/scripts/load/tests/release-under-load-test.sh"
  assert_status 'inherited wrapper variables cannot change the suite' 0
  assert_contains 'the polluted child suite still passes' 'release-under-load-test: PASS'
fi

if [ "$failures" -eq 0 ]; then
  printf 'release-under-load-test: PASS (%d checks)\n' "$checks"
  exit 0
fi
printf 'release-under-load-test: FAIL (%d failures, %d checks)\n' "$failures" "$checks" >&2
exit 1
