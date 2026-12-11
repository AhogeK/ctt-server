#!/usr/bin/env bash
# Warm a colour through the edge before the cutover switch (P5.2).
#
# `deploy/lib/release.sh` runs this through CTT_RELEASE_WARMUP after pointing
# the edge at the new colour and before the real switch. The release supplies:
#
#   CTT_TARGET_COLOUR   blue|green, the colour being warmed
#   CTT_TARGET_URL      the edge base URL, e.g. http://127.0.0.1:28080/ctt-server
#
# The credentials are the P5.1 harness's: CTT_LOAD_API_KEY_FILE (first line,
# trimmed) or CTT_LOAD_API_KEY, and CTT_LOAD_DEVICE_ID. The k6 scenario runs
# the steady cadence (default 10 VUs, one pull every 15 s) for twenty rounds
# (five minutes); the last four rounds are measured and their p95 must stay
# under CTT_LOAD_WARMUP_MAX_P95_MS (default 300). A colour that is still cold
# fails the warmup instead of being switched to.
#
# The runner goes through the edge on purpose: the edge forwards
# X-Forwarded-Proto/X-Forwarded-For, and the application's request-context and
# security filters are part of the latency the window measures. A direct
# colour-port warmup does not load that path.
#
# Standalone:
#   CTT_LOAD_API_KEY=… CTT_LOAD_DEVICE_ID=… ./scripts/load/warmup-colour.sh \
#     --base-url http://127.0.0.1:28080/ctt-server
#
# The runner execs k6. 0 means warm; k6's non-zero status means a request or
# the measured p95 failed; 2 is a configuration error and 3 means k6 is
# missing. The API key is never printed.
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

usage() {
  sed -n '3,26p' "$0" | sed -e 's/^# \{0,1\}//' -e 's/^#$//'
}

die() {
  local status=$1 reason=$2
  printf 'warmup: %s\n' "$reason" >&2
  exit "$status"
}

base=${CTT_TARGET_URL:-${CTT_LOAD_BASE_URL:-}}
k6_bin=${CTT_WARMUP_K6:-${CTT_LOAD_K6_BIN:-k6}}
vus=${CTT_LOAD_WARMUP_VUS:-${CTT_LOAD_VUS:-10}}
rounds=${CTT_LOAD_WARMUP_ROUNDS:-20}
interval=${CTT_LOAD_WARMUP_INTERVAL_S:-${CTT_LOAD_POLL_INTERVAL_S:-15}}
measure_from=${CTT_LOAD_WARMUP_MEASURE_FROM:-16}
max_p95=${CTT_LOAD_WARMUP_MAX_P95_MS:-300}

while [ $# -gt 0 ]; do
  case "$1" in
    --base-url)
      [ $# -ge 2 ] || die 2 '--base-url needs a value'
      base=$2
      shift 2
      ;;
    --k6)
      [ $# -ge 2 ] || die 2 '--k6 needs a value'
      k6_bin=$2
      shift 2
      ;;
    --vus)
      [ $# -ge 2 ] || die 2 '--vus needs a value'
      vus=$2
      shift 2
      ;;
    --rounds)
      [ $# -ge 2 ] || die 2 '--rounds needs a value'
      rounds=$2
      shift 2
      ;;
    --interval)
      [ $# -ge 2 ] || die 2 '--interval needs a value'
      interval=$2
      shift 2
      ;;
    --measure-from)
      [ $# -ge 2 ] || die 2 '--measure-from needs a value'
      measure_from=$2
      shift 2
      ;;
    --max-p95-ms)
      [ $# -ge 2 ] || die 2 '--max-p95-ms needs a value'
      max_p95=$2
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die 2 "unknown argument: $1"
      ;;
  esac
done

is_positive_int() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) [ "$1" -ge 1 ] ;;
  esac
}

is_positive_int "$vus" || die 2 "vus must be a positive integer: $vus"
is_positive_int "$rounds" || die 2 "rounds must be a positive integer: $rounds"
is_positive_int "$interval" || die 2 "interval must be a positive integer: $interval"
is_positive_int "$measure_from" || die 2 "measure-from must be a positive integer: $measure_from"
[ "$measure_from" -lt "$rounds" ] ||
  die 2 "measure-from ($measure_from) must be below rounds ($rounds)"
case "$max_p95" in
  '' | *[!0-9]*) die 2 "max-p95-ms must be a positive integer: $max_p95" ;;
  *) [ "$max_p95" -ge 1 ] || die 2 "max-p95-ms must be at least 1" ;;
esac

[ -n "$base" ] ||
  die 2 'no target URL: set CTT_TARGET_URL or pass --base-url'
case "$base" in
  *\?* | *\#* | *' '*) die 2 'the target URL must not contain a query, fragment or space' ;;
  *://*@*) die 2 'the target URL must not carry credentials' ;;
esac
while [ "${base%/}" != "$base" ]; do base=${base%/}; done
# Mirror the load harness: the pull advances a watermark, so a non-loopback
# target needs an explicit operator decision.
if ! printf '%s' "$base" | grep -Eq '^https?://(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?(/|$)'; then
  [ "${CTT_LOAD_ALLOW_REMOTE:-0}" = '1' ] ||
    die 2 "target URL points outside loopback; set CTT_LOAD_ALLOW_REMOTE=1 to accept writes there"
fi

# Mirror load_collect_single_key: the file is the single-key source when set,
# its first line is trimmed, and the result is exported without printing it.
raw_key=''
if [ -n "${CTT_LOAD_API_KEY_FILE:-}" ]; then
  [ -r "$CTT_LOAD_API_KEY_FILE" ] ||
    die 2 "CTT_LOAD_API_KEY_FILE is not readable: $CTT_LOAD_API_KEY_FILE"
  raw_key=$(head -n 1 "$CTT_LOAD_API_KEY_FILE")
elif [ -n "${CTT_LOAD_API_KEY:-}" ]; then
  raw_key=$CTT_LOAD_API_KEY
fi
raw_key=$(printf '%s' "$raw_key" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
[ -n "$raw_key" ] ||
  die 2 'set CTT_LOAD_API_KEY_FILE or CTT_LOAD_API_KEY to warm the authenticated path'
case "$raw_key" in
  cttak_*) ;;
  *) die 2 'the API key must start with cttak_' ;;
esac
export CTT_LOAD_API_KEY="$raw_key"

[ -n "${CTT_LOAD_DEVICE_ID:-}" ] ||
  die 2 'CTT_LOAD_DEVICE_ID is required to warm the authenticated path'

if [ -x "$k6_bin" ]; then
  :
elif command -v "$k6_bin" >/dev/null 2>&1; then
  k6_bin=$(command -v "$k6_bin")
else
  die 3 "k6 is required; install k6, pass --k6 PATH or set CTT_WARMUP_K6 (missing: $k6_bin)"
fi

export CTT_LOAD_BASE_URL="$base"
export CTT_LOAD_WARMUP_VUS="$vus"
export CTT_LOAD_WARMUP_ROUNDS="$rounds"
export CTT_LOAD_WARMUP_INTERVAL_S="$interval"
export CTT_LOAD_WARMUP_MEASURE_FROM="$measure_from"
export CTT_LOAD_WARMUP_MAX_P95_MS="$max_p95"

printf 'WARMUP: %s at %s VUs x %s rounds, %ss cadence, measured from round %s, p95 < %sms\n' \
  "$base" "$vus" "$rounds" "$interval" "$measure_from" "$max_p95"
# exec so the release's timeout and TERM reach the k6 process itself.
exec "$k6_bin" run "$script_dir/k6/warmup-poll.js"
