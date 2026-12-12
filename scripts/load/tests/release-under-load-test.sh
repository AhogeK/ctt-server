#!/usr/bin/env bash
# Behaviour tests for the P5.2 cutover-under-load wrapper.
#
# The wrapper is copied into a throwaway checkout whose pinned paths contain a
# stub release and a stub P5.1 runner. A stub curl answers Prometheus with
# values in seconds, exactly like histogram_quantile over the seconds buckets.
# This keeps ordering, units, baseline arithmetic, evidence, cleanup and exit
# codes deterministic without k6, Docker or a staging stack.
set -uo pipefail

for prefix in CTT_ FAKE_; do
  for name in $(env | sed -n "s/^\(${prefix}[A-Za-z0-9_]*\)=.*/\1/p"); do
    unset "$name"
  done
done

root=$(git rev-parse --show-toplevel)
cd "$root"
failures=0
checks=0

pass() { checks=$((checks + 1)); }
fail_case() {
  failures=$((failures + 1))
  printf 'FAIL: %s — %s\n' "$1" "$2" >&2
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
assert_eq() {
  if [ "$2" = "$3" ]; then pass; else fail_case "$1" "expected [$2], got [$3]"; fi
}
assert_pid_stopped() {
  local pid=$1 deadline=$((SECONDS + 4)) state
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
holder_pid=''
cleanup_fixture() {
  if [ -n "${holder_pid:-}" ]; then
    kill "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true
  fi
  rm -rf "$fixture"
}
trap cleanup_fixture EXIT

# A minimal checkout with the wrapper and its real configuration, plus stubs at
repo="$fixture/repo"
mkdir -p "$repo/scripts/load/lib" "$repo/deploy/staging" "$repo/deploy/lib"
repo=$(cd "$repo" && pwd -P)
cp "$root/scripts/load/release-under-load.sh" "$repo/scripts/load/"
cp "$root/scripts/load/lib/config.sh" "$repo/scripts/load/lib/"
cp "$root/scripts/load/warmup-colour.sh" "$repo/scripts/load/"
cp "$root/deploy/staging/stack.env" "$repo/deploy/staging/"
cp "$root/deploy/lib/load-stack.sh" "$repo/deploy/lib/"
script="$repo/scripts/load/release-under-load.sh"
chmod +x "$script"
fake_release="$repo/deploy/staging/release.sh"
fake_load="$repo/scripts/load/run.sh"

fake_curl="$fixture/fake-curl"
cat >"$fake_curl" <<'STUB'
#!/usr/bin/env bash
# Stub curl: Prometheus query, readiness and edge status. P95 values are in
# seconds, matching histogram_quantile over http_server_requests_seconds.
set -u
start_marker=${FAKE_CURL_RELEASE_MARKER:-/nonexistent-start}
done_marker=${FAKE_CURL_RELEASE_DONE_MARKER:-/nonexistent-done}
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
    if [ -f "$done_marker" ] && [ -n "${FAKE_CURL_EDGE_CODE_FINAL:-}" ]; then
      printf '%s' "$FAKE_CURL_EDGE_CODE_FINAL"
    elif [ -f "$start_marker" ] && [ -n "${FAKE_CURL_EDGE_CODE_OBS:-}" ]; then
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
[ -f "$start_marker" ] && obs=1
fin=0
[ -f "$done_marker" ] && fin=1
pick() {
  local base=$1 obs_name=$2 final_name=$3
  if [ "$fin" = 1 ] && [ -n "${!final_name:-}" ]; then
    printf '%s' "${!final_name}"
  elif [ "$obs" = 1 ] && [ -n "${!obs_name:-}" ]; then
    printf '%s' "${!obs_name}"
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
  *probe_success*)
    emit "$(pick "${FAKE_CURL_PROBE:-1}" FAKE_CURL_PROBE_OBS FAKE_CURL_PROBE_FINAL)"
    ;;
  *'status=~"5.."'*)
    emit "$(pick "${FAKE_CURL_5XX:-0}" FAKE_CURL_5XX_OBS FAKE_CURL_5XX_FINAL)"
    ;;
  *histogram_quantile*)
    switched=0
    [ -f "${CTT_RELEASE_SWITCH_MARKER:-/nonexistent-switch}" ] && switched=1
    target=0
    case "$query" in *'slot="green"'*) target=1 ;; esac
    missing_target=0
    if [ "$target" = 1 ] && [ "$switched" = 1 ] &&
       [ -n "${FAKE_CURL_P95_TARGET_MISSING_FILE:-}" ]; then
      n=0
      [ -f "$FAKE_CURL_P95_TARGET_MISSING_FILE" ] &&
        n=$(cat "$FAKE_CURL_P95_TARGET_MISSING_FILE" 2>/dev/null || printf '0')
      case "$n" in '' | *[!0-9]*) n=0 ;; esac
      if [ "$n" -gt 0 ]; then
        printf '%s' "$((n - 1))" >"$FAKE_CURL_P95_TARGET_MISSING_FILE"
        missing_target=1
      fi
    fi
    if [ "$missing_target" = 1 ]; then
      emit MISSING
    elif [ "$target" = 1 ] && [ -n "${FAKE_CURL_P95_TARGET:-}" ]; then
      emit "$FAKE_CURL_P95_TARGET"
    elif [ "$switched" = 1 ] && [ -n "${FAKE_CURL_P95_POST_SWITCH:-}" ]; then
      emit "$FAKE_CURL_P95_POST_SWITCH"
    elif [ "$obs" = 1 ] && [ -n "${FAKE_CURL_P95_PREP:-}" ]; then
      emit "$FAKE_CURL_P95_PREP"
    else
      emit "$(pick "${FAKE_CURL_P95:-0.040}" FAKE_CURL_P95_OBS FAKE_CURL_P95_FINAL)"
    fi
    ;;
  *'rate(http_server_requests_seconds_count'*)
    emit "$(pick "${FAKE_CURL_RATE:-1}" FAKE_CURL_RATE_OBS FAKE_CURL_RATE_FINAL)"
    ;;
  *) emit "${FAKE_CURL_OTHER:-0}" ;;
esac
exit 0
STUB
chmod +x "$fake_curl"

cat >"$fake_load" <<'STUB'
#!/usr/bin/env bash
# Stub for the pinned P5.1 runner. It records the invocation, starts a child so
# cleanup can be proven to take the whole group, and can ignore TERM.
set -u
printf '%s\n' "$*" >"${FAKE_LOAD_ARGS_FILE:?}"
env | grep '^CTT_' | sort >"${FAKE_LOAD_ENV_FILE:?}"
printf '%s\n' "$$" >"${FAKE_LOAD_PID_FILE:?}"
printf '%s\n' 'stub load started'
if [ "${FAKE_LOAD_IGNORE_TERM:-0}" = '1' ]; then
  bash -c 'trap "" TERM INT; sleep 60' &
else
  sleep 60 &
fi
child=$!
printf '%s\n' "$child" >"${FAKE_LOAD_CHILD_FILE:?}"
if [ -n "${FAKE_LOAD_EXIT_AFTER:-}" ]; then
  sleep "$FAKE_LOAD_EXIT_AFTER"
  exit "${FAKE_LOAD_EXIT:-1}"
fi
if [ "${FAKE_LOAD_IGNORE_TERM:-0}" = '1' ]; then
  trap '' TERM INT
else
  trap 'kill "$child" 2>/dev/null; exit 143' TERM INT
fi
wait "$child"
STUB
chmod +x "$fake_load"

cat >"$fake_release" <<'STUB'
#!/usr/bin/env bash
# Stub for the pinned staging release. It marks the start (observation values
# apply), can kill the load leader with a chosen signal, and marks done just
# before returning so the wrapper's trailing sample sees it.
set -u
printf '%s\n' "$*" >"${FAKE_RELEASE_ARGS_FILE:?}"
printf '%s\n' "${CTT_STACK_FILE:-}" >"${FAKE_RELEASE_STACK_FILE:-/dev/null}"
printf '%s\n' "${CTT_RELEASE_WARMUP:-}" >"${FAKE_RELEASE_WARMUP_FILE:-/dev/null}"
printf '%s\n' "${CTT_RELEASE_WARMUP_TIMEOUT_S:-}" >"${FAKE_RELEASE_WARMUP_TIMEOUT_FILE:-/dev/null}"
printf '%s\n' "${CTT_RELEASE_WARMUP_SETTLE_S:-}" >"${FAKE_RELEASE_WARMUP_SETTLE_FILE:-/dev/null}"
printf '%s\n' "${CTT_WARMUP_K6:-}" >"${FAKE_RELEASE_WARMUP_K6_FILE:-/dev/null}"
printf 'stub release: %s\n' "$*"
if [ -n "${FAKE_CURL_RELEASE_MARKER:-}" ]; then
  : >"$FAKE_CURL_RELEASE_MARKER"
fi
if [ -n "${FAKE_RELEASE_PREP_SLEEP:-}" ]; then
  sleep "$FAKE_RELEASE_PREP_SLEEP"
fi
if [ -n "${CTT_RELEASE_SWITCH_MARKER:-}" ]; then
  if [ -n "${FAKE_RELEASE_SWITCH_AFTER:-}" ]; then
    ( sleep "$FAKE_RELEASE_SWITCH_AFTER"; date +%s >"$CTT_RELEASE_SWITCH_MARKER" ) &
  else
    date +%s >"$CTT_RELEASE_SWITCH_MARKER"
  fi
fi
if [ -n "${FAKE_RELEASE_KILL_LOAD_AFTER:-}" ]; then
  (
    sleep "$FAKE_RELEASE_KILL_LOAD_AFTER"
    kill "-${FAKE_RELEASE_KILL_LOAD_SIGNAL:-TERM}" "$(cat "${FAKE_LOAD_PID_FILE:?}")" 2>/dev/null || true
  ) &
fi
sleep "${FAKE_RELEASE_SLEEP:-1.5}"
if [ -n "${FAKE_CURL_RELEASE_DONE_MARKER:-}" ]; then
  : >"$FAKE_CURL_RELEASE_DONE_MARKER"
fi
exit "${FAKE_RELEASE_EXIT:-0}"
STUB
chmod +x "$fake_release"

api_key='cttak_cutover_test_key_0123456789'
poison_bin="$fixture/poison-bin"
mkdir -p "$poison_bin"
cat >"$poison_bin/pgrep" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${FAKE_PGREP_LOG:-/dev/null}"
exit 1
STUB
chmod +x "$poison_bin/pgrep"
cat >"$poison_bin/flock" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${FAKE_FLOCK_LOG:-/dev/null}"
exit 2
STUB
chmod +x "$poison_bin/flock"
flock_log="$fixture/flock-calls"
pgrep_log="$fixture/pgrep-calls"
device='3f2a1b4c-5d6e-4f7a-8b9c-0d1e2f3a4b5c'

# The wrapper takes flock(1) only when CTT_CUTOVER_LOCK_FILE is set. The CI
# runner has util-linux; macOS does not, so a real flock(2) is bridged through
# Python when needed. Both forms the wrapper and these tests use are supported.
lock_bin_dir="$fixture/lock-bin"
mkdir -p "$lock_bin_dir"
lock_tool=''
if command -v flock >/dev/null 2>&1 &&
  [ "$(command -v flock)" != 'flock' ]; then
  ln -s "$(command -v flock)" "$lock_bin_dir/flock"
  lock_tool="$lock_bin_dir/flock"
elif command -v python3 >/dev/null 2>&1; then
  cat >"$lock_bin_dir/flock" <<'STUB'
#!/usr/bin/env bash
# flock(1) subset backed by Python's flock(2), for hosts without util-linux.
set -u
[ "${1:-}" = '-n' ] && [ $# -ge 2 ] || exit 2
exec python3 -c '
import fcntl, sys
target = sys.argv[1]
try:
    if target.isdigit():
        fcntl.flock(int(target), fcntl.LOCK_EX | fcntl.LOCK_NB)
    else:
        with open(target, "a+b") as fh:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError:
    raise SystemExit(1)
' "$2"
STUB
  chmod +x "$lock_bin_dir/flock"
  lock_tool="$lock_bin_dir/flock"
fi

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
  release_stack="$case_dir/release.stack"
  release_warmup="$case_dir/release.warmup"
  release_warmup_timeout="$case_dir/release.warmup_timeout"
  release_warmup_settle="$case_dir/release.warmup_settle"
  release_warmup_k6="$case_dir/release.warmup_k6"
  marker="$case_dir/release.started"
  done_marker="$case_dir/release.done"
  curl_queries="$case_dir/queries.log"
  curl_args="$case_dir/curl.args"
  common=(
    "CTT_CUTOVER_CURL_BIN=$fake_curl"
    "CTT_CUTOVER_BASELINE_S=1"
    "CTT_CUTOVER_SAMPLE_INTERVAL_S=1"
    "CTT_CUTOVER_LOAD_START_TIMEOUT_S=$start_timeout"
    "CTT_CUTOVER_LOAD_STOP_TIMEOUT_S=2"
    "CTT_CUTOVER_MIN_REQUEST_RATE=0.2"
    "CTT_CUTOVER_P95_GRACE_S=0"
    "CTT_LOAD_API_KEY=$api_key"
    "CTT_LOAD_DEVICE_ID=$device"
    "FAKE_LOAD_ARGS_FILE=$load_args"
    "FAKE_LOAD_ENV_FILE=$load_env"
    "FAKE_LOAD_PID_FILE=$load_pid"
    "FAKE_LOAD_CHILD_FILE=$load_child"
    "FAKE_RELEASE_ARGS_FILE=$release_args"
    "FAKE_RELEASE_STACK_FILE=$release_stack"
    "FAKE_RELEASE_WARMUP_FILE=$release_warmup"
    "FAKE_RELEASE_WARMUP_TIMEOUT_FILE=$release_warmup_timeout"
    "FAKE_RELEASE_WARMUP_SETTLE_FILE=$release_warmup_settle"
    "FAKE_RELEASE_WARMUP_K6_FILE=$release_warmup_k6"
    "FAKE_RELEASE_SLEEP=$release_sleep"
    "FAKE_CURL_RELEASE_MARKER=$marker"
    "FAKE_CURL_RELEASE_DONE_MARKER=$done_marker"
    "FAKE_CURL_QUERY_LOG=$curl_queries"
    "FAKE_CURL_ARGS_LOG=$curl_args"
  )
}

wait_for_path() {
  local path=$1 deadline=$((SECONDS + 5))
  while [ ! -e "$path" ]; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.05
  done
}

lock_free() {
  "$lock_tool" -n "$1" true 2>/dev/null
}
wait_for_lock_busy() {
  local lock=$1 deadline=$((SECONDS + 5))
  while lock_free "$lock"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.05
  done
}
wait_for_lock_free() {
  local lock=$1 deadline=$((SECONDS + 5))
  while ! lock_free "$lock"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.05
  done
}

# Hold the lock from another process, the way the P5.1 nightly wrapper does:
# fd 9 is opened and locked, then the process sleeps with it open.
start_lock_holder() {
  local lock=$1 ready=$2
  : >"$lock"
  rm -f "$ready"
  PATH="$lock_bin_dir:$PATH" bash -c '
    exec 9>"$1" || exit 1
    flock -n 9 || exit 1
    : >"$2"
    exec sleep 30
  ' _ "$lock" "$ready" &
  holder_pid=$!
  wait_for_path "$ready" ||
    fail_case 'the test lock holder starts' "no ready marker: $ready"
}
stop_lock_holder() {
  local lock=$1
  [ -n "${holder_pid:-}" ] || return 0
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true
  holder_pid=''
  wait_for_lock_free "$lock" ||
    fail_case 'the test lock is released' "lock still busy: $lock"
}

evil="$fixture/evil-command"
printf '#!/usr/bin/env bash\nexit 0\n' >"$evil"
chmod +x "$evil"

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

run_cmd env CTT_STACK_FILE="$root/deploy/local/stack.env" "$script" green
assert_status 'a non-staging stack is refused' 2
assert_contains 'the staging stack is the only accepted file' 'deploy/staging/stack.env'

cp "$root/deploy/staging/stack.env" "$fixture/staging-copy.env"
run_cmd env CTT_STACK_FILE="$fixture/staging-copy.env" "$script" green
assert_status 'a stack file outside deploy/staging is refused' 2

env_file="$fixture/local.env"
printf 'CTT_STACK_FILE=%s/deploy/local/stack.env\n' "$root" >"$env_file"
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

run_cmd env "$script" green -- blue
assert_status 'a different colour after -- is a usage error' 2
assert_contains 'the colour after -- is refused' 'colour is selected before --'

run_cmd env "$script" green -- green
assert_status 'a repeated colour after -- is a usage error' 2
assert_contains 'the repeated colour is refused' 'colour is selected before --'

run_cmd env CTT_LOAD_BASE_URL='http://127.0.0.1:18080/ctt-server' "$script" green
assert_status 'a load target on another stack port is refused' 2
assert_contains 'the staging edge port is named' '28080'

run_cmd env CTT_LOAD_BASE_URL='http://user:secret@127.0.0.1:28080/ctt-server' "$script" green
assert_status 'credentials in the load target are refused' 2
assert_not_contains 'the load URL secret is not echoed' 'secret'

run_cmd env CTT_LOAD_DURATION=1s "$script" green --observe 1
assert_status 'a load shorter than baseline plus window is refused' 2
run_cmd env CTT_LOAD_BASE_URL='http://127.0.0.1:28080/prod/ctt-server' "$script" green
assert_status 'a load path below /ctt-server is refused' 2
assert_contains 'the path must be exactly /ctt-server' 'path must be exactly /ctt-server'

run_cmd env CTT_LOAD_DURATION=1m CTT_CUTOVER_PREP_ALLOWANCE_S=60 \
  CTT_CUTOVER_SAMPLE_INTERVAL_S=1 "$script" green --baseline 1 --observe 1
assert_status 'a load that expires during preparation is refused' 2
assert_contains 'the preparation allowance is named' 'preparation allowance'

run_cmd env CTT_CUTOVER_PREP_ALLOWANCE_S=abc "$script" green
assert_status 'a non-numeric preparation allowance is a usage error' 2

run_cmd env "$script" --bogus
assert_status 'an unknown option is a usage error' 2

start_case release-override
run_cmd env "${common[@]}" "$script" green --observe 1 --release "$evil"
assert_status 'a release outside the checkout is refused' 2
assert_file_absent 'no load starts for a release override' "$load_args"

start_case runner-override
run_cmd env "${common[@]}" "$script" green --observe 1 --load-runner "$evil"
assert_status 'a load runner outside the checkout is refused' 2
assert_file_absent 'no load starts for a runner override' "$load_args"

start_case env-release-override
run_cmd env "${common[@]}" "CTT_CUTOVER_RELEASE=$evil" "$script" green --observe 1
assert_status 'an environment release override is refused' 2
assert_file_absent 'no load starts for an environment release override' "$load_args"

start_case missing-release
chmod -x "$fake_release"
run_cmd env "${common[@]}" "$script" green --observe 1
chmod +x "$fake_release"
assert_status 'a non-executable pinned release is a dependency failure' 3
assert_file_absent 'no load starts when the pinned release cannot run' "$load_args"

start_case missing-runner
chmod -x "$fake_load"
run_cmd env "${common[@]}" "$script" green --observe 1
chmod +x "$fake_load"
assert_status 'a non-executable pinned load runner is a dependency failure' 3
assert_file_absent 'no load starts when the pinned runner cannot run' "$load_args"

start_case missing-warmup
chmod -x "$repo/scripts/load/warmup-colour.sh"
run_cmd env "${common[@]}" "$script" green --observe 1
chmod +x "$repo/scripts/load/warmup-colour.sh"
assert_status 'a non-executable pinned warmup is a dependency failure' 3
assert_file_absent 'no load starts when the pinned warmup cannot run' "$load_args"

start_case missing-curl
run_cmd env "${common[@]}" "CTT_CUTOVER_CURL_BIN=$fixture/no-curl" "$script" green --observe 1
assert_status 'a missing curl is a dependency failure' 3
assert_file_absent 'no load starts when curl is missing' "$load_args"

# --- pass ----------------------------------------------------------------

start_case pass
mkdir -p "$out"
: >"$out/.sampling-stop"
run_cmd env "${common[@]}" "$script" green --observe 1 --out-dir "$out" -- --no-jar
assert_status 'a clean cutover under load exits zero' 0
assert_contains 'the pass verdict is printed' 'CUTOVER: PASS'
assert_contains 'the pass verdict names the evidence directory' "evidence=$out"

assert_file_contains 'the P5.1 steady scenario is the load' '--scenario steady' "$load_args"
assert_file_contains 'the load targets the staging edge' '--base-url http://127.0.0.1:28080/ctt-server' "$load_args"
assert_file_contains 'the load keeps its summary inside evidence' "--out-dir $out/load" "$load_args"
assert_file_contains 'the load duration spans the window' 'CTT_LOAD_DURATION=1h' "$load_env"
assert_file_contains 'the load child gets the pinned staging stack' "CTT_STACK_FILE=$repo/deploy/staging/stack.env" "$load_env"
assert_file_contains 'the release child gets the pinned staging stack' "$repo/deploy/staging/stack.env" "$release_stack"
assert_file_contains 'the release gets the chosen colour and window' 'green --observe 1' "$release_args"
assert_file_contains 'release arguments pass through after --' '--no-jar' "$release_args"
assert_file_contains 'the release is told the pinned warmup' \
  "$repo/scripts/load/warmup-colour.sh" "$release_warmup"
assert_file_contains 'the warmup timeout is explicit' '420' "$release_warmup_timeout"
assert_file_contains 'the warmup settle covers the p95 window' '65' "$release_warmup_settle"
assert_file_contains 'the evidence records the staging stack' 'stack_file=deploy/staging/stack.env' "$out/environment.txt"
assert_file_contains 'the evidence records the baseline' 'baseline_p95_ms=40.000' "$out/verdict.txt"
assert_file_contains 'the p95 limit is explicit' 'p95_limit_ms=110.000' "$out/verdict.txt"
assert_file_contains 'the p95 rule is explicit' 'p95_rule=min(max_ms, median_baseline_ms*factor+allowance_ms)' "$out/verdict.txt"
assert_file_contains 'the 5xx rule is explicit' 'fivexx_rule=' "$out/verdict.txt"
assert_file_contains 'the verdict is pass' 'verdict=PASS' "$out/verdict.txt"
assert_file_contains 'the observation sampled the window' 'samples=' "$out/verdict.txt"
assert_file_contains 'the evidence reports p95 in milliseconds' 'max_p95_ms=40.000' "$out/verdict.txt"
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
assert_file_absent 'a stale stop file is removed from a reused out-dir' "$out/.sampling-stop"
assert_file_exists 'the trailing sample has its own evidence file' "$out/final-sample.tsv"
assert_file_contains 'the evidence records the window elapsed' 'window_elapsed_s=' "$out/verdict.txt"
obs_rows=$(awk 'END { print NR - 1 }' "$out/samples.tsv")
final_rows=$(awk 'END { print NR - 1 }' "$out/final-sample.tsv")
verdict_samples=$(sed -n 's/^samples=//p' "$out/verdict.txt")
assert_eq 'the verdict counts only observation samples' "$obs_rows" "$verdict_samples"
assert_eq 'the trailing sample is kept once, outside the window' '1' "$final_rows"
if [ "$obs_rows" -ge 1 ]; then
  pass
else
  fail_case 'a stale stop file cannot skip the window' "samples.tsv holds $obs_rows rows"
fi

start_case prep-p95 3 3
run_cmd env "${common[@]}" FAKE_CURL_P95=0.040 FAKE_CURL_P95_PREP=0.500 \
  FAKE_CURL_P95_POST_SWITCH=0.040 FAKE_RELEASE_SWITCH_AFTER=1.5 \
  "$script" green --observe 1 --out-dir "$out" -- --no-jar
assert_status 'a cold preparation sample does not fail the serving p95' 0
assert_contains 'the cutover passes with a cold preparation' 'CUTOVER: PASS'
assert_file_contains 'the preparation p95 is retained for diagnosis' \
  '500.000' "$out/warmup.tsv"
assert_file_not_contains 'the post-switch p95 series excludes the cold preparation' \
  '500.000' "$out/samples.tsv"

start_case post-switch-target-only
run_cmd env "${common[@]}" FAKE_CURL_P95=0.040 FAKE_CURL_P95_POST_SWITCH=0.500 \
  FAKE_CURL_P95_TARGET=0.040 "$script" green --observe 1 --out-dir "$out" -- --no-jar
assert_status 'the serving-colour p95 is judged alone after the switch' 0
assert_contains 'the combined context cannot fail the target-only gate' 'CUTOVER: PASS'
assert_file_contains 'the combined post-switch p95 is retained as context' \
  '500.000' "$out/combined-p95.tsv"
assert_file_not_contains 'the judged samples use the target slot only' \
  '500.000' "$out/samples.tsv"

start_case early-marker-short-window
run_cmd env "${common[@]}" FAKE_RELEASE_PREP_SLEEP=3 FAKE_RELEASE_SLEEP=0 \
  "$script" green --observe 2 --out-dir "$out" -- --no-jar
assert_status 'an early marker cannot hide a short post-switch window' 1
assert_contains 'a short post-switch window is red' 'window_coverage:'
assert_file_contains 'the evidence records the total release time separately' \
  'release_elapsed_s=' "$out/environment.txt"

start_case p95-grace-recovers
p95_missing="$case_dir/p95-missing"
printf '1' >"$p95_missing"
run_cmd env "${common[@]}" CTT_CUTOVER_P95_GRACE_S=1 \
  FAKE_CURL_P95_TARGET=0.040 FAKE_CURL_P95_TARGET_MISSING_FILE="$p95_missing" \
  FAKE_RELEASE_SLEEP=2 "$script" green --observe 1 --out-dir "$out" -- --no-jar
assert_status 'a first missing target p95 inside the grace passes' 0
assert_contains 'the grace recovers to a green window' 'CUTOVER: PASS'

start_case p95-grace-exceeded
p95_missing="$case_dir/p95-missing"
printf '100' >"$p95_missing"
run_cmd env "${common[@]}" CTT_CUTOVER_P95_GRACE_S=1 \
  FAKE_CURL_P95_TARGET=0.040 FAKE_CURL_P95_TARGET_MISSING_FILE="$p95_missing" \
  FAKE_RELEASE_SLEEP=4 "$script" green --observe 1 --out-dir "$out" -- --no-jar
assert_status 'a missing target p95 beyond the grace is red' 1
assert_contains 'the unavailable target p95 is named' 'p95_unavailable'

# --- p95 units and breaches ----------------------------------------------
start_case duration-boundary
run_cmd env "${common[@]}" CTT_LOAD_DURATION=62s CTT_CUTOVER_PREP_ALLOWANCE_S=60 \
  "$script" green --baseline 1 --observe 1 --out-dir "$out"
assert_status 'a load covering baseline, preparation and window is accepted' 0
assert_contains 'the boundary run passes' 'CUTOVER: PASS'
assert_file_contains 'the boundary duration reaches the runner' 'CTT_LOAD_DURATION=62s' "$load_env"
assert_file_contains 'the evidence records the preparation allowance' \
  'preparation_allowance_s=60' "$out/environment.txt"

start_case duration-below-boundary
run_cmd env "${common[@]}" CTT_LOAD_DURATION=61s CTT_CUTOVER_PREP_ALLOWANCE_S=60 \
  "$script" green --baseline 1 --observe 1 --out-dir "$out"
assert_status 'one second less than baseline, preparation and window is refused' 2
assert_contains 'the boundary failure names the preparation allowance' 'preparation allowance'
assert_file_absent 'no load starts below the duration boundary' "$load_args"

start_case normalized-url
run_cmd env "${common[@]}" CTT_LOAD_BASE_URL='http://127.0.0.1:28080/prod/../ctt-server' \
  "$script" green --observe 1 --out-dir "$out"
assert_status 'a path that resolves to /ctt-server is accepted' 0
assert_file_contains 'the load targets the normalised path' \
  '--base-url http://127.0.0.1:28080/ctt-server' "$load_args"
assert_file_contains 'the evidence records the normalised path' \
  'load_base_url=http://127.0.0.1:28080/ctt-server' "$out/environment.txt"

start_case p95-spike
run_cmd env "${common[@]}" FAKE_CURL_P95_OBS=0.150 "$script" green --observe 1 \
  --out-dir "$out"
assert_status 'an observation p95 spike exits non-zero' 1
assert_contains 'the spike is red' 'CUTOVER: RED'
assert_contains 'the spike reports milliseconds' 'p95_spike:150.000ms>110.000ms'
assert_file_contains 'the evidence keeps the spike reason in ms' 'p95_spike:150.000ms' "$out/verdict.txt"
assert_file_contains 'the evidence keeps the baseline in ms' 'baseline_p95_ms=40.000' "$out/verdict.txt"
assert_file_contains 'the evidence keeps the limit in ms' 'p95_limit_ms=110.000' "$out/verdict.txt"
assert_file_contains 'the evidence reports the observed p95 in ms' 'max_p95_ms=150.000' "$out/verdict.txt"
assert_pid_file_stopped 'the load runner is stopped after a p95 breach' "$load_pid"

start_case p95-unit-regression
run_cmd env "${common[@]}" FAKE_CURL_P95_OBS=0.250 "$script" green --observe 1 \
  --out-dir "$out"
assert_status '250 ms fails the 110 ms limit' 1
assert_contains '250 ms is reported in milliseconds' 'p95_spike:250.000ms>110.000ms'
assert_file_contains '250 ms is kept in the evidence' 'max_p95_ms=250.000' "$out/verdict.txt"

start_case fivexx
run_cmd env "${common[@]}" FAKE_CURL_5XX_OBS=2 "$script" green --observe 1 \
  --out-dir "$out"
assert_status 'an observation 5xx exits non-zero' 1
assert_contains 'the 5xx is red' 'CUTOVER: RED'
assert_contains 'the 5xx reason is named' 'fivexx'
assert_file_contains 'the evidence keeps the 5xx reason' 'fivexx' "$out/verdict.txt"
assert_pid_file_stopped 'the load runner is stopped after a 5xx breach' "$load_pid"

start_case baseline-fivexx
run_cmd env "${common[@]}" FAKE_CURL_5XX=1 "$script" green --observe 1 \
  --out-dir "$out"
assert_status 'a 5xx before the cutover exits non-zero' 1
assert_contains 'a baseline 5xx is red' 'CUTOVER: RED'
assert_file_absent 'the release does not start after a baseline 5xx' "$release_args"
assert_pid_file_stopped 'the load runner is stopped after a baseline breach' "$load_pid"

start_case baseline-missing
run_cmd env "${common[@]}" FAKE_CURL_P95=MISSING "$script" green --observe 1 \
  --out-dir "$out"
assert_status 'a missing baseline p95 exits non-zero' 1
assert_contains 'a missing baseline is red' 'CUTOVER: RED'
assert_contains 'the missing baseline names p95' 'p95'
assert_file_absent 'the release does not start without a baseline' "$release_args"
assert_pid_file_stopped 'the load runner is stopped after a missing baseline' "$load_pid"

start_case probe
run_cmd env "${common[@]}" FAKE_CURL_PROBE_OBS=0 "$script" green --observe 1 \
  --out-dir "$out"
assert_status 'a probe failure in the window exits non-zero' 1
assert_contains 'the probe failure is red' 'CUTOVER: RED'
assert_contains 'the probe failure names the probe' 'probe'
assert_pid_file_stopped 'the load runner is stopped after a probe breach' "$load_pid"

start_case edge
run_cmd env "${common[@]}" FAKE_CURL_EDGE_CODE_OBS=502 "$script" green --observe 1 \
  --out-dir "$out"
assert_status 'an edge 5xx in the window exits non-zero' 1
assert_contains 'the edge failure is red' 'CUTOVER: RED'
assert_contains 'the edge failure names the status' 'edge_http'
assert_pid_file_stopped 'the load runner is stopped after an edge breach' "$load_pid"

start_case missing-observation
run_cmd env "${common[@]}" FAKE_CURL_P95_OBS=MISSING "$script" green --observe 1 \
  --out-dir "$out"
assert_status 'an unmeasured observation p95 exits non-zero' 1
assert_contains 'the unmeasured window is red' 'CUTOVER: RED'
assert_contains 'the unmeasured window names p95' 'p95_unavailable'

start_case release-failure
run_cmd env "${common[@]}" FAKE_RELEASE_EXIT=1 "$script" green --observe 1 \
  --out-dir "$out"
assert_status 'a failed release exits non-zero' 1
assert_contains 'the failure is red' 'CUTOVER: RED'
assert_contains 'the failed release names its exit' 'release_exit:1'
assert_file_contains 'the evidence keeps the release exit' 'release_exit=1' "$out/verdict.txt"
assert_pid_file_stopped 'the load runner is stopped after a release failure' "$load_pid"

# --- trailing sample and process-group cleanup ---------------------------

start_case final-sample 3 1.5
run_cmd env "${common[@]}" FAKE_CURL_P95_FINAL=0.150 "$script" green --observe 1 \
  --out-dir "$out"
assert_status 'a breach in the trailing sample exits non-zero' 1
assert_contains 'the trailing sample is judged' 'p95_spike:150.000ms>110.000ms'
assert_file_contains 'the trailing sample is in the evidence' 'max_p95_ms=150.000' "$out/verdict.txt"

start_case short-window 3 0.1
run_cmd env "${common[@]}" "$script" green --observe 30 --out-dir "$out"
assert_status 'a release that returns before the requested window is red' 1
assert_contains 'the short window is named' 'window_coverage'
assert_file_contains 'the evidence keeps the short window' 'window_coverage' "$out/verdict.txt"

start_case load-death 3 2
run_cmd env "${common[@]}" "PATH=$poison_bin:$PATH" "FAKE_PGREP_LOG=$pgrep_log" \
  FAKE_LOAD_IGNORE_TERM=1 FAKE_RELEASE_KILL_LOAD_AFTER=0.3 \
  FAKE_RELEASE_KILL_LOAD_SIGNAL=KILL "$script" green --observe 1 --out-dir "$out"
assert_status 'a load leader killed inside the window exits non-zero' 1
assert_contains 'a dead load is red' 'CUTOVER: RED'
assert_contains 'the dead load is named' 'load_exited'
assert_pid_file_stopped 'the orphaned TERM-ignoring child is killed' "$load_child"
assert_file_absent 'process-group cleanup does not consult pgrep' "$pgrep_log"

start_case orphan-warmup 3 1.5
run_cmd env "${common[@]}" FAKE_LOAD_IGNORE_TERM=1 FAKE_LOAD_EXIT_AFTER=0 \
  "$script" green --observe 1 --out-dir "$out"
assert_status 'a leader that exits during warmup exits non-zero' 1
assert_contains 'the early exit is red' 'CUTOVER: RED'
assert_contains 'the early exit is named' 'load_exited'
assert_pid_file_stopped 'the warmup orphan is killed after the leader exits' "$load_child"

start_case prometheus
run_cmd env "${common[@]}" FAKE_CURL_PROM_READY=0 "$script" green --observe 1 \
  --out-dir "$out"
assert_status 'a Prometheus that does not answer exits non-zero' 1
assert_contains 'the Prometheus failure is red' 'CUTOVER: RED'
assert_contains 'the Prometheus failure names the dependency' 'prometheus'
assert_file_absent 'no load starts without Prometheus' "$load_args"

start_case prometheus-userinfo
run_cmd env "${common[@]}" FAKE_CURL_PROM_READY=0 \
  "CTT_PROMETHEUS_URL=http://user:secret@127.0.0.1:9190" "$script" green --observe 1 \
  --out-dir "$out"
assert_status 'a Prometheus URL with userinfo still fails cleanly' 1
assert_not_contains 'the Prometheus password is not printed' 'secret'
assert_not_contains 'the Prometheus userinfo is not printed' 'user@'
assert_file_contains 'the evidence keeps the host without userinfo' \
  'prometheus_url=http://127.0.0.1:9190' "$out/environment.txt"
assert_file_not_contains 'the evidence has no Prometheus password' 'secret' "$out/environment.txt"
assert_file_not_contains 'the evidence has no Prometheus userinfo' 'user@' "$out/environment.txt"

# --- the release warms the new colour before switching --------------------

# These cases run the real deploy/lib/release.sh against a throwaway checkout:
# docker, curl and sleep are stubs, and switch-colour.sh records whether the
# warmup ran before it. The warmup itself is a stub; the runner's own
# validation is covered below.
release_repo="$fixture/release-repo"
mkdir -p "$release_repo/deploy/lib" "$fixture/release-bin"
cp "$root/deploy/lib/release.sh" "$release_repo/deploy/lib/"
cp "$root/deploy/lib/load-stack.sh" "$release_repo/deploy/lib/"

cat >"$release_repo/deploy/lib/switch-colour.sh" <<'STUB'
#!/usr/bin/env bash
set -u
if [ $# -eq 0 ]; then
  printf 'blue active.caddy\n'
  exit 0
fi
seen=0
[ -s "${FAKE_WARMUP_LOG:-/nonexistent}" ] && seen=1
marker=0
[ -f "${CTT_RELEASE_SWITCH_MARKER:-/nonexistent}" ] && marker=1
if [ "$1" = blue ] && [ "${FAKE_SWITCH_BACK_FAIL:-0}" = 1 ]; then
  printf 'switch %s FAILED marker=%s\n' "$1" "$marker" >>"${FAKE_SWITCH_LOG:?}"
  printf 'switch %s FAILED marker=%s\n' "$1" "$marker" >>"${FAKE_ORDER_LOG:?}"
  exit 1
fi
printf 'switch %s marker=%s warmup_seen=%s\n' "$1" "$marker" "$seen" >>"${FAKE_SWITCH_LOG:?}"
printf 'switch %s marker=%s\n' "$1" "$marker" >>"${FAKE_ORDER_LOG:?}"
STUB
chmod +x "$release_repo/deploy/lib/switch-colour.sh"

cat >"$fixture/release-bin/docker" <<'STUB'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >>"${FAKE_STUB_LOG:?}"
exit 0
STUB
cat >"$fixture/release-bin/sleep" <<'STUB'
#!/usr/bin/env bash
printf 'sleep %s\n' "$*" >>"${FAKE_STUB_LOG:?}"
printf 'sleep %s\n' "$*" >>"${FAKE_ORDER_LOG:?}"
exit 0
STUB
chmod +x "$fixture/release-bin/docker" "$fixture/release-bin/sleep"

cat >"$fixture/release-bin/curl" <<'STUB'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >>"${FAKE_CURL_LOG:?}"
case "$*" in
  *'/-/ready'*) exit 0 ;;
  *'/actuator/health/readiness'*) exit 0 ;;
  *'/api/v1/config/public'*)
    case "$*" in *'%{http_code}'*) printf 200 ;; esac
    exit 0
    ;;
esac
value=0
case "$*" in
  *'count(rate('*) value=1 ;;
  *histogram_quantile*) value=0.04 ;;
  *probe_success*) value=1 ;;
esac
printf '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1,"%s"]}]}}\n' "$value"
exit 0
STUB
chmod +x "$fixture/release-bin/curl"

cat >"$fixture/warmup-stub" <<'STUB'
#!/usr/bin/env bash
printf 'colour=%s url=%s\n' "${CTT_TARGET_COLOUR:-}" "${CTT_TARGET_URL:-}" >"${FAKE_WARMUP_LOG:?}"
printf 'warmup %s %s\n' "${CTT_TARGET_COLOUR:-}" "${CTT_TARGET_URL:-}" >>"${FAKE_ORDER_LOG:?}"
exit "${FAKE_WARMUP_EXIT:-0}"
STUB
chmod +x "$fixture/warmup-stub"

release_common=(
  "PATH=$fixture/release-bin:$PATH"
  "CTT_STACK_FILE=$root/deploy/staging/stack.env"
  "CTT_RELEASE_WARMUP=$fixture/warmup-stub"
  "CTT_RELEASE_WARMUP_TIMEOUT_S=5"
  "CTT_RELEASE_WARMUP_SETTLE_S=65"
  "FAKE_WARMUP_LOG=$fixture/release-warmup.log"
  "FAKE_SWITCH_LOG=$fixture/release-switch.log"
  "FAKE_STUB_LOG=$fixture/release-stub.log"
  "FAKE_CURL_LOG=$fixture/release-curl.log"
  "FAKE_ORDER_LOG=$fixture/release-order.log"
  "CTT_RELEASE_SWITCH_MARKER=$fixture/release-switch.marker"
)
reset_release() { rm -f "$fixture"/release-*.log "$fixture/release-switch.marker"; }
release_cmd="$release_repo/deploy/lib/release.sh"

reset_release
run_cmd env "${release_common[@]}" "$release_cmd" green --no-build --observe 1
assert_status 'a warm release exits zero' 0
assert_contains 'the release names the edge warmup' '[3/4] warming green through the edge'
assert_file_contains 'the warmup targets the edge path' \
  'colour=green url=http://127.0.0.1:28080/ctt-server' "$fixture/release-warmup.log"
assert_file_contains 'the temporary edge switch precedes the warmup' \
  'switch green marker=0 warmup_seen=0' "$fixture/release-switch.log"
assert_file_contains 'the old colour is put back after the warmup' \
  'switch blue marker=0' "$fixture/release-switch.log"
assert_file_contains 'the final switch follows the warmup' \
  'switch green marker=1 warmup_seen=1' "$fixture/release-switch.log"
if awk '
    /^switch green marker=0/ { temp = NR }
    /^warmup green / { warm = NR }
    /^switch blue marker=0/ { back = NR }
    /^sleep 65$/ { settle = NR }
    /^switch green marker=1/ { final = NR }
    END { exit !(temp && warm && back && settle && final && temp < warm && warm < back && back < settle && settle < final) }
  ' "$fixture/release-order.log"; then
  pass
else
  fail_case 'the warmup, switch-back and settle precede the final switch' \
    "order: $(tr '\n' '|' <"$fixture/release-order.log" 2>/dev/null)"
fi

reset_release
run_cmd env "${release_common[@]}" FAKE_WARMUP_EXIT=1 "$release_cmd" green --no-build --observe 1
assert_status 'a failed warmup exits non-zero' 1
assert_contains 'the failed warmup is named' 'warmup failed'
assert_file_contains 'a failed warmup restores the old colour' \
  'switch blue marker=0' "$fixture/release-switch.log"
assert_file_not_contains 'a failed warmup never makes the final switch' \
  'switch green marker=1' "$fixture/release-switch.log"

reset_release
run_cmd env "${release_common[@]}" FAKE_WARMUP_EXIT=1 FAKE_SWITCH_BACK_FAIL=1 \
  "$release_cmd" green --no-build --observe 1
assert_status 'a failed warmup with a failed switch-back exits non-zero' 1
assert_contains 'the edge still on the failed target is explicit' 'edge is still on green'
assert_file_contains 'the failed switch-back is recorded' \
  'switch blue FAILED' "$fixture/release-switch.log"
assert_file_not_contains 'no final cutover happens after a failed switch-back' \
  'switch green marker=1' "$fixture/release-switch.log"

reset_release
run_cmd env "${release_common[@]}" CTT_RELEASE_WARMUP= "$release_cmd" green --no-build --observe 1
assert_status 'a release without a warmup hook still works' 0
assert_file_absent 'no warmup runs when the hook is unset' "$fixture/release-warmup.log"
assert_file_contains 'the switch still happens without a warmup' \
  'switch green marker=1 warmup_seen=0' "$fixture/release-switch.log"
assert_file_not_contains 'no settle runs without a warmup' \
  'sleep 65' "$fixture/release-order.log"

reset_release
run_cmd env "${release_common[@]}" CTT_RELEASE_WARMUP="$fixture/no-such-warmup" \
  "$release_cmd" green --no-build --observe 1
assert_status 'a warmup that cannot run is refused' 2
assert_contains 'the missing warmup is named' 'not executable'
assert_file_absent 'nothing is replaced for a bad warmup' "$fixture/release-stub.log"

# --- the rollback hint names the verified forward path ---------------------

# The colour a rollback leaves behind still runs the verified image, so the
# hint is a switch, not a release. A release named with a colour builds this
# checkout and never reaches the digest assertion; the hint must not offer it.
reset_release
run_cmd env "${release_common[@]}" CTT_RELEASE_WARMUP= \
  "$release_cmd" --rollback --observe 1
assert_status 'a rollback exits zero' 0
assert_contains 'the rollback names the verified colour as a switch' \
  'switch forward without rebuilding: ./deploy/staging/switch-colour.sh blue'
assert_contains 'the rollback reserves release.sh for a published digest' \
  'release a newly published image: ./deploy/staging/release.sh --next --image <digest>'
assert_contains 'the rollback keeps the rollback-again hint' \
  'roll back with: ./deploy/staging/release.sh --rollback'
assert_not_contains 'the rollback no longer prints a release forward hint' \
  'release forward with:'
assert_not_contains 'the rollback hint never releases a colour without --image' \
  'release.sh blue'

# --- the warmup runner validates and forwards -----------------------------

warmup_runner="$root/scripts/load/warmup-colour.sh"
fake_k6="$fixture/fake-k6"
cat >"$fake_k6" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >"${FAKE_K6_ARGS:?}"
env | grep '^CTT_' | sort >"${FAKE_K6_ENV:?}"
exit "${FAKE_K6_EXIT:-0}"
STUB
chmod +x "$fake_k6"

run_cmd env "CTT_LOAD_API_KEY=$api_key" "CTT_LOAD_DEVICE_ID=$device" "$warmup_runner" --help
assert_status 'warmup help exits zero' 0
assert_contains 'warmup help names the target URL' 'CTT_TARGET_URL'
assert_contains 'warmup help shows the standalone command' 'warmup-colour.sh'

run_cmd env "CTT_LOAD_DEVICE_ID=$device" "$warmup_runner"
assert_status 'warmup without a target is a configuration error' 2
assert_contains 'the missing target is named' 'no target URL'

run_cmd env "CTT_LOAD_DEVICE_ID=$device" "$warmup_runner" \
  --base-url http://127.0.0.1:28080/ctt-server
assert_status 'warmup without an API key is a configuration error' 2
assert_contains 'the missing API key is named' 'CTT_LOAD_API_KEY'

run_cmd env "CTT_LOAD_API_KEY=$api_key" "$warmup_runner" \
  --base-url http://127.0.0.1:28080/ctt-server
assert_status 'warmup without a device is a configuration error' 2
assert_contains 'the missing device is named' 'CTT_LOAD_DEVICE_ID'

run_cmd env "CTT_LOAD_API_KEY=$api_key" "CTT_LOAD_DEVICE_ID=$device" \
  "$warmup_runner" --base-url http://127.0.0.1:28080/ctt-server --k6 "$fixture/no-k6"
assert_status 'warmup without k6 is a dependency failure' 3
assert_contains 'the missing k6 is named' 'k6 is required'

run_cmd env "CTT_LOAD_API_KEY=$api_key" "CTT_LOAD_DEVICE_ID=$device" \
  "$warmup_runner" --base-url http://192.0.2.1:28080/ctt-server --k6 "$fake_k6"
assert_status 'a warmup outside loopback is refused by default' 2
assert_contains 'the remote refusal names the acceptance switch' 'CTT_LOAD_ALLOW_REMOTE=1'

run_cmd env "CTT_LOAD_API_KEY=$api_key" "CTT_LOAD_DEVICE_ID=$device" \
  "FAKE_K6_ARGS=$fixture/warmup-k6.args" "FAKE_K6_ENV=$fixture/warmup-k6.env" \
  CTT_LOAD_ALLOW_REMOTE=1 \
  "$warmup_runner" --base-url http://192.0.2.1:28080/ctt-server --k6 "$fake_k6"
assert_status 'a remote warmup with the acceptance switch exits zero' 0

key_file="$fixture/warmup-key"
printf '  %s\r\nignored-second-line\n' "$api_key" >"$key_file"
run_cmd env "CTT_LOAD_API_KEY=" "CTT_LOAD_API_KEY_FILE=$key_file" "CTT_LOAD_DEVICE_ID=$device" \
  "FAKE_K6_ARGS=$fixture/warmup-k6.args" "FAKE_K6_ENV=$fixture/warmup-k6.env" \
  "$warmup_runner" --base-url http://127.0.0.1:28080/ctt-server --k6 "$fake_k6"
assert_status 'a warmup key file is accepted' 0
assert_file_contains 'the key file is trimmed and exported' \
  "CTT_LOAD_API_KEY=$api_key" "$fixture/warmup-k6.env"
assert_not_contains 'the warmup key is never printed' "$api_key"

run_cmd env "CTT_LOAD_API_KEY=$api_key" "CTT_LOAD_DEVICE_ID=$device" \
  "FAKE_K6_ARGS=$fixture/warmup-k6.args" "FAKE_K6_ENV=$fixture/warmup-k6.env" \
  "$warmup_runner" --base-url http://127.0.0.1:28080/ctt-server/ --k6 "$fake_k6" \
  --vus 4 --rounds 3 --measure-from 1 --interval 15 --max-p95-ms 250
assert_status 'a warmup with k6 exits zero' 0
assert_file_contains 'k6 runs the warmup scenario' \
  "run $root/scripts/load/k6/warmup-poll.js" "$fixture/warmup-k6.args"
assert_file_contains 'the base URL is passed without a trailing slash' \
  'CTT_LOAD_BASE_URL=http://127.0.0.1:28080/ctt-server' "$fixture/warmup-k6.env"
assert_file_contains 'the VU count is passed' 'CTT_LOAD_WARMUP_VUS=4' "$fixture/warmup-k6.env"
assert_file_contains 'the round count is passed' 'CTT_LOAD_WARMUP_ROUNDS=3' "$fixture/warmup-k6.env"
assert_file_contains 'the steady interval is passed' 'CTT_LOAD_WARMUP_INTERVAL_S=15' "$fixture/warmup-k6.env"
assert_file_contains 'the measured round is passed' 'CTT_LOAD_WARMUP_MEASURE_FROM=1' "$fixture/warmup-k6.env"
assert_file_contains 'the measured p95 contract is passed' 'CTT_LOAD_WARMUP_MAX_P95_MS=250' "$fixture/warmup-k6.env"

run_cmd env "CTT_LOAD_API_KEY=$api_key" "CTT_LOAD_DEVICE_ID=$device" \
  "FAKE_K6_ARGS=$fixture/warmup-k6.args" "FAKE_K6_ENV=$fixture/warmup-k6.env" FAKE_K6_EXIT=99 \
  "$warmup_runner" --base-url http://127.0.0.1:28080/ctt-server --k6 "$fake_k6"
assert_status 'a failed warmup returns k6 status' 99

run_cmd env "CTT_LOAD_API_KEY=$api_key" "CTT_LOAD_DEVICE_ID=$device" \
  "$warmup_runner" --base-url http://user:secret@127.0.0.1:28080/ctt-server --k6 "$fake_k6"
assert_status 'a warmup URL with credentials is refused' 2
assert_not_contains 'the warmup URL secret is not printed' 'secret'

# --- shared host lock with the P5.1 nightly -------------------------------

# Local runs are lock-free: no lock variable, no lock work, no lock binary.
start_case lock-local
run_cmd env "${common[@]}" "PATH=$poison_bin:$PATH" "FAKE_FLOCK_LOG=$flock_log" \
  "$script" green --observe 1 --out-dir "$out"
assert_status 'a local run without CTT_CUTOVER_LOCK_FILE takes no host lock' 0
assert_contains 'the local run still passes' 'CUTOVER: PASS'
assert_file_absent 'local mode never invokes flock' "$flock_log"
assert_file_contains 'the evidence records that no lock was used' \
  'load_lock=none' "$out/environment.txt"

if [ -z "$lock_tool" ]; then
  printf 'release-under-load-test: SKIP lock cases (flock and python3 are unavailable)\n' >&2
else
  start_case lock-relative
  run_cmd env "${common[@]}" "CTT_CUTOVER_LOCK_FILE=relative.lock" \
    "$script" green --observe 1 --out-dir "$out"
  assert_status 'a relative lock path is a usage error' 2
  assert_contains 'the lock path must be absolute' 'must be an absolute path'
  assert_file_absent 'no load starts for a relative lock path' "$load_args"

  start_case lock-env-file
  host_lock="$case_dir/staging.lock"
  : >"$host_lock"
  printf 'CTT_CUTOVER_LOCK_FILE=%s\n' "$host_lock" >"$case_dir/lock.env"
  run_cmd env "${common[@]}" "PATH=$lock_bin_dir:$PATH" \
    "$script" green --observe 1 --env "$case_dir/lock.env" --out-dir "$out"
  assert_status 'a lock named by the env file is honoured' 0
  assert_file_contains 'the env-file lock is recorded in the evidence' \
    "load_lock=$host_lock" "$out/environment.txt"

  start_case lock-missing-dir
  host_lock="$fixture/no-such-dir/staging.lock"
  run_cmd env "${common[@]}" "PATH=$lock_bin_dir:$PATH" \
    "CTT_CUTOVER_LOCK_FILE=$host_lock" "$script" green --observe 1 --out-dir "$out"
  assert_status 'an unopenable lock is a dependency failure' 3
  assert_contains 'the open failure names the lock' 'cannot open the load lock'
  assert_file_absent 'no load starts without an open lock' "$load_args"

  start_case lock-error
  host_lock="$case_dir/staging.lock"
  run_cmd env "${common[@]}" "PATH=$poison_bin:$PATH" "FAKE_FLOCK_LOG=$flock_log" \
    "CTT_CUTOVER_LOCK_FILE=$host_lock" "$script" green --observe 1 --out-dir "$out"
  assert_status 'a flock error is not treated as a conflict' 3
  assert_contains 'the flock failure is named' 'flock failed'
  assert_file_absent 'no load starts after a flock error' "$load_args"

  start_case lock-busy
  host_lock="$case_dir/staging.lock"
  holder_ready="$case_dir/holder.ready"
  start_lock_holder "$host_lock" "$holder_ready"
  run_cmd env "${common[@]}" "PATH=$lock_bin_dir:$PATH" \
    "CTT_CUTOVER_LOCK_FILE=$host_lock" "$script" green --observe 1 --out-dir "$out"
  assert_status 'a held host lock is a skip' 75
  assert_contains 'the skip is visible' 'SKIP: staging load lock busy'
  assert_contains 'the skip names the lock' "$host_lock"
  assert_not_contains 'a skipped run never prints the key' "$api_key"
  assert_file_absent 'no load starts while the lock is held' "$load_args"
  assert_file_absent 'no release starts while the lock is held' "$release_args"
  assert_file_absent 'no evidence is written for a skipped run' "$out"
  stop_lock_holder "$host_lock"

  start_case lock-acquired
  host_lock="$case_dir/staging.lock"
  : >"$host_lock"
  env "${common[@]}" "PATH=$lock_bin_dir:$PATH" \
    "CTT_CUTOVER_LOCK_FILE=$host_lock" "$script" green --observe 1 --out-dir "$out" \
    >"$case_dir/wrapper.log" 2>&1 &
  wrapper_pid=$!
  if wait_for_path "$load_pid"; then
    pass
  else
    fail_case 'the load starts under a free host lock' 'no load pid file'
  fi
  if wait_for_lock_busy "$host_lock"; then
    pass
  else
    fail_case 'the lock is held during the baseline' 'lock was free'
  fi
  if wait_for_path "$marker"; then
    pass
  else
    fail_case 'the release starts under the lock' 'no release marker'
  fi
  if lock_free "$host_lock"; then
    fail_case 'the lock stays held through the release' 'lock was free'
  else
    pass
  fi
  wait "$wrapper_pid"
  status=$?
  output=$(cat "$case_dir/wrapper.log")
  assert_status 'a run under a free host lock exits zero' 0
  assert_contains 'the acquisition is logged' 'staging load lock acquired'
  assert_contains 'the locked run passes' 'CUTOVER: PASS'
  assert_file_contains 'the evidence records the lock path' \
    "load_lock=$host_lock" "$out/environment.txt"
  assert_not_contains 'the locked run never prints the key' "$api_key"
  if wait_for_lock_free "$host_lock"; then
    pass
  else
    fail_case 'the lock is released when the wrapper exits' 'lock still busy'
  fi
fi

# --- inherited environment must not decide the result ---------------------

if [ "${LOAD_TEST_NO_RECURSE:-0}" != '1' ]; then
  run_cmd env CTT_STACK_FILE="$root/deploy/local/stack.env" CTT_CUTOVER_BASELINE_S=bad \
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
