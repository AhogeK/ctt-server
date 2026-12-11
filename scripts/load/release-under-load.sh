#!/usr/bin/env bash
# P5.2: run the P5.1 steady load through a staging blue-green cutover.
#
#   ./scripts/load/release-under-load.sh green --observe 300 -- --no-jar
#   ./scripts/load/release-under-load.sh blue --env /etc/ctt-load/release-under-load.env
#
# The wrapper starts the steady scenario before `deploy/staging/release.sh`
# builds, switches and observes. The load therefore spans the preparation, the
# switch and the release window, and is stopped only after the release returns.
# A load that dies inside the window is a failure, not a missing measurement.
# One final sample is taken after the release returns, so a breach at the very
# end of the window is still judged.
#
# While the release runs, the wrapper samples this stack's Prometheus:
#
#   5xx      sum(increase(http_server_requests_seconds_count{status=~"5.."}[60s]))
#            must stay exactly zero, and an edge request must answer 2xx;
#   p95      Prometheus returns seconds. The baseline is the median of the
#            samples taken under load before the cutover; the limit is
#              min(CTT_CUTOVER_P95_MAX_MS,
#                  baseline_ms * CTT_CUTOVER_P95_FACTOR + CTT_CUTOVER_P95_ALLOWANCE_MS)
#            converted to seconds for the comparison, and every observation
#            sample must be present and at or below it;
#            After the switch marker the p95 is measured on slot="$colour"
#            only; the combined value is kept in combined-p95.tsv as context.
#            The first unavailable target samples are tolerated for
#            CTT_CUTOVER_P95_GRACE_S (default 30, two 15s scrapes), then a
#            missing target p95 is a breach.
#   traffic  the request rate must stay above CTT_CUTOVER_MIN_REQUEST_RATE so a
#            silent load cannot make the window look healthy.
#
# The release and load commands are pinned to this checkout's
# deploy/staging/release.sh and scripts/load/run.sh. --release, --load-runner,
# CTT_CUTOVER_RELEASE and CTT_CUTOVER_LOAD_RUNNER may only repeat those paths
# (symlinks are resolved); anything else is a usage error. Only
# deploy/staging/stack.env is accepted; the stack name, Compose project and
# probe job are checked as well, and the pinned stack file is exported to both
# children so an environment override cannot select local or production.
#
# Before the switch the pinned warmup runner pays the new colour's cold path on
# the same authenticated request and through the same edge the steady load uses.
# The release temporarily points the edge at the ready target, runs the warmup
# at the steady cadence, and only succeeds when the measured last-round p95 is
# under the contract; it then puts the old colour back and waits
# CTT_CUTOVER_WARMUP_SETTLE_S (default 65s, one minute p95 window plus margin)
# so the warmup samples cannot judge the first post-switch sample.
# CTT_LOAD_API_KEY/CTT_LOAD_API_KEY_FILE and CTT_LOAD_DEVICE_ID, already
# required for the load, are what it warms with.
#
# Samples after the release starts but before its switch marker are preparation:
# they go to warmup.tsv and are not p95-judged. samples.tsv and the p95 gate
# begin at the edge reload.
#
# PASS also requires real window coverage: at least one post-switch sample and
# a post-switch window from the release's switch marker epoch of at least the
# requested observation. Preparation, including a long warmup, does not count.
# A final sample is taken after the release returns and judged for breaches,
# but it is kept in final-sample.tsv and never counts as window coverage.
# samples.tsv holds only the samples taken while the window was open.
#
# Evidence is written under .omp/acceptance/p5-2/runs/<UTC>/ (or --out-dir):
# environment.txt, queries.txt, warmup.tsv, baseline.tsv, samples.tsv,
# final-sample.tsv, release.log, load.log and verdict.txt. URLs written to
# evidence and messages have any userinfo removed; the API key is never
# printed.
#
# On the staging host the wrapper takes the shared host load lock before any
# evidence or load work, so a P5.2 cutover cannot overlap the P5.1 nightly.
# CTT_CUTOVER_LOCK_FILE names the lock (/run/lock/ctt-load/staging.lock on the
# staging host). Both sides take a non-blocking flock: a busy lock is a visible
# SKIP, never a waiting run. The lock covers the baseline, the warmup, the
# release, the trailing sample and the cleanup traps. When the variable is
# unset the wrapper runs locally and never invokes flock; do not also wrap the
# command in ctt-staging-load-lock, the in-script acquisition replaces it.
#
# curl, the pinned load runner and the pinned release are dependencies: a
# missing or non-executable one exits 3 before anything starts. A release or
# runner path that does not resolve to its pinned file is a usage error, and so
# is any other configuration error: both exit 2. A red window exits 1, and a
# green window exits 0.
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd -- "$script_dir/../.." && pwd -P)
cd "$repo_root"

# shellcheck source=scripts/load/lib/config.sh
. "$script_dir/lib/config.sh"

usage() {
  cat <<'EOF'
P5.2 cutover under steady load.

Usage:
  scripts/load/release-under-load.sh blue|green [options] [-- release arguments]
  The colour is selected before --; a blue or green token after -- is refused.

Options:
  --observe SECONDS     release observation window (default 300, or
                        CTT_CUTOVER_OBSERVE_S)
  --baseline SECONDS    pre-cutover baseline (default 60, or
                        CTT_CUTOVER_BASELINE_S)
  --out-dir DIR         evidence directory (default
                        .omp/acceptance/p5-2/runs/<UTC>)
  --env FILE            source configuration before the checks
  --release PATH        may only repeat deploy/staging/release.sh; any other
                        path is refused
  --load-runner PATH    may only repeat scripts/load/run.sh; any other path is
                        refused
  --k6 PATH             forward a k6 binary to the runner
  --load-duration DUR   k6 duration (default 1h, or CTT_LOAD_DURATION); it must
                        cover the baseline, the preparation allowance and the
                        observation window
  -h, --help            this text

Warmup:
  The pinned warmup runner (scripts/load/warmup-colour.sh, or
  CTT_CUTOVER_WARMUP) is exported to the release as CTT_RELEASE_WARMUP. The
  release temporarily points the edge at the new colour, warms the
  authenticated pull at the steady cadence (10 VUs, a pull every 15s), and
  refuses to cut over unless the measured last-round p95 is under the
  contract. It then puts the old colour back and waits
  CTT_CUTOVER_WARMUP_SETTLE_S (default 65) before the real switch.

Environment:
  CTT_STACK_FILE must resolve to deploy/staging/stack.env. The stack's
  CTT_PROMETHEUS_URL, CTT_PROBE_JOB and CTT_EDGE_PUBLIC_PORT are used; the load
  target defaults to http://127.0.0.1:<edge port>/ctt-server and must name the
  staging edge port.

  CTT_LOAD_API_KEY_FILE / CTT_LOAD_API_KEY and CTT_LOAD_DEVICE_ID configure the
  P5.1 steady scenario. Prefer the 0440 key file; the key is never printed.
  CTT_CUTOVER_SAMPLE_INTERVAL_S=10, CTT_CUTOVER_P95_FACTOR=1.5,
  CTT_CUTOVER_P95_ALLOWANCE_MS=50, CTT_CUTOVER_P95_MAX_MS=300,
  CTT_CUTOVER_MIN_REQUEST_RATE=0.2, CTT_CUTOVER_PREP_ALLOWANCE_S=600,
  CTT_CUTOVER_LOAD_START_TIMEOUT_S=180 and
  CTT_CUTOVER_LOAD_STOP_TIMEOUT_S=15 tune the window.
  CTT_CUTOVER_RELEASE and CTT_CUTOVER_LOAD_RUNNER are the environment form of
  --release and --load-runner and are pinned the same way.
  CTT_CUTOVER_CURL_BIN overrides curl (tests only).
  CTT_CUTOVER_LOCK_FILE=/run/lock/ctt-load/staging.lock takes the shared host
  lock that serializes this run with the P5.1 nightly. Unset or empty keeps a
  local run lock-free and never invokes flock. A busy lock prints a SKIP line
  and exits 75 before anything starts; an unusable lock exits 3.

Output:
  one CUTOVER: PASS|RED line and the evidence path. PASS requires the release
  to exit 0, zero 5xx, a measured p95 at or below the explicit limit, the load
  alive through the window, at least one observation sample and a window that
  lasted the requested observation seconds.
  A busy host lock (CTT_CUTOVER_LOCK_FILE) exits 75 with no evidence and no
  load or release; a held lock is never waited on.
EOF
}

die_usage() {
  printf 'release-under-load: %s\n' "$1" >&2
  exit 2
}
die_dependency() {
  printf 'release-under-load: %s\n' "$1" >&2
  exit 3
}

is_uint() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}
is_number() {
  printf '%s' "$1" | grep -Eq '^[0-9]+([.][0-9]+)?$'
}
require_uint() {
  is_uint "$2" || die_usage "$1 must be a non-negative integer"
}
require_number() {
  is_number "$2" || die_usage "$1 must be a non-negative number"
}
gt() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 > b + 0) }'
}
lt() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 < b + 0) }'
}
seconds_to_ms() {
  awk -v v="$1" 'BEGIN { printf "%.3f", (v + 0) * 1000 }'
}
redact_url() {
  printf '%s' "$1" | sed -E 's#^([A-Za-z][A-Za-z0-9+.-]*://)[^/@]*@#\1#'
}
# Collapse `.` and `..` segments and repeated slashes so the path can be
# compared with the only accepted one: `/ctt-server`.
normalize_url_path() {
  awk -v p="$1" 'BEGIN {
      n = split(p, parts, "/")
      out = ""
      for (i = 1; i <= n; i++) {
        part = parts[i]
        if (part == "" || part == ".") continue
        if (part == "..") { sub("/[^/]*$", "", out); continue }
        out = out "/" part
      }
      print (out == "" ? "/" : out)
    }'
}
resolve_executable() {
  local candidate=$1
  if [ -x "$candidate" ]; then
    printf '%s' "$candidate"
    return 0
  fi
  if command -v "$candidate" >/dev/null 2>&1; then
    command -v "$candidate"
    return 0
  fi
  return 1
}
# Take the shared host lock that serializes the P5.1 nightly and this cutover.
# Both sides use a non-blocking flock on the same file, so a conflict is a
# skip, never a wait. fd 9 stays open for the rest of the script: the baseline,
# warmup, release, trailing sample and cleanup traps all run while it is held.
# Only called when CTT_CUTOVER_LOCK_FILE is set; a local run never locks.
acquire_load_lock() {
  local lock_bin lock_rc
  lock_bin=$(resolve_executable flock) ||
    die_dependency 'flock is required by CTT_CUTOVER_LOCK_FILE and was not found'
  exec 9>"$lock_file" ||
    die_dependency "cannot open the load lock: $lock_file"
  "$lock_bin" -n 9
  lock_rc=$?
  case "$lock_rc" in
    0) printf 'release-under-load: staging load lock acquired: %s\n' "$lock_file" >&2 ;;
    1)
      printf 'release-under-load: SKIP: staging load lock busy (%s); refusing to run concurrently\n' \
        "$lock_file" >&2
      exit 75
      ;;
    *) die_dependency "flock failed on $lock_file (exit $lock_rc)" ;;
  esac
}
# Resolve a path's symlinks and print an absolute path, without requiring it to
# be executable. Used to pin the two commands to files in this checkout.
resolve_path() {
  local path=$1 target dir
  [ -n "$path" ] || return 1
  while [ -L "$path" ]; do
    target=$(readlink "$path") || return 1
    case "$target" in
      /*) path=$target ;;
      *) path="$(dirname "$path")/$target" ;;
    esac
  done
  [ -e "$path" ] || return 1
  dir=$(cd -- "$(dirname -- "$path")" 2>/dev/null && pwd -P) || return 1
  printf '%s/%s' "$dir" "$(basename -- "$path")"
}
PINNED=''
pin_executable() {
  local label=$1 requested=$2 expected_rel=$3 expected resolved_expected resolved_requested
  expected="$repo_root/$expected_rel"
  [ -f "$expected" ] || die_dependency "required $label is missing: $expected_rel"
  [ -x "$expected" ] || die_dependency "required $label is not executable: $expected_rel"
  resolved_expected=$(resolve_path "$expected") ||
    die_dependency "cannot resolve required $label: $expected_rel"
  resolved_requested=$(resolve_path "$requested") ||
    die_usage "refusing $label '$requested': not a file in this checkout"
  [ "$resolved_requested" = "$resolved_expected" ] ||
    die_usage "refusing $label '$requested': expected $expected_rel"
  PINNED=$resolved_expected
}

colour=''
observe_arg=''
baseline_arg=''
out_arg=''
env_arg=''
release_arg=''
runner_arg=''
k6_arg=''
duration_arg=''
release_args=()

while [ $# -gt 0 ]; do
  case "$1" in
    --observe)
      [ $# -ge 2 ] || die_usage '--observe needs a value'
      observe_arg=$2
      shift 2
      ;;
    --baseline)
      [ $# -ge 2 ] || die_usage '--baseline needs a value'
      baseline_arg=$2
      shift 2
      ;;
    --out-dir)
      [ $# -ge 2 ] || die_usage '--out-dir needs a value'
      out_arg=$2
      shift 2
      ;;
    --env)
      [ $# -ge 2 ] || die_usage '--env needs a value'
      env_arg=$2
      shift 2
      ;;
    --release)
      [ $# -ge 2 ] || die_usage '--release needs a value'
      release_arg=$2
      shift 2
      ;;
    --load-runner)
      [ $# -ge 2 ] || die_usage '--load-runner needs a value'
      runner_arg=$2
      shift 2
      ;;
    --k6)
      [ $# -ge 2 ] || die_usage '--k6 needs a value'
      k6_arg=$2
      shift 2
      ;;
    --load-duration)
      [ $# -ge 2 ] || die_usage '--load-duration needs a value'
      duration_arg=$2
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    --)
      shift
      release_args=("$@")
      break
      ;;
    blue | green)
      [ -z "$colour" ] || die_usage 'give exactly one colour: blue or green'
      colour=$1
      shift
      ;;
    *)
      printf 'release-under-load: unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

[ -n "$colour" ] || {
  printf 'release-under-load: a colour is required: blue or green\n' >&2
  usage >&2
  exit 2
}
case "$colour" in
  blue | green) ;;
  *) die_usage "unknown colour '$colour'; use blue or green" ;;
esac

for arg in ${release_args[@]+"${release_args[@]}"}; do
  case "$arg" in
    --observe | --observe=*)
      die_usage 'the observation window is owned by this wrapper; pass --observe before --'
      ;;
    --rollback)
      die_usage 'a rollback is not a forward cutover; name the colour that should serve'
      ;;
    --next)
      die_usage 'the colour must be explicit; --next is not accepted'
      ;;
    --first-release)
      die_usage 'a first release has no serving colour to load; start the stack first'
      ;;
    blue | green)
      die_usage "the colour is selected before --; '$arg' is not a release argument"
      ;;
  esac
done

if [ -n "$env_arg" ]; then
  [ -r "$env_arg" ] || die_usage "configuration file is not readable: $env_arg"
  set -a
  # shellcheck disable=SC1090
  . "$env_arg"
  set +a
fi

observe=${observe_arg:-${CTT_CUTOVER_OBSERVE_S:-300}}
baseline=${baseline_arg:-${CTT_CUTOVER_BASELINE_S:-60}}
sample_interval=${CTT_CUTOVER_SAMPLE_INTERVAL_S:-10}
factor=${CTT_CUTOVER_P95_FACTOR:-1.5}
allowance=${CTT_CUTOVER_P95_ALLOWANCE_MS:-50}
p95_max=${CTT_CUTOVER_P95_MAX_MS:-300}
p95_grace=${CTT_CUTOVER_P95_GRACE_S:-30}
start_timeout=${CTT_CUTOVER_LOAD_START_TIMEOUT_S:-180}
stop_timeout=${CTT_CUTOVER_LOAD_STOP_TIMEOUT_S:-15}
min_rate=${CTT_CUTOVER_MIN_REQUEST_RATE:-0.2}
prep_allowance=${CTT_CUTOVER_PREP_ALLOWANCE_S:-600}
warmup_requested=${CTT_CUTOVER_WARMUP:-scripts/load/warmup-colour.sh}
warmup_timeout=${CTT_CUTOVER_WARMUP_TIMEOUT_S:-420}
warmup_settle=${CTT_CUTOVER_WARMUP_SETTLE_S:-65}
load_duration=${duration_arg:-${CTT_LOAD_DURATION:-1h}}
curl_bin=${CTT_CUTOVER_CURL_BIN:-curl}
release_requested=${release_arg:-${CTT_CUTOVER_RELEASE:-deploy/staging/release.sh}}
runner_requested=${runner_arg:-${CTT_CUTOVER_LOAD_RUNNER:-scripts/load/run.sh}}
k6_bin=${k6_arg:-}
lock_file=${CTT_CUTOVER_LOCK_FILE:-}

require_uint 'observe' "$observe"
[ "$observe" -ge 1 ] || die_usage 'observe must be at least 1 second'
require_uint 'baseline' "$baseline"
[ "$baseline" -ge 1 ] || die_usage 'baseline must be at least 1 second'
require_uint 'sample interval' "$sample_interval"
[ "$sample_interval" -ge 1 ] || die_usage 'sample interval must be at least 1 second'
[ "$baseline" -ge "$sample_interval" ] ||
  die_usage 'baseline must last at least one sample interval'
require_number 'p95 factor' "$factor"
gt "$factor" 0 || die_usage 'p95 factor must be greater than zero'
require_number 'p95 allowance' "$allowance"
require_number 'p95 max' "$p95_max"
gt "$p95_max" 0 || die_usage 'p95 max must be greater than zero'
require_uint 'load start timeout' "$start_timeout"
[ "$start_timeout" -ge 1 ] || die_usage 'load start timeout must be at least 1 second'
require_uint 'load stop timeout' "$stop_timeout"
[ "$stop_timeout" -ge 1 ] || die_usage 'load stop timeout must be at least 1 second'
require_number 'minimum request rate' "$min_rate"
require_uint 'preparation allowance' "$prep_allowance"
require_uint 'warmup timeout' "$warmup_timeout"
[ "$warmup_timeout" -ge 1 ] || die_usage 'warmup timeout must be at least 1 second'
require_uint 'warmup settle' "$warmup_settle"
require_uint 'p95 grace' "$p95_grace"
if [ -n "$lock_file" ]; then
  case "$lock_file" in
    /*) ;;
    *) die_usage "CTT_CUTOVER_LOCK_FILE must be an absolute path: $lock_file" ;;
  esac
fi

load_is_duration "$load_duration" ||
  die_usage "load duration must be a k6 duration such as 30s, 10m or 1h: $load_duration"
load_seconds=$(load_duration_seconds "$load_duration")
required_seconds=$((baseline + prep_allowance + observe))
awk -v d="$load_seconds" -v r="$required_seconds" 'BEGIN { exit !(d + 0 >= r + 0) }' ||
  die_usage "load duration $load_duration must cover the baseline (${baseline}s), preparation allowance (${prep_allowance}s) and window (${observe}s)"

# Only the staging stack. Its identity is checked by the stack file itself, not
# by the caller's environment, so a local or production file cannot slip in.
CTT_STACK_FILE=${CTT_STACK_FILE:-deploy/staging/stack.env}
staging_file="$repo_root/deploy/staging/stack.env"
case "$CTT_STACK_FILE" in
  /*) stack_input=$CTT_STACK_FILE ;;
  *) stack_input=$repo_root/$CTT_STACK_FILE ;;
esac
if [ -d "$(dirname "$stack_input")" ]; then
  stack_abs=$(cd "$(dirname "$stack_input")" && pwd -P)/$(basename "$stack_input")
else
  stack_abs=''
fi
if [ "$stack_abs" != "$staging_file" ]; then
  die_usage "refusing non-staging stack '$CTT_STACK_FILE'; only deploy/staging/stack.env is allowed"
fi
[ -r "$staging_file" ] || die_usage "staging stack file is not readable: $staging_file"

export CTT_STACK_FILE="$staging_file"
# load-stack.sh enables errexit; this script handles failures explicitly.
# shellcheck source=deploy/lib/load-stack.sh
. "$repo_root/deploy/lib/load-stack.sh"
set +e

[ "${CTT_STACK_NAME:-}" = 'staging' ] ||
  die_usage "refusing stack '$CTT_STACK_NAME': expected staging"
[ "${COMPOSE_PROJECT_NAME:-}" = 'ctt-staging' ] ||
  die_usage "refusing Compose project '${COMPOSE_PROJECT_NAME:-unset}': expected ctt-staging"
[ "${CTT_PROBE_JOB:-}" = 'blackbox-staging' ] ||
  die_usage "refusing probe job '${CTT_PROBE_JOB:-unset}': expected blackbox-staging"

# The two commands are part of the staging contract. A caller may repeat the
# expected path, but cannot point the release or the load at another checkout.
pin_executable 'release command' "$release_requested" 'deploy/staging/release.sh'
release_cmd=$PINNED
pin_executable 'load runner' "$runner_requested" 'scripts/load/run.sh'
load_runner=$PINNED
# The warmup command is part of the staging contract too: the release is told
# to run this checkout's runner and nothing outside it.
pin_executable 'warmup command' "$warmup_requested" 'scripts/load/warmup-colour.sh'
warmup_cmd=$PINNED

prom_url=${CTT_PROMETHEUS_URL%/}
[ -n "$prom_url" ] || die_usage 'CTT_PROMETHEUS_URL is empty'
prom_display=$(redact_url "$prom_url")
edge_url="http://127.0.0.1:$CTT_EDGE_PUBLIC_PORT"

# The load target is derived from the staging edge unless the caller names one.
# A named target must still be this stack's edge with the /ctt-server path;
# credentials and a query, fragment or space are refused rather than carried
# into evidence or messages. `.` and `..` segments are collapsed before the
# path is compared, so only `/ctt-server` (or a path that resolves to it) is
# accepted.
load_base=${CTT_LOAD_BASE_URL:-http://127.0.0.1:$CTT_EDGE_PUBLIC_PORT/ctt-server}
while [ "${load_base%/}" != "$load_base" ]; do load_base=${load_base%/}; done
case "$load_base" in
  http://* | https://*) ;;
  *) die_usage 'CTT_LOAD_BASE_URL must start with http:// or https://' ;;
esac
case "$load_base" in
  *://*@*) die_usage 'CTT_LOAD_BASE_URL must not carry credentials' ;;
esac
case "$load_base" in
  *\?* | *\#* | *' '*) die_usage 'CTT_LOAD_BASE_URL must not contain a query, fragment or space' ;;
esac
load_rest=${load_base#*://}
authority=${load_rest%%/*}
load_path=''
case "$load_rest" in
  */*) load_path="/${load_rest#*/}" ;;
esac
normalized_path=$(normalize_url_path "$load_path")
[ "$normalized_path" = '/ctt-server' ] ||
  die_usage "CTT_LOAD_BASE_URL path must be exactly /ctt-server: $load_base"
load_base="${load_base%%://*}://$authority$normalized_path"
authority_host=${authority%:*}
authority_port=${authority##*:}
[ "$authority_port" = "$authority" ] && authority_port=''
case "$authority_host" in
  127.0.0.1 | localhost | '[::1]') ;;
  *)
    [ "${CTT_LOAD_ALLOW_REMOTE:-0}" = '1' ] ||
      die_usage 'CTT_LOAD_BASE_URL points outside loopback; set CTT_LOAD_ALLOW_REMOTE=1 to accept writes there'
    ;;
esac
[ -n "$authority_port" ] ||
  die_usage "CTT_LOAD_BASE_URL must name the staging edge port $CTT_EDGE_PUBLIC_PORT"
[ "$authority_port" = "$CTT_EDGE_PUBLIC_PORT" ] ||
  die_usage "refusing load target port $authority_port; the staging edge is $CTT_EDGE_PUBLIC_PORT"
export CTT_LOAD_BASE_URL="$load_base"
export CTT_LOAD_DURATION="$load_duration"

curl_bin=$(resolve_executable "$curl_bin") ||
  die_dependency "curl is required and was not found: $curl_bin"
if [ -n "$k6_bin" ]; then
  k6_bin=$(resolve_executable "$k6_bin") ||
    die_dependency "k6 is required and was not found: $k6_bin"
fi
export CTT_RELEASE_WARMUP="$warmup_cmd"
export CTT_RELEASE_WARMUP_TIMEOUT_S="$warmup_timeout"
export CTT_RELEASE_WARMUP_SETTLE_S="$warmup_settle"
export CTT_LOAD_WARMUP_MAX_P95_MS="$p95_max"
export CTT_LOAD_WARMUP_VUS="${CTT_LOAD_VUS:-10}"
export CTT_LOAD_WARMUP_INTERVAL_S="${CTT_LOAD_POLL_INTERVAL_S:-15}"
export CTT_WARMUP_K6="$k6_bin"
# Serialize with the P5.1 nightly before creating evidence or starting any
# child. The descriptor stays open through cleanup, so the whole run holds it.
if [ -n "$lock_file" ]; then
  acquire_load_lock
fi

started_utc=$(date -u +%Y%m%dT%H%M%SZ)
run_id=$(date -u +%Y%m%dT%H%M%SZ)
out_dir=${out_arg:-${CTT_CUTOVER_OUT_DIR:-.omp/acceptance/p5-2/runs/$run_id}}
mkdir -p "$out_dir" || die_usage "cannot create the evidence directory: $out_dir"
out_dir=$(cd "$out_dir" && pwd -P)

fivexx_query='sum(increase(http_server_requests_seconds_count{job="ctt-server",slot=~"blue|green",status=~"5.."}[60s])) or vector(0)'
p95_query='histogram_quantile(0.95, sum by (le) (rate(http_server_requests_seconds_bucket{job="ctt-server",slot=~"blue|green"}[1m])))'
p95_query_target="histogram_quantile(0.95, sum by (le) (rate(http_server_requests_seconds_bucket{job=\"ctt-server\",slot=\"$colour\"}[1m])))"
rate_query='sum(rate(http_server_requests_seconds_count{job="ctt-server",slot=~"blue|green"}[1m]))'
probe_query="max(probe_success{job=\"$CTT_PROBE_JOB\"})"
{
  printf 'fivexx=%s\n' "$fivexx_query"
  printf 'p95=%s\n' "$p95_query"
  printf 'p95_target=%s\n' "$p95_query_target"
  printf 'request_rate=%s\n' "$rate_query"
  printf 'probe=%s\n' "$probe_query"
} >"$out_dir/queries.txt"

warmup_tsv="$out_dir/warmup.tsv"
baseline_tsv="$out_dir/baseline.tsv"
samples_tsv="$out_dir/samples.tsv"
final_tsv="$out_dir/final-sample.tsv"
combined_tsv="$out_dir/combined-p95.tsv"
breach_file="$out_dir/breach.txt"
stop_file="$out_dir/.sampling-stop"
# A reused evidence directory may still hold the previous run's stop file. The
# sampler would exit before its first sample and only the trailing sample would
# remain; remove it before coverage starts.
if [ -e "$stop_file" ] || [ -L "$stop_file" ]; then
  rm -f "$stop_file" || die_usage "cannot clear the stale sampler stop file: $stop_file"
fi
# The release writes this file just before the edge reload. Until it appears,
# the new colour is still being prepared: warmup samples (including its cold
# burst) are recorded in warmup.tsv but never judged against the serving p95.
switch_marker="$out_dir/.switched"
rm -f "$switch_marker"
export CTT_RELEASE_SWITCH_MARKER="$switch_marker"
p95_enforced=1
printf 'utc\tfivexx\tp95_ms\trequest_rate\tprobe\tedge_http\tload_alive\telapsed_s\n' >"$warmup_tsv"
printf 'utc\tfivexx\tp95_ms\trequest_rate\tprobe\tedge_http\tload_alive\telapsed_s\n' >"$baseline_tsv"
printf 'utc\tfivexx\tp95_ms\trequest_rate\tprobe\tedge_http\tload_alive\telapsed_s\n' >"$samples_tsv"
printf 'utc\tfivexx\tp95_ms\trequest_rate\tprobe\tedge_http\tload_alive\telapsed_s\n' >"$final_tsv"
printf 'utc\tcombined_p95_ms\n' >"$combined_tsv"
: >"$breach_file"
: >"$out_dir/load.log"

load_pid=''
load_pgid=''
load_rc=''
load_status='not-started'
sampler_pid=''
reasons=''
evidence_written=0
release_started=0
release_status='not-run'
baseline_p95_s=''
baseline_p95_ms=''
p95_limit_s=''
p95_limit_ms=''
baseline_count=0
final_elapsed=0
release_elapsed=0

add_reason() {
  [ -n "${1:-}" ] || return 0
  if [ -n "$reasons" ]; then
    reasons="$reasons,$1"
  else
    reasons=$1
  fi
}

dedupe_reasons() {
  printf '%s\n' "${reasons:-}" | tr ',' '\n' |
    awk 'NF && !seen[$0]++ { if (out != "") out = out ","; out = out $0 } END { print out }'
}

prom_query() {
  "$curl_bin" -sf --max-time 5 -G "$prom_url/api/v1/query" \
    --data-urlencode "query=$1" 2>/dev/null |
    sed -n 's/.*"value":\[[0-9.]*,"\([^"]*\)"\].*/\1/p' |
    head -n 1
}

edge_status() {
  "$curl_bin" -s --max-time 5 -o /dev/null -w '%{http_code}' \
    "$edge_url/ctt-server/api/v1/config/public" 2>/dev/null || true
}

load_is_alive() {
  [ -n "${load_pid:-}" ] || return 1
  local state
  state=$(ps -o stat= -p "$load_pid" 2>/dev/null | tr -d '[:space:]')
  case "$state" in
    '' | Z*) return 1 ;;
    *) return 0 ;;
  esac
}

group_is_alive() {
  [ -n "${load_pgid:-}" ] || return 1
  ps -A -o pgid= -o stat= 2>/dev/null |
    awk -v g="$load_pgid" '$1 == g && $2 !~ /^Z/ { found = 1 } END { exit found ? 0 : 1 }'
}

stop_sampler() {
  [ -n "${sampler_pid:-}" ] || return 0
  [ -n "${stop_file:-}" ] && : >"$stop_file"
  wait "$sampler_pid" 2>/dev/null
  sampler_pid=''
  [ -n "${stop_file:-}" ] && rm -f "$stop_file"
}

# Stop the whole job, not just the process group leader. The leader may have
# died during warmup or the window while a child (k6, or a shell that ignores
# TERM) is still running; the group id is kept for exactly that case.
stop_load() {
  [ -n "${load_pid:-}" ] || [ -n "${load_pgid:-}" ] || return 0
  [ -n "${load_pgid:-}" ] || load_pgid=$load_pid
  local leader_alive=0 deadline rc=0
  load_is_alive && leader_alive=1

  if group_is_alive; then
    if ! kill -TERM -- "-$load_pgid" 2>/dev/null; then
      [ -z "${load_pid:-}" ] || kill -TERM "$load_pid" 2>/dev/null
    fi
    deadline=$((SECONDS + stop_timeout))
    while [ "$SECONDS" -lt "$deadline" ]; do
      if { [ -n "${load_pid:-}" ] && load_is_alive; } || group_is_alive; then
        sleep 0.2
      else
        break
      fi
    done
    if group_is_alive; then
      if ! kill -KILL -- "-$load_pgid" 2>/dev/null; then
        [ -z "${load_pid:-}" ] || kill -KILL "$load_pid" 2>/dev/null
      fi
      sleep 0.2
    fi
  fi

  if [ -n "${load_pid:-}" ]; then
    wait "$load_pid" 2>/dev/null
    rc=$?
  fi
  if group_is_alive; then
    kill -KILL -- "-$load_pgid" 2>/dev/null || true
  fi

  if [ "$leader_alive" -eq 1 ]; then
    load_rc='stopped'
    if [ "${release_started:-0}" -eq 1 ]; then
      load_status='stopped-after-window'
    else
      load_status='stopped-before-window'
    fi
  else
    load_rc=${load_rc:-${rc:-0}}
    load_status=${load_status:-exited:$load_rc}
  fi
  load_pid=''
  load_pgid=''
  return 0
}

collect_sample() {
  SAMPLE_FIVE=$(prom_query "$fivexx_query")
  SAMPLE_P95_COMBINED=$(prom_query "$p95_query")
  SAMPLE_P95_TARGET=$(prom_query "$p95_query_target")
  if [ -e "$switch_marker" ]; then
    SAMPLE_P95=$SAMPLE_P95_TARGET
  else
    SAMPLE_P95=$SAMPLE_P95_COMBINED
  fi
  SAMPLE_RATE=$(prom_query "$rate_query")
  SAMPLE_PROBE=$(prom_query "$probe_query")
  SAMPLE_EDGE=$(edge_status)
  if load_is_alive; then SAMPLE_ALIVE=1; else SAMPLE_ALIVE=0; fi
  combined_ms=''
  case "$SAMPLE_P95_COMBINED" in
    '' | NaN) ;;
    *) combined_ms=$(seconds_to_ms "$SAMPLE_P95_COMBINED") ;;
  esac
  printf '%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$combined_ms" >>"$combined_tsv"
}

sample_breaches() {
  local b='' p95_ms=''
  if [ -z "$SAMPLE_FIVE" ]; then
    b="$b,fivexx_unavailable"
  elif gt "$SAMPLE_FIVE" 0.000001; then
    b="$b,fivexx=$SAMPLE_FIVE"
  fi
  if [ "${p95_enforced:-1}" -eq 1 ]; then
    if [ -z "$SAMPLE_P95" ] || [ "$SAMPLE_P95" = 'NaN' ]; then
      marker_epoch=0
      if [ -e "$switch_marker" ]; then
        marker_epoch=$(cat "$switch_marker" 2>/dev/null || printf '0')
      fi
      case "$marker_epoch" in '' | *[!0-9]*) marker_epoch=0 ;; esac
      # A target rate needs two scrapes after the switch. Tolerate the first
      # unavailable sample(s), then a missing target p95 is a real breach.
      if [ "$marker_epoch" -gt 0 ] && [ "$(date +%s)" -le $((marker_epoch + p95_grace)) ]; then
        :
      else
        b="$b,p95_unavailable"
      fi
    elif [ -n "$p95_limit_s" ] && gt "$SAMPLE_P95" "$p95_limit_s"; then
      p95_ms=$(seconds_to_ms "$SAMPLE_P95")
      b="$b,p95_spike:${p95_ms}ms>${p95_limit_ms}ms"
    fi
  fi
  if [ -z "$SAMPLE_RATE" ]; then
    b="$b,request_rate_unavailable"
  elif lt "$SAMPLE_RATE" "$min_rate"; then
    b="$b,request_rate_below:$SAMPLE_RATE<$min_rate"
  fi
  if [ -z "$SAMPLE_PROBE" ]; then
    b="$b,probe_unavailable"
  elif ! awk -v v="$SAMPLE_PROBE" 'BEGIN { exit !(v + 0 == 1) }'; then
    b="$b,probe_down:$SAMPLE_PROBE"
  fi
  case "$SAMPLE_EDGE" in
    2??) ;;
    *) b="$b,edge_http:${SAMPLE_EDGE:-empty}" ;;
  esac
  [ "$SAMPLE_ALIVE" = '1' ] || b="$b,load_exited"
  SAMPLE_BREACHES=${b#,}
}

sample_row() {
  local file=$1 elapsed=$2 p95_ms=''
  case "$SAMPLE_P95" in
    '' | NaN) ;;
    *) p95_ms=$(seconds_to_ms "$SAMPLE_P95") ;;
  esac
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${SAMPLE_FIVE:-}" "$p95_ms" \
    "${SAMPLE_RATE:-}" "${SAMPLE_PROBE:-}" "${SAMPLE_EDGE:-}" \
    "${SAMPLE_ALIVE:-0}" "$elapsed" >>"$file"
}

record_breaches() {
  local b old_ifs=$IFS
  IFS=','
  for b in $SAMPLE_BREACHES; do
    [ -n "$b" ] || continue
    if ! grep -Fqx -- "$b" "$breach_file" 2>/dev/null; then
      printf '%s\n' "$b" >>"$breach_file"
    fi
  done
  IFS=$old_ifs
}

observation_loop() {
  local stop=$1 start_epoch=$2 elapsed slept
  while [ ! -f "$stop" ]; do
    elapsed=$(( $(date +%s) - start_epoch ))
    collect_sample
    if [ -e "$switch_marker" ]; then
      p95_enforced=1
      sample_breaches
      sample_row "$samples_tsv" "$elapsed"
    else
      # Preparation: the edge may still be on the old colour, or temporarily
      # on the target while it is warmed. Keep the sample for diagnosis, but
      # p95 has no serving meaning yet.
      p95_enforced=0
      sample_breaches
      sample_row "$warmup_tsv" "$elapsed"
    fi
    if [ -n "$SAMPLE_BREACHES" ]; then
      record_breaches
    fi
    slept=0
    while [ "$slept" -lt "$sample_interval" ] && [ ! -f "$stop" ]; do
      sleep 1
      slept=$((slept + 1))
    done
  done
}

write_environment() {
  {
    printf 'started_utc=%s\n' "$started_utc"
    printf 'stack_file=deploy/staging/stack.env\n'
    printf 'stack_name=%s\n' "${CTT_STACK_NAME:-}"
    printf 'colour=%s\n' "$colour"
    printf 'edge_url=%s\n' "$edge_url"
    printf 'prometheus_url=%s\n' "$prom_display"
    printf 'probe_job=%s\n' "$CTT_PROBE_JOB"
    printf 'load_base_url=%s\n' "$load_base"
    printf 'load_runner=%s\n' "$load_runner"
    printf 'load_lock=%s\n' "${lock_file:-none}"
    printf 'load_duration=%s\n' "$load_duration"
    printf 'release_command=%s\n' "$release_cmd"
    printf 'release_observe_s=%s\n' "$observe"
    printf 'release_warmup=%s\n' "$warmup_cmd"
    printf 'warmup_timeout_s=%s\n' "$warmup_timeout"
    printf 'warmup_settle_s=%s\n' "$warmup_settle"
    printf 'warmup_max_p95_ms=%s\n' "${warmup_max_p95:-unmeasured}"
    printf 'warmup_k6=%s\n' "${k6_bin:-k6}"
    printf 'baseline_s=%s\n' "$baseline"
    printf 'preparation_allowance_s=%s\n' "$prep_allowance"
    printf 'window_elapsed_s=%s\n' "$final_elapsed"
    printf 'release_elapsed_s=%s\n' "$release_elapsed"
    printf 'sample_interval_s=%s\n' "$sample_interval"
    printf 'p95_factor=%s\n' "$factor"
    printf 'p95_allowance_ms=%s\n' "$allowance"
    printf 'p95_max_ms=%s\n' "$p95_max"
    printf 'p95_grace_s=%s\n' "$p95_grace"
    printf 'request_rate_floor_per_s=%s\n' "$min_rate"
    printf 'load_start_timeout_s=%s\n' "$start_timeout"
    printf 'load_stop_timeout_s=%s\n' "$stop_timeout"
    printf 'baseline_samples=%s\n' "$baseline_count"
    printf 'baseline_p95_ms=%s\n' "${baseline_p95_ms:-unmeasured}"
    printf 'p95_limit_ms=%s\n' "${p95_limit_ms:-unmeasured}"
  } >"$out_dir/environment.txt"
}

sample_count() {
  awk -F'\t' 'NR > 1 { n++ } END { print n + 0 }' "$samples_tsv" 2>/dev/null
}

max_p95() {
  awk -F'\t' 'FNR > 1 && $3 != "" && $3 != "NaN" {
      if (!seen || $3 + 0 > max) { max = $3 + 0; seen = 1 }
    }
    END { if (seen) printf "%.3f", max; else print "none" }' \
    "$samples_tsv" "$final_tsv" 2>/dev/null
}

max_fivexx() {
  awk -F'\t' 'FNR > 1 && $2 != "" {
      if (!seen || $2 + 0 > max) { max = $2 + 0; seen = 1 }
    }
    END { if (seen) printf "%.6f", max; else print "0" }' \
    "$samples_tsv" "$final_tsv" 2>/dev/null
}

write_verdict() {
  local verdict=$1 reasons_dedup
  reasons_dedup=$(dedupe_reasons)
  {
    printf 'verdict=%s\n' "$verdict"
    printf 'reasons=%s\n' "${reasons_dedup:-none}"
    printf 'colour=%s\n' "$colour"
    printf 'preparation_allowance_s=%s\n' "$prep_allowance"
    printf 'window_elapsed_s=%s\n' "$final_elapsed"
    printf 'release_elapsed_s=%s\n' "$release_elapsed"
    printf 'baseline_samples=%s\n' "$baseline_count"
    printf 'baseline_p95_ms=%s\n' "${baseline_p95_ms:-unmeasured}"
    printf 'p95_limit_ms=%s\n' "${p95_limit_ms:-unmeasured}"
    printf 'p95_rule=min(max_ms, median_baseline_ms*factor+allowance_ms)\n'
    printf 'p95_factor=%s\n' "$factor"
    printf 'p95_allowance_ms=%s\n' "$allowance"
    printf 'p95_max_ms=%s\n' "$p95_max"
    printf 'p95_grace_s=%s\n' "$p95_grace"
    printf 'fivexx_rule=sum(increase(http_server_requests_seconds_count{job="ctt-server",slot=~"blue|green",status=~"5.."}[60s])) == 0\n'
    printf 'fivexx_max=%s\n' "$(max_fivexx)"
    printf 'request_rate_floor_per_s=%s\n' "$min_rate"
    printf 'samples=%s\n' "$(sample_count)"
    printf 'max_p95_ms=%s\n' "$(max_p95)"
    printf 'release_exit=%s\n' "$release_status"
    printf 'load_status=%s\n' "$load_status"
    printf 'load_exit=%s\n' "${load_rc:-not-run}"
    printf 'evidence=%s\n' "$out_dir"
  } >"$out_dir/verdict.txt"
  write_environment
}

print_final() {
  local verdict=$1 reasons_dedup
  reasons_dedup=$(dedupe_reasons)
  if [ "$verdict" = 'PASS' ]; then
    printf 'CUTOVER: PASS colour=%s baseline_p95_ms=%s p95_limit_ms=%s samples=%s max_p95_ms=%s fivexx=0 observe=%ss evidence=%s\n' \
      "$colour" "$baseline_p95_ms" "$p95_limit_ms" "$(sample_count)" "$(max_p95)" "$observe" "$out_dir"
  else
    printf 'CUTOVER: RED (%s) colour=%s baseline_p95_ms=%s p95_limit_ms=%s samples=%s max_p95_ms=%s fivexx_max=%s release_exit=%s evidence=%s\n' \
      "${reasons_dedup:-none}" "$colour" "${baseline_p95_ms:-unmeasured}" \
      "${p95_limit_ms:-unmeasured}" "$(sample_count)" "$(max_p95)" "$(max_fivexx)" \
      "$release_status" "$out_dir"
  fi
}

finalize() {
  local rc=$1 verdict b
  stop_sampler
  if [ -n "${load_pid:-}" ] && ! load_is_alive; then
    wait "$load_pid" 2>/dev/null
    load_rc=$?
    load_pid=''
    load_status="exited:$load_rc"
    add_reason "load_exited:$load_rc"
  fi
  if [ -s "${breach_file:-}" ]; then
    while IFS= read -r b; do
      add_reason "$b"
    done <"$breach_file"
  fi
  if [ "${release_started:-0}" -eq 1 ] && [ "${release_status:-not-run}" != '0' ]; then
    add_reason "release_exit:$release_status"
  fi
  if [ "${release_started:-0}" -eq 1 ]; then
    [ "$(sample_count)" -ge 1 ] || add_reason 'no_observation_samples'
    [ "${final_elapsed:-0}" -ge "$observe" ] ||
      add_reason "window_coverage:${final_elapsed:-0}s<${observe}s"
  fi
  stop_load
  if [ "$rc" -eq 0 ]; then
    if [ -z "$(dedupe_reasons)" ] && [ "${release_status:-not-run}" = '0' ] &&
      [ "$(sample_count)" -ge 1 ]; then
      verdict='PASS'
    else
      verdict='RED'
      rc=1
    fi
  else
    verdict='RED'
  fi
  write_verdict "$verdict"
  print_final "$verdict"
  evidence_written=1
  return 0
}

fail() {
  add_reason "$1"
  finalize 1
  exit 1
}

on_exit() {
  local original=$?
  trap - EXIT INT TERM
  if [ "${evidence_written:-0}" -eq 0 ] && [ -n "${out_dir:-}" ] && [ -d "${out_dir:-}" ]; then
    finalize "$original"
    [ "$original" -eq 0 ] && original=1
  else
    stop_sampler
    stop_load
  fi
  exit "$original"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if ! "$curl_bin" -sf --max-time 5 "$prom_url/-/ready" >/dev/null 2>&1; then
  fail "prometheus_not_ready:$prom_display"
fi

load_cmd=("$load_runner" --scenario steady --out-dir "$out_dir/load" --base-url "$load_base")
if [ -n "$k6_bin" ]; then
  load_cmd+=(--k6 "$k6_bin")
fi
printf '== starting steady load: %s\n' "${load_cmd[*]}"
set -m
"${load_cmd[@]}" >>"$out_dir/load.log" 2>&1 &
load_pid=$!
load_pgid=$load_pid
load_status='starting'

warm_deadline=$((SECONDS + start_timeout))
while :; do
  if ! load_is_alive; then
    wait "$load_pid" 2>/dev/null
    load_rc=$?
    load_pid=''
    load_status="exited:$load_rc"
    add_reason "load_exited:$load_rc"
    printf 'release-under-load: load runner exited before the baseline (see %s)\n' \
      "$out_dir/load.log" >&2
    tail -n 10 "$out_dir/load.log" >&2 || true
    finalize "$([ "$load_rc" -eq 2 ] && echo 2 || echo 1)"
    exit "$([ "$load_rc" -eq 2 ] && echo 2 || echo 1)"
  fi
  w_five=$(prom_query "$fivexx_query")
  w_p95=$(prom_query "$p95_query")
  w_rate=$(prom_query "$rate_query")
  w_p95_ms=''
  case "$w_p95" in
    '' | NaN) ;;
    *) w_p95_ms=$(seconds_to_ms "$w_p95") ;;
  esac
  printf '%s\t%s\t%s\t%s\t\t\t1\t0\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${w_five:-}" "$w_p95_ms" "${w_rate:-}" \
    >>"$warmup_tsv"
  if [ -n "$w_five" ] && gt "$w_five" 0.000001; then
    fail "fivexx=$w_five before the cutover"
  fi
  if [ -n "$w_p95" ] && [ "$w_p95" != 'NaN' ] && [ -n "$w_rate" ] &&
    ! lt "$w_rate" "$min_rate"; then
    break
  fi
  if [ "$SECONDS" -ge "$warm_deadline" ]; then
    fail "no measured p95 under load within ${start_timeout}s (fivexx=${w_five:-none} p95=${w_p95_ms:-none}ms rate=${w_rate:-none})"
  fi
  sleep "$sample_interval"
done

load_status='running'
collect_sample
sample_breaches
if [ -n "$SAMPLE_BREACHES" ]; then
  fail "baseline: $SAMPLE_BREACHES"
fi
sample_row "$baseline_tsv" 0
baseline_values="$SAMPLE_P95"
baseline_count=1
baseline_start=$SECONDS
while :; do
  sleep "$sample_interval"
  if ! load_is_alive; then
    wait "$load_pid" 2>/dev/null
    load_rc=$?
    load_pid=''
    load_status="exited:$load_rc"
    add_reason "load_exited:$load_rc"
    fail "load runner exited during the baseline (exit $load_rc)"
  fi
  collect_sample
  sample_breaches
  if [ -n "$SAMPLE_BREACHES" ]; then
    fail "baseline: $SAMPLE_BREACHES"
  fi
  sample_row "$baseline_tsv" "$((SECONDS - baseline_start))"
  baseline_values="$baseline_values
$SAMPLE_P95"
  baseline_count=$((baseline_count + 1))
  [ "$((SECONDS - baseline_start))" -ge "$baseline" ] && break
done

baseline_p95_s=$(printf '%s\n' "$baseline_values" | sort -n |
  awk '{ v[NR] = $1 } END {
      if (NR % 2) printf "%.6f", v[(NR + 1) / 2];
      else printf "%.6f", (v[NR / 2] + v[NR / 2 + 1]) / 2
    }')
baseline_p95_ms=$(seconds_to_ms "$baseline_p95_s")
p95_limit_s=$(awk -v b="$baseline_p95_s" -v f="$factor" -v a="$allowance" -v m="$p95_max" \
  'BEGIN { l = b * f + a / 1000; max = m / 1000; if (l > max) l = max; printf "%.6f", l }')
p95_limit_ms=$(seconds_to_ms "$p95_limit_s")
# The gate the new colour must meet before the switch is the same
# baseline-relative limit the observation window judges, not the looser
# release contract: a warmup p95 that would fail the window must abort.
warmup_max_p95=$(awk -v v="$p95_limit_ms" 'BEGIN { printf "%d", v }')
export CTT_LOAD_WARMUP_MAX_P95_MS="$warmup_max_p95"

printf '== baseline p95=%sms (%s samples), limit=%sms; releasing %s for %ss\n' \
  "$baseline_p95_ms" "$baseline_count" "$p95_limit_ms" "$colour" "$observe"
printf '== release: %s %s --observe %s %s\n' "$release_cmd" "$colour" "$observe" \
  "${release_args[*]:-}"

release_started=1
obs_start=$(date +%s)
observation_loop "$stop_file" "$obs_start" &
sampler_pid=$!
"$release_cmd" "$colour" --observe "$observe" ${release_args[@]+"${release_args[@]}"} 2>&1 |
  tee "$out_dir/release.log"
release_status=${PIPESTATUS[0]}
stop_sampler

# The release returns after its own window. Judge coverage from the switch
# marker epoch, not from the start of a long preparation phase: a warmup that
# ran for minutes does not make a truncated post-switch window look complete.
end_epoch=$(date +%s)
release_elapsed=$(( end_epoch - obs_start ))
if [ -e "$switch_marker" ]; then
  switch_epoch=$(cat "$switch_marker" 2>/dev/null || printf '%s' "$end_epoch")
  case "$switch_epoch" in '' | *[!0-9]*) switch_epoch=$end_epoch ;; esac
  final_elapsed=$(( end_epoch - switch_epoch ))
  [ "$final_elapsed" -ge 0 ] || final_elapsed=0
else
  final_elapsed=0
fi

# Take one more sample so a breach in the last seconds is judged instead of
# falling between two ticks.
if [ -e "$switch_marker" ]; then
  p95_enforced=1
else
  p95_enforced=0
fi
collect_sample
sample_breaches
sample_row "$final_tsv" "$final_elapsed"
if [ -n "$SAMPLE_BREACHES" ]; then
  record_breaches
fi

finalize 0
if [ "$evidence_written" -eq 1 ] && [ -s "$out_dir/verdict.txt" ] &&
  grep -q '^verdict=PASS$' "$out_dir/verdict.txt"; then
  exit 0
fi
exit 1
