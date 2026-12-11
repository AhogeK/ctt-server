#!/usr/bin/env bash
# Behaviour tests for the P5.1 load harness.
#
# No k6 and no server are needed: the runner is pointed at a stub that records
# its arguments and writes the summary JSON k6 would export. That keeps the
# threshold arithmetic, configuration validation, exit codes and output
# contract deterministic. The scenario files are syntax-checked with Node and
# their pure URL/body helpers are exercised directly; Node is skipped with a
# printed SKIP when it is not installed.
set -uo pipefail

# A caller's shell must not be able to change the result. Clear every
# inherited harness variable; the suite sets the values it needs below.
for name in $(env | sed -n 's/^\(CTT_LOAD_[A-Za-z0-9_]*\)=.*/\1/p'); do
  unset "$name"
done
for name in $(env | sed -n 's/^\(FAKE_K6_[A-Za-z0-9_]*\)=.*/\1/p'); do
  unset "$name"
done

root=$(git rev-parse --show-toplevel)
runner="$root/scripts/load/run.sh"
nightly="$root/deploy/load/nightly.sh"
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
assert_file_contains() {
  if grep -q -- "$2" "$3" 2>/dev/null; then pass; else fail_case "$1" "file $3 does not contain [$2]"; fi
}
assert_file_not_contains() {
  if grep -q -- "$2" "$3" 2>/dev/null; then
    fail_case "$1" "file $3 unexpectedly contains [$2]"
  else
    pass
  fi
}

fixture=$(mktemp -d "${TMPDIR:-/tmp}/ctt-load-test.XXXXXX")
trap 'rm -rf "$fixture"' EXIT

fake_k6="$fixture/fake-k6"
cat >"$fake_k6" <<'STUB'
#!/usr/bin/env bash
# Stub for `k6 run`: records the invocation, then writes a summary that the
# test controls through FAKE_K6_* variables.
set -u
if [ "${1:-}" = version ]; then
  printf 'k6 %s (ctt-load stub)\n' "${FAKE_K6_VERSION:-v2.4.0}"
  exit 0
fi
summary=${CTT_LOAD_SUMMARY_PATH:-}
script=
while [ $# -gt 0 ]; do
  case "$1" in
    run) shift ;;
    *)
      script=$1
      shift
      ;;
  esac
done
[ -n "$script" ] || { echo 'stub: no script argument' >&2; exit 2; }
printf '%s\n' "$(basename "$script")" >>"${FAKE_K6_CALLS:-/dev/null}"
{
  printf 'P95=%s\n' "${CTT_LOAD_P95_MS:-}"
  printf 'BASE=%s\n' "${CTT_LOAD_BASE_URL:-}"
  printf 'SINGLE=%s\n' "${CTT_LOAD_API_KEY:-}"
  printf 'KEYS=%s\n' "${CTT_LOAD_API_KEYS:-}"
  printf 'PAGES=%s\n' "${CTT_LOAD_DRAIN_PAGES:-}"
  printf 'RATE=%s\n' "${CTT_LOAD_LEADERBOARD_RATE:-}"
} >>"${FAKE_K6_ENV_FILE:-/dev/null}"

mode=${FAKE_K6_MODE:-pass}
case "$mode" in
  no-summary) exit 99 ;;
  crash) exit 1 ;;
esac

p95=${FAKE_K6_P95:-100}
duration_ms=${FAKE_K6_DURATION_MS:-60000}
bytes=${FAKE_K6_BYTES:-1048576}
server_rate=${FAKE_K6_SERVER_RATE:-0}
limited_rate=${FAKE_K6_LIMITED_RATE:-0}
client_rate=${FAKE_K6_CLIENT_RATE:-0}
pages=${FAKE_K6_PAGES:-0}
drain_ms=${FAKE_K6_DRAIN_MS:-30000}
payload=${FAKE_K6_PAYLOAD:-0}
if [ "$(basename "$script")" = 'drain-106-pages.js' ]; then
  pages=${FAKE_K6_PAGES:-106}
  payload=${FAKE_K6_PAYLOAD:-1048576}
fi

[ -n "$summary" ] || { echo 'stub: CTT_LOAD_SUMMARY_PATH is not set' >&2; exit 2; }
mkdir -p "$(dirname "$summary")"
cat >"$summary" <<JSON
{
  "scenario": "${CTT_LOAD_SCENARIO_NAME:-unknown}",
  "p95_ms": $p95,
  "duration_ms": $duration_ms,
  "requests": ${FAKE_K6_REQUESTS:-10000},
  "data_received_bytes": $bytes,
  "server_error_rate": $server_rate,
  "rate_limited_rate": $limited_rate,
  "client_error_rate": $client_rate,
  "dropped_iterations": ${FAKE_K6_DROPPED:-0},
  "drain_pages": $pages,
  "drain_payload_bytes": $payload,
  "drain_duration_ms": $drain_ms,
  "drain_complete": ${FAKE_K6_DRAIN_COMPLETE:-1},
  "missing_metrics": []
}
JSON

if [ -n "${FAKE_K6_MISSING:-}" ]; then
  case "$FAKE_K6_MISSING" in
    http_req_duration) field=p95_ms ;;
    http_reqs) field=requests ;;
    data_received) field=data_received_bytes ;;
    server_errors) field=server_error_rate ;;
    rate_limited) field=rate_limited_rate ;;
    client_errors) field=client_error_rate ;;
    drain_pages) field=drain_pages ;;
    drain_body_bytes) field=drain_payload_bytes ;;
    drain_duration_ms) field=drain_duration_ms ;;
    drain_complete) field=drain_complete ;;
    dropped_iterations) field=dropped_iterations ;;
    testRunDurationMs) field=duration_ms ;;
    *) field=$FAKE_K6_MISSING ;;
  esac
  jq --arg f "$field" --arg m "$FAKE_K6_MISSING" \
    'del(.[$f]) | .missing_metrics = [$m]' "$summary" >"$summary.tmp" &&
    mv "$summary.tmp" "$summary"
fi

if [ -n "${FAKE_K6_OMIT:-}" ]; then
  case "$FAKE_K6_OMIT" in
    dropped_iterations) field=dropped_iterations ;;
    *) field=$FAKE_K6_OMIT ;;
  esac
  jq --arg f "$field" 'del(.[$f])' "$summary" >"$summary.tmp" &&
    mv "$summary.tmp" "$summary"
fi
exit 0
STUB
chmod +x "$fake_k6"

key='cttak_load_test_key_0123456789'
device='3f2a1b4c-5d6e-4f7a-8b9c-0d1e2f3a4b5c'

export CTT_LOAD_API_KEY="$key"
export CTT_LOAD_DEVICE_ID="$device"
export CTT_LOAD_BASE_URL='http://127.0.0.1:18080/ctt-server'
unset CTT_LOAD_API_KEY_FILE CTT_LOAD_API_KEYS CTT_LOAD_API_KEYS_FILE
unset CTT_LOAD_ALLOW_REMOTE CTT_LOAD_P95_MS CTT_LOAD_DEVICE_ID CTT_LOAD_SCENARIO
export CTT_LOAD_DEVICE_ID="$device"

run_cmd() {
  output=$("$@" 2>&1)
  status=$?
}
case_out() { printf '%s/case-%s' "$fixture" "$1"; }
case_env() { printf '%s/case-%s.env' "$fixture" "$1"; }
case_calls() { printf '%s/case-%s.calls' "$fixture" "$1"; }

# --- usage and configuration validation ------------------------------------

run_cmd "$runner" --help
assert_status 'help exits zero' 0
assert_contains 'help documents scenarios' 'steady|drain|leaderboard|all'
assert_contains 'help documents the verdict contract' 'verdict'
assert_contains 'help documents the local default target' '127.0.0.1:18080'

run_cmd "$runner" --scenario nope --out-dir "$(case_out bad-scenario)" --k6 "$fake_k6"
assert_status 'unknown scenario is invalid config' 2
assert_contains 'unknown scenario is named' 'unknown scenario'

run_cmd env -u CTT_LOAD_API_KEY "$runner" --scenario steady --out-dir "$(case_out no-key)" --k6 "$fake_k6"
assert_status 'missing API key is invalid config' 2
assert_contains 'missing key names the variable' 'CTT_LOAD_API_KEY'

run_cmd env CTT_LOAD_API_KEY='not-a-key' "$runner" --scenario steady --out-dir "$(case_out bad-key)" --k6 "$fake_k6"
assert_status 'malformed API key is invalid config' 2
assert_contains 'malformed key names the prefix' 'cttak_'
assert_not_contains 'invalid key is never echoed' 'not-a-key'

run_cmd env -u CTT_LOAD_DEVICE_ID "$runner" --scenario steady --out-dir "$(case_out no-device)" --k6 "$fake_k6"
assert_status 'missing device is invalid config' 2
assert_contains 'missing device names the variable' 'CTT_LOAD_DEVICE_ID'

run_cmd env CTT_LOAD_DEVICE_ID='device-one' "$runner" --scenario steady --out-dir "$(case_out bad-device)" --k6 "$fake_k6"
assert_status 'non-UUID device is invalid config' 2
assert_contains 'non-UUID device explains the format' 'UUID'

run_cmd env CTT_LOAD_BASE_URL='http://192.0.2.10/ctt-server' \
  "$runner" --scenario steady --out-dir "$(case_out remote)" --k6 "$fake_k6"
assert_status 'remote target without acceptance is invalid config' 2
assert_contains 'remote target names the acceptance switch' 'CTT_LOAD_ALLOW_REMOTE'

run_cmd env CTT_LOAD_ALLOW_REMOTE=1 \
  "$runner" --scenario steady --out-dir "$(case_out remote-ok)" --k6 "$fake_k6" \
  --base-url 'http://192.0.2.10/ctt-server'
assert_status 'remote target with explicit acceptance runs' 0

run_cmd env CTT_LOAD_DURATION='forever' "$runner" --scenario steady --out-dir "$(case_out bad-duration)" --k6 "$fake_k6"
assert_status 'invalid duration is invalid config' 2
assert_contains 'invalid duration names the variable' 'CTT_LOAD_DURATION'

run_cmd env CTT_LOAD_VUS=0 "$runner" --scenario steady --out-dir "$(case_out bad-vus)" --k6 "$fake_k6"
assert_status 'zero VUs is invalid config' 2

run_cmd env CTT_LOAD_VUS=200 CTT_LOAD_POLL_INTERVAL_S=15 \
  "$runner" --scenario steady --out-dir "$(case_out over-bucket)" --k6 "$fake_k6"
assert_status 'steady rate above the pull bucket is invalid config' 2
assert_contains 'steady rate breach explains the bucket' '600'

run_cmd env CTT_LOAD_P95_MS='slow' "$runner" --scenario steady --out-dir "$(case_out bad-threshold)" --k6 "$fake_k6"
assert_status 'non-numeric threshold is invalid config' 2

run_cmd "$runner" --scenario steady --out-dir "$(case_out no-k6)" --k6 "$fixture/does-not-exist"
assert_status 'missing k6 is a dependency failure' 3
assert_contains 'missing k6 is named' 'k6'

run_cmd env FAKE_K6_VERSION=v1.9.0 \
  "$runner" --scenario steady --out-dir "$(case_out old-k6)" --k6 "$fake_k6"
assert_status 'an unsupported k6 major is a dependency failure' 3
assert_contains 'the supported k6 range is documented' '2.0.0'
assert_not_contains 'an unsupported k6 version is not run' 'scenario='

run_cmd env FAKE_K6_VERSION=not-a-version \
  "$runner" --scenario steady --out-dir "$(case_out bad-k6-version)" --k6 "$fake_k6"
assert_status 'an unparseable k6 version is a dependency failure' 3

# --- steady poll -----------------------------------------------------------

out=$(case_out steady-pass)
calls=$(case_calls steady-pass)
envfile=$(case_env steady-pass)
run_cmd env FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$envfile" \
  "$runner" --scenario steady --out-dir "$out" --k6 "$fake_k6"
assert_status 'steady pass exits zero' 0
assert_contains 'steady emits the p95 token' 'p95_ms=100'
assert_contains 'steady emits the egress bandwidth token' 'egress_mbps='
assert_contains 'steady emits a pass verdict' 'verdict=PASS'
assert_contains 'steady ends with the load verdict' 'LOAD: PASS'
assert_file_contains 'steady passes the default p95 threshold to k6' 'P95=300' "$envfile"
assert_file_contains 'steady passes a normalised base URL to k6' 'BASE=http://127.0.0.1:18080/ctt-server' "$envfile"
if [ -f "$out/steady-summary.json" ]; then pass; else fail_case 'steady retains the k6 summary' "missing $out/steady-summary.json"; fi

calls=$(case_calls steady-missing)
run_cmd env FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env steady-missing)" \
  FAKE_K6_MISSING=server_error_rate \
  "$runner" --scenario steady --out-dir "$(case_out steady-missing)" --k6 "$fake_k6"
assert_status 'a missing required metric invalidates the run' 1
assert_contains 'a missing metric is named in the breach' 'missing_metrics'
assert_contains 'the missing metric is identified' 'server_error_rate'
assert_not_contains 'a missing metric is never reported as zero' 'server_error_rate=0'

calls=$(case_calls steady-sample)
run_cmd env CTT_LOAD_VUS=2 CTT_LOAD_DURATION=1m CTT_LOAD_POLL_INTERVAL_S=15 \
  FAKE_K6_REQUESTS=1 FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env steady-sample)" \
  "$runner" --scenario steady --out-dir "$(case_out steady-sample)" --k6 "$fake_k6"
assert_status 'steady below its expected sample count exits non-zero' 1
assert_contains 'steady sample shortfall names the signal' 'sample_count'
assert_contains 'steady reports the observed request count' 'requests=1'
assert_contains 'steady reports the expected request count' 'expected_requests=8'

calls=$(case_calls steady-p95)
run_cmd env FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env steady-p95)" FAKE_K6_P95=500 \
  "$runner" --scenario steady --out-dir "$(case_out steady-p95)" --k6 "$fake_k6"
assert_status 'steady p95 breach exits non-zero' 1
assert_contains 'steady p95 breach is red' 'verdict=RED'
assert_contains 'steady p95 breach names the signal' 'breaches=p95'
assert_contains 'steady p95 breach ends red' 'LOAD: RED'

calls=$(case_calls steady-errors)
run_cmd env FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env steady-errors)" FAKE_K6_SERVER_RATE=0.02 \
  "$runner" --scenario steady --out-dir "$(case_out steady-errors)" --k6 "$fake_k6"
assert_status 'steady server-error breach exits non-zero' 1
assert_contains 'steady server-error breach names the signal' 'server_errors'

calls=$(case_calls steady-rate-limited)
run_cmd env FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env steady-rate-limited)" FAKE_K6_LIMITED_RATE=0.02 \
  "$runner" --scenario steady --out-dir "$(case_out steady-rate-limited)" --k6 "$fake_k6"
assert_status 'steady rate-limit breach exits non-zero' 1
assert_contains 'steady rate-limit breach names the signal' 'rate_limited'

calls=$(case_calls steady-client)
run_cmd env FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env steady-client)" FAKE_K6_CLIENT_RATE=0.01 \
  "$runner" --scenario steady --out-dir "$(case_out steady-client)" --k6 "$fake_k6"
assert_status 'steady client-error breach exits non-zero' 1
assert_contains 'steady client-error breach names the signal' 'client_errors'

calls=$(case_calls steady-no-requests)
run_cmd env FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env steady-no-requests)" FAKE_K6_REQUESTS=0 \
  "$runner" --scenario steady --out-dir "$(case_out steady-no-requests)" --k6 "$fake_k6"
assert_status 'a run without requests exits non-zero' 1
assert_contains 'an empty run names the signal' 'no_requests'

# --- drain ----------------------------------------------------------------

calls=$(case_calls drain-pass)
envfile=$(case_env drain-pass)
run_cmd env FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$envfile" \
  "$runner" --scenario drain --out-dir "$(case_out drain-pass)" --k6 "$fake_k6"
assert_status 'drain pass exits zero' 0
assert_contains 'drain reports the page count' 'pages=106'
assert_contains 'drain reports the expected page count' 'expected_pages=106'
assert_contains 'drain reports payload bytes' 'payload_bytes=1048576'
assert_contains 'drain reports egress bandwidth' 'egress_mbps='
assert_contains 'drain passes' 'verdict=PASS'
assert_file_contains 'drain passes the page target to k6' 'PAGES=106' "$envfile"
assert_contains 'drain reports completeness' 'drain_complete=1'

calls=$(case_calls drain-short)
run_cmd env FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env drain-short)" FAKE_K6_PAGES=50 \
  "$runner" --scenario drain --out-dir "$(case_out drain-short)" --k6 "$fake_k6"
assert_status 'short drain exits non-zero' 1
assert_contains 'short drain reports the fetched pages' 'pages=50'
assert_contains 'short drain names the breach' 'drain_pages'

calls=$(case_calls drain-incomplete)
run_cmd env FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env drain-incomplete)" \
  FAKE_K6_DRAIN_COMPLETE=0 \
  "$runner" --scenario drain --out-dir "$(case_out drain-incomplete)" --k6 "$fake_k6"
assert_status 'an incomplete drain exits non-zero' 1
assert_contains 'an incomplete drain names the signal' 'drain_complete'

calls=$(case_calls drain-missing)
run_cmd env FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env drain-missing)" \
  FAKE_K6_MISSING=drain_pages \
  "$runner" --scenario drain --out-dir "$(case_out drain-missing)" --k6 "$fake_k6"
assert_status 'a missing drain metric invalidates the run' 1
assert_contains 'the missing drain metric is named' 'drain_pages'
assert_contains 'the missing drain metric is reported' 'missing_metrics'

calls=$(case_calls drain-slow)
run_cmd env FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env drain-slow)" FAKE_K6_DRAIN_MS=600000 \
  "$runner" --scenario drain --out-dir "$(case_out drain-slow)" --k6 "$fake_k6"
assert_status 'drain over its time budget exits non-zero' 1
assert_contains 'drain over budget names the breach' 'drain_duration'

calls=$(case_calls drain-floor)
run_cmd env FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env drain-floor)" \
  CTT_LOAD_MIN_EGRESS_MBPS=1000 \
  "$runner" --scenario drain --out-dir "$(case_out drain-floor)" --k6 "$fake_k6"
assert_status 'drain below the configured bandwidth floor exits non-zero' 1
assert_contains 'drain bandwidth breach names the signal' 'egress'

run_cmd env FAKE_K6_CALLS="$(case_calls no-summary)" FAKE_K6_ENV_FILE="$(case_env no-summary)" FAKE_K6_MODE=no-summary \
  "$runner" --scenario steady --out-dir "$(case_out no-summary)" --k6 "$fake_k6"
assert_status 'missing summary from a threshold exit is non-zero' 1
assert_contains 'missing summary is named' 'summary'

# --- leaderboard ----------------------------------------------------------

run_cmd env CTT_LOAD_API_KEYS="$key" CTT_LOAD_LEADERBOARD_RATE=100 \
  "$runner" --scenario leaderboard --out-dir "$(case_out lb-over-budget)" --k6 "$fake_k6"
assert_status 'leaderboard rate above one key budget is invalid config' 2
assert_contains 'leaderboard budget breach names the per-key ceiling' '55'

keys="$key,cttak_load_test_key_1111111111,cttak_load_test_key_2222222222,cttak_load_test_key_3333333333"
calls=$(case_calls lb-pass)
envfile=$(case_env lb-pass)
run_cmd env CTT_LOAD_API_KEYS="$keys" FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$envfile" \
  "$runner" --scenario leaderboard --out-dir "$(case_out lb-pass)" --k6 "$fake_k6"
assert_status 'leaderboard with four keys passes' 0
assert_contains 'leaderboard emits the p95 token' 'p95_ms='
assert_contains 'leaderboard passes' 'verdict=PASS'
assert_file_contains 'leaderboard derives 160 iterations per minute' 'RATE=160' "$envfile"

calls=$(case_calls lb-sample)
run_cmd env CTT_LOAD_API_KEYS="$keys" FAKE_K6_REQUESTS=10 FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env lb-sample)" \
  "$runner" --scenario leaderboard --out-dir "$(case_out lb-sample)" --k6 "$fake_k6"
assert_status 'leaderboard below its expected sample count exits non-zero' 1
assert_contains 'leaderboard sample shortfall names the signal' 'sample_count'
assert_contains 'leaderboard reports the expected sample count' 'expected_requests=160'

calls=$(case_calls lb-dropped)
run_cmd env FAKE_K6_DROPPED=2 FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env lb-dropped)" \
  "$runner" --scenario leaderboard --out-dir "$(case_out lb-dropped)" --k6 "$fake_k6"
assert_status 'dropped arrival-rate iterations exit non-zero' 1
assert_contains 'dropped iterations are surfaced' 'dropped_iterations'

calls=$(case_calls lb-missing)
run_cmd env CTT_LOAD_API_KEYS="$keys" FAKE_K6_MISSING=data_received FAKE_K6_CALLS="$calls" \
  FAKE_K6_ENV_FILE="$(case_env lb-missing)" \
  "$runner" --scenario leaderboard --out-dir "$(case_out lb-missing)" --k6 "$fake_k6"
assert_status 'a missing required leaderboard metric invalidates the run' 1
assert_contains 'the missing leaderboard metric is reported' 'missing_metrics'
assert_contains 'the missing leaderboard metric is named' 'data_received'

calls=$(case_calls lb-no-dropped)
run_cmd env CTT_LOAD_API_KEYS="$keys" FAKE_K6_OMIT=dropped_iterations FAKE_K6_CALLS="$calls" \
  FAKE_K6_ENV_FILE="$(case_env lb-no-dropped)" \
  "$runner" --scenario leaderboard --out-dir "$(case_out lb-no-dropped)" --k6 "$fake_k6"
assert_status 'an absent zero dropped_iterations counter is not a failure' 0
assert_contains 'dropped_iterations absence is surfaced' 'dropped_iterations=not-reported'
assert_contains 'the leaderboard still passes' 'verdict=PASS'

run_cmd env CTT_LOAD_API_KEYS="$keys" CTT_LOAD_LEADERBOARD_RATE=400 \
  "$runner" --scenario leaderboard --out-dir "$(case_out lb-rate)" --k6 "$fake_k6"
assert_status 'leaderboard per-key budget is enforced for explicit rates' 2

run_cmd env CTT_LOAD_API_KEYS="$keys" CTT_LOAD_LEADERBOARD_DIMENSION=STREAK CTT_LOAD_LEADERBOARD_PERIOD=WEEK \
  "$runner" --scenario leaderboard --out-dir "$(case_out lb-period)" --k6 "$fake_k6"
assert_status 'STREAK with a non-ALL period is invalid config' 2

run_cmd env CTT_LOAD_API_KEYS="$keys" CTT_LOAD_LEADERBOARD_DIMENSION=LANGUAGE \
  "$runner" --scenario leaderboard --out-dir "$(case_out lb-language)" --k6 "$fake_k6"
assert_status 'LANGUAGE without a language is invalid config' 2

# --- key files ------------------------------------------------------------

keyfile="$fixture/api-key"
printf '%s\n' "$key" >"$keyfile"
out=$(case_out key-file)
calls=$(case_calls key-file)
run_cmd env -u CTT_LOAD_API_KEY CTT_LOAD_API_KEY_FILE="$keyfile" \
  FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env key-file)" \
  "$runner" --scenario steady --out-dir "$out" --k6 "$fake_k6"
assert_status 'API key file is accepted' 0
assert_not_contains 'API key is never printed' "$key"
if grep -R -q -- "$key" "$out" 2>/dev/null; then
  fail_case 'API key is absent from the run directory' 'found the key in the retained files'
else
  pass
fi

keysfile="$fixture/api-keys"
printf '%s\n%s\n%s\n%s\n' "$key" 'cttak_load_test_key_1111111111' 'cttak_load_test_key_2222222222' 'cttak_load_test_key_3333333333' >"$keysfile"
run_cmd env -u CTT_LOAD_API_KEY CTT_LOAD_API_KEYS_FILE="$keysfile" \
  FAKE_K6_CALLS="$(case_calls keys-file)" FAKE_K6_ENV_FILE="$(case_env keys-file)" \
  "$runner" --scenario leaderboard --out-dir "$(case_out keys-file)" --k6 "$fake_k6"
assert_status 'API keys file is accepted for the leaderboard' 0
assert_not_contains 'API keys file content is never printed' 'cttak_load_test_key_1111111111'

single_key='cttak_single_key_file_0001'
multi_key='cttak_multi_key_file_0001'
singlefile="$fixture/single-key"
multifile="$fixture/multi-keys"
printf '%s\n' "$single_key" >"$singlefile"
printf '%s\n%s\n' "$multi_key" 'cttak_multi_key_file_0002' >"$multifile"

calls=$(case_calls key-precedence)
envfile=$(case_env key-precedence)
run_cmd env -u CTT_LOAD_API_KEY -u CTT_LOAD_API_KEYS -u CTT_LOAD_API_KEYS_FILE \
  CTT_LOAD_API_KEY_FILE="$singlefile" CTT_LOAD_API_KEYS_FILE="$multifile" \
  FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$envfile" \
  "$runner" --scenario steady --out-dir "$(case_out key-precedence)" --k6 "$fake_k6"
assert_status 'steady with a single-key file and a multi-key file passes' 0
assert_file_contains 'steady reads the single-key file first' "SINGLE=$single_key" "$envfile"
assert_file_not_contains 'steady ignores the multi-key file' "$multi_key" "$envfile"

run_cmd env -u CTT_LOAD_API_KEY -u CTT_LOAD_API_KEY_FILE -u CTT_LOAD_API_KEYS \
  CTT_LOAD_API_KEYS_FILE="$multifile" \
  "$runner" --scenario steady --out-dir "$(case_out key-multi-only)" --k6 "$fake_k6"
assert_status 'steady does not accept only a multi-key file' 2
assert_contains 'steady names the single-key variables' 'CTT_LOAD_API_KEY_FILE'

calls=$(case_calls key-multi)
envfile=$(case_env key-multi)
run_cmd env -u CTT_LOAD_API_KEY -u CTT_LOAD_API_KEYS \
  CTT_LOAD_API_KEY_FILE="$singlefile" CTT_LOAD_API_KEYS_FILE="$multifile" \
  FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$envfile" \
  "$runner" --scenario leaderboard --out-dir "$(case_out key-multi)" --k6 "$fake_k6"
assert_status 'leaderboard with both key files passes' 0
assert_file_contains 'leaderboard reads the multi-key file first' "$multi_key" "$envfile"
assert_file_not_contains 'leaderboard does not use the single key when multi exists' "$single_key" "$envfile"

calls=$(case_calls key-single-fallback)
envfile=$(case_env key-single-fallback)
run_cmd env -u CTT_LOAD_API_KEY -u CTT_LOAD_API_KEYS -u CTT_LOAD_API_KEYS_FILE \
  CTT_LOAD_API_KEY_FILE="$singlefile" \
  FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$envfile" \
  "$runner" --scenario leaderboard --out-dir "$(case_out key-single-fallback)" --k6 "$fake_k6"
assert_status 'leaderboard falls back to the single-key file' 0
assert_file_contains 'the single key is used for the leaderboard fallback' "$single_key" "$envfile"

# --- all scenarios and nightly wrapper ------------------------------------

calls=$(case_calls all)
run_cmd env CTT_LOAD_API_KEYS="$keys" FAKE_K6_CALLS="$calls" FAKE_K6_ENV_FILE="$(case_env all)" \
  "$runner" --scenario all --out-dir "$(case_out all)" --k6 "$fake_k6"
assert_status 'all scenarios pass' 0
assert_eq 'all scenarios invoke k6 three times' 3 "$(wc -l <"$calls" | tr -d ' ')"
assert_contains 'all emits the final verdict' 'LOAD: PASS'

run_cmd "$nightly" --env "$fixture/does-not-exist" --k6 "$fake_k6"
assert_status 'nightly wrapper rejects a missing env file' 2

nightly_env="$fixture/nightly.env"
cat >"$nightly_env" <<ENV
CTT_LOAD_BASE_URL=http://127.0.0.1:18080/ctt-server
CTT_LOAD_API_KEY=$key
CTT_LOAD_API_KEYS=$keys
CTT_LOAD_DEVICE_ID=$device
CTT_LOAD_K6_BIN=$fake_k6
ENV
out=$(case_out nightly)
run_cmd env FAKE_K6_CALLS="$(case_calls nightly)" FAKE_K6_ENV_FILE="$(case_env nightly)" \
  "$nightly" --env "$nightly_env" --out-dir "$out" --k6 "$fake_k6"
assert_status 'nightly wrapper runs all scenarios' 0
assert_contains 'nightly wrapper forwards the verdict' 'LOAD: PASS'

# --- scenario source contract and JavaScript checks -----------------------

for required in \
  'export const options' \
  'slaThresholds'; do
  for script in "$root"/scripts/load/k6/*.js; do
    case "$script" in
      */warmup-poll.js) continue ;;
    esac
    if grep -q -- "$required" "$script"; then pass; else fail_case "scenario source keeps $required" "$script"; fi
  done
done
# The warmup pays the cold path before a cutover; gating it on the steady SLA
# would fail on the very cost it exists to absorb. It fails on request errors
# only, and the steady window that follows judges latency.
assert_file_contains 'the warmup fails on failed checks' \
  "checks: \['rate==1'\]" "$root/scripts/load/k6/warmup-poll.js"
assert_file_contains 'the warmup fails on HTTP errors' \
  "http_req_failed: \['rate==0'\]" "$root/scripts/load/k6/warmup-poll.js"
assert_file_contains 'the warmup is a per-VU steady-cadence scenario' \
  'per-vu-iterations' "$root/scripts/load/k6/warmup-poll.js"
assert_file_contains 'the warmup sleeps at the steady cadence' \
  'sleep(INTERVAL_S - elapsed)' "$root/scripts/load/k6/warmup-poll.js"
assert_file_contains 'the warmup measures the warm rounds' \
  'warmup_measure_ms' "$root/scripts/load/k6/warmup-poll.js"
assert_file_contains 'the warmup measures only after the cold rounds' \
  '__ITER >= MEASURE_FROM' "$root/scripts/load/k6/warmup-poll.js"
assert_file_not_contains 'the warmup does not gate the cold burst on the SLA' \
  'slaThresholds' "$root/scripts/load/k6/warmup-poll.js"
assert_file_contains 'drain mirrors the plugin replay cursor' 'replayFromChangeId' "$root/scripts/load/k6/drain-106-pages.js"
assert_file_contains 'drain counts pages' 'drain_pages' "$root/scripts/load/k6/drain-106-pages.js"
assert_file_contains 'leaderboard uses an arrival-rate executor' 'constant-arrival-rate' "$root/scripts/load/k6/leaderboard-peak.js"
assert_file_contains 'steady uses a constant-VU executor' 'constant-vus' "$root/scripts/load/k6/steady-poll.js"
assert_file_contains 'drain records completeness' 'drain_complete' "$root/scripts/load/k6/drain-106-pages.js"
assert_file_contains 'leaderboard uses the global iteration index' 'iterationInTest' \
  "$root/scripts/load/k6/leaderboard-peak.js"
assert_file_contains 'leaderboard balances keys with keyIndex' 'keyIndex' \
  "$root/scripts/load/k6/leaderboard-peak.js"

if command -v node >/dev/null 2>&1; then
  jsdir="$fixture/js"
  mkdir -p "$jsdir"
  cp -R "$root/scripts/load/k6/." "$jsdir/"
  printf '{"type":"module"}\n' >"$jsdir/package.json"
  js_failed=0
  while IFS= read -r js; do
    if ! node --check "$js" >/dev/null 2>&1; then
      js_failed=1
      fail_case 'scenario JavaScript parses' "$js"
    fi
  done < <(find "$jsdir" -name '*.js' -type f | sort)
  [ "$js_failed" -eq 0 ] && pass

  cat >"$jsdir/check.mjs" <<'JS'
import assert from 'node:assert/strict';
import { leaderboardUrl, pullBody, pullUrl, trimBase } from './lib/urls.js';
import { summarize } from './lib/summary.js';
import { isDrainComplete } from './lib/drain.js';
import { keyIndex } from './lib/leaderboard.js';

const base = 'http://127.0.0.1:18080/ctt-server/';
assert.equal(trimBase(base), 'http://127.0.0.1:18080/ctt-server');
assert.equal(pullUrl(base), 'http://127.0.0.1:18080/ctt-server/api/v1/sync/pull');
assert.equal(keyIndex(0, 4), 0);
assert.equal(keyIndex(3, 4), 3);
assert.equal(keyIndex(4, 4), 0);
assert.equal(keyIndex(159, 4), 3);
const keyCounts = [0, 0, 0, 0];
for (let iteration = 0; iteration < 160; iteration += 1) {
  keyCounts[keyIndex(iteration, 4)] += 1;
}
assert.deepEqual(keyCounts, [40, 40, 40, 40]);
assert.equal(
  leaderboardUrl(base, { dimension: 'TOTAL', period: '', limit: 20 }),
  'http://127.0.0.1:18080/ctt-server/api/v1/leaderboard?dimension=TOTAL&limit=20'
);
assert.equal(
  leaderboardUrl(base, { dimension: 'GROWTH', period: 'WEEK', limit: 50 }),
  'http://127.0.0.1:18080/ctt-server/api/v1/leaderboard?dimension=GROWTH&limit=50&period=WEEK'
);
assert.equal(
  leaderboardUrl(base, { dimension: 'LANGUAGE', language: 'C++', period: '', limit: 20 }),
  'http://127.0.0.1:18080/ctt-server/api/v1/leaderboard?dimension=LANGUAGE&limit=20&language=C%2B%2B'
);
assert.deepEqual(JSON.parse(pullBody({ deviceId: 'd', cursor: 0 })), {
  deviceId: 'd',
  lastPulledChangeId: 0,
});
assert.deepEqual(JSON.parse(pullBody({ deviceId: 'd', cursor: 7, replayFromChangeId: 7 })), {
  deviceId: 'd',
  lastPulledChangeId: 7,
  replayFromChangeId: 7,
});
assert.throws(() => trimBase(''), /base URL/);

globalThis.__ENV = {
  CTT_LOAD_SCENARIO_NAME: 'drain',
  CTT_LOAD_SUMMARY_PATH: '/tmp/ctt-load-summary.json',
};
const drainSummary = summarize({
  metrics: {
    http_req_duration: { values: { 'p(95)': 12.5 } },
    http_reqs: { values: { count: 106 } },
    data_received: { values: { count: 4096 } },
    server_errors: { values: { rate: 0.01 } },
    rate_limited: { values: { rate: 0 } },
    client_errors: { values: { rate: 0 } },
    drain_pages: { values: { count: 106 } },
    drain_body_bytes: { values: { count: 1024 } },
    drain_duration_ms: { values: { 'p(95)': 5000 } },
    drain_complete: { values: { rate: 1 } },
  },
  state: { testRunDurationMs: 6000 },
});
assert.deepEqual(JSON.parse(drainSummary['/tmp/ctt-load-summary.json']), {
  scenario: 'drain',
  p95_ms: 12.5,
  duration_ms: 6000,
  requests: 106,
  data_received_bytes: 4096,
  server_error_rate: 0.01,
  rate_limited_rate: 0,
  client_error_rate: 0,
  drain_pages: 106,
  drain_payload_bytes: 1024,
  drain_duration_ms: 5000,
  drain_complete: 1,
  missing_metrics: [],
});

globalThis.__ENV = {
  CTT_LOAD_SCENARIO_NAME: 'steady',
  CTT_LOAD_SUMMARY_PATH: '/tmp/ctt-load-flat.json',
};
const flatSummary = summarize({
  metrics: {
    http_req_duration: { 'p(95)': 3 },
    http_reqs: { count: 2 },
    data_received: { count: 10 },
    server_errors: { value: 0 },
    rate_limited: { value: 0 },
    client_errors: { value: 0 },
  },
  state: { testRunDurationMs: 0 },
});
assert.deepEqual(JSON.parse(flatSummary['/tmp/ctt-load-flat.json']), {
  scenario: 'steady',
  p95_ms: 3,
  duration_ms: 0,
  requests: 2,
  data_received_bytes: 10,
  server_error_rate: 0,
  rate_limited_rate: 0,
  client_error_rate: 0,
  missing_metrics: [],
});

assert.equal(
  isDrainComplete({ pages: 106, expectedPages: 106, hasMore: false, stalled: false }),
  true
);
assert.equal(
  isDrainComplete({ pages: 106, expectedPages: 106, hasMore: true, stalled: false }),
  false
);
assert.equal(
  isDrainComplete({ pages: 105, expectedPages: 106, hasMore: false, stalled: false }),
  false
);
assert.equal(
  isDrainComplete({ pages: 106, expectedPages: 106, hasMore: false, stalled: true }),
  false
);

globalThis.__ENV = {
  CTT_LOAD_SCENARIO_NAME: 'steady',
  CTT_LOAD_SUMMARY_PATH: '/tmp/ctt-load-missing.json',
};
const missingSummary = summarize({
  metrics: {
    http_req_duration: { values: { 'p(95)': 3 } },
    http_reqs: { values: { count: 2 } },
    data_received: { values: { count: 10 } },
    rate_limited: { values: { rate: 0 } },
    client_errors: { values: { rate: 0 } },
  },
  state: { testRunDurationMs: 1000 },
});
const missing = JSON.parse(missingSummary['/tmp/ctt-load-missing.json']);
assert.deepEqual(missing.missing_metrics, ['server_errors']);
assert.equal('server_error_rate' in missing, false);

globalThis.__ENV = {
  CTT_LOAD_SCENARIO_NAME: 'leaderboard',
  CTT_LOAD_SUMMARY_PATH: '/tmp/ctt-load-lb.json',
};
const lbSummary = summarize({
  metrics: {
    http_req_duration: { values: { 'p(95)': 1 } },
    http_reqs: { values: { count: 2 } },
    data_received: { values: { count: 4 } },
    server_errors: { values: { rate: 0 } },
    rate_limited: { values: { rate: 0 } },
    client_errors: { values: { rate: 0 } },
  },
  state: { testRunDurationMs: 1000 },
});
const lb = JSON.parse(lbSummary['/tmp/ctt-load-lb.json']);
assert.equal('dropped_iterations' in lb, false);
assert.deepEqual(lb.missing_metrics, []);
JS
  if node "$jsdir/check.mjs" >/dev/null 2>&1; then
    pass
  else
    fail_case 'pure URL/body helpers keep the API contract' 'node check failed'
  fi
else
  printf 'SKIP: node is not installed; JavaScript syntax and helper checks not executed\n'
fi

if [ "${LOAD_TEST_NO_RECURSE:-0}" != '1' ]; then
  # Run the suite once more with hostile inherited values. The child clears
  # them at startup, so a green child proves the result is independent of the
  # caller's shell.
  run_cmd env CTT_LOAD_MIN_EGRESS_MBPS=1000 FAKE_K6_MODE=crash \
    CTT_LOAD_API_KEY=not-a-key CTT_LOAD_DEVICE_ID=not-a-uuid \
    LOAD_TEST_NO_RECURSE=1 "$root/scripts/load/tests/load-harness-test.sh"
  assert_status 'inherited harness variables cannot change the suite' 0
  assert_contains 'the polluted child suite still passes' 'load-harness: PASS'
fi

if [ "$failures" -eq 0 ]; then
  printf 'load-harness: PASS (%d checks)\n' "$checks"
  exit 0
fi
printf 'load-harness: FAIL (%d failures, %d checks)\n' "$failures" "$checks" >&2
exit 1
