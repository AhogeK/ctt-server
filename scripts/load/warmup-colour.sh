#!/usr/bin/env bash
# Warm a colour's authenticated request path before the edge moves (P5.2).
#
# `deploy/lib/release.sh` runs this through CTT_RELEASE_WARMUP once the new
# colour is ready and before switching traffic. The release supplies:
#
#   CTT_TARGET_COLOUR   blue|green, the colour being warmed
#   CTT_TARGET_URL      http://host:port/ctt-server for that colour
#
# The credentials are the P5.1 harness's, from the same environment file:
# CTT_LOAD_API_KEY and CTT_LOAD_DEVICE_ID. The k6 scenario runs VUS x ROUNDS
# pulls back-to-back; the first round is cold and the later rounds are warm.
# Give it the k6 binary with CTT_WARMUP_K6 (the cutover wrapper passes the
# pinned one) or --k6.
#
# Standalone:
#   CTT_LOAD_API_KEY=… CTT_LOAD_DEVICE_ID=… ./scripts/load/warmup-colour.sh \
#     --base-url http://127.0.0.1:28082/ctt-server
#
# The runner execs k6. 0 means warm; a non-zero k6 status means a request or
# threshold failed; 2 is a configuration error and 3 means k6 is missing. The
# API key is never printed.
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

usage() {
  sed -n '3,22p' "$0" | sed -e 's/^# \{0,1\}//' -e 's/^#$//'
}

die() {
  local status=$1 reason=$2
  printf 'warmup: %s\n' "$reason" >&2
  exit "$status"
}

base=${CTT_TARGET_URL:-${CTT_LOAD_BASE_URL:-}}
k6_bin=${CTT_WARMUP_K6:-${CTT_LOAD_K6_BIN:-k6}}
vus=${CTT_LOAD_WARMUP_VUS:-10}
rounds=${CTT_LOAD_WARMUP_ROUNDS:-3}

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
[ -n "$base" ] ||
  die 2 'no target colour URL: set CTT_TARGET_URL or pass --base-url'
case "$base" in
  *://*@*) die 2 'the target URL must not carry credentials' ;;
esac
while [ "${base%/}" != "$base" ]; do base=${base%/}; done

[ -n "${CTT_LOAD_API_KEY:-}" ] ||
  die 2 'CTT_LOAD_API_KEY is required to warm the authenticated path'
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

printf 'WARMUP: warming %s with %s VUs x %s rounds\n' "$base" "$vus" "$rounds"
# exec so the release's timeout and TERM reach the k6 process itself.
exec "$k6_bin" run "$script_dir/k6/warmup-poll.js"
