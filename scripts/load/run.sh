#!/usr/bin/env bash
#
# P5.1 load harness: three k6 scenarios against a running ctt-server.
#
#   steady       constant VUs polling one device at a plugin cadence
#   drain        one device draining its full history page by page
#   leaderboard  a read peak on /api/v1/leaderboard
#
# The runner validates the configuration, runs k6 with an exported summary,
# then prints p95, egress bandwidth and a threshold verdict. It exits 0 on
# green, 1 on a threshold breach and 2 on invalid configuration. A missing k6
# or jq is a dependency failure (3), not a test result.
# k6 2.x is required (verified with 2.4.0); another major exits 3.
#
# Acceptance status: the scenarios and verdicts are covered by stub-based
# tests; a real nightly run against staging and the deployment egress
# measurement are still pending, so a green local run is not that proof.
#
# Usage: scripts/load/run.sh [--scenario steady|drain|leaderboard|all]
#                            [--out-dir DIR] [--base-url URL] [--k6 PATH]
#
# Every knob is a CTT_LOAD_* environment variable; see deploy/load/load.env.example.
# The pull scenarios are authenticated writes (the device watermark advances),
# so a target outside loopback requires CTT_LOAD_ALLOW_REMOTE=1.
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd -- "$script_dir/../.." && pwd)

# shellcheck source=scripts/load/lib/config.sh
. "$script_dir/lib/config.sh"
# shellcheck source=scripts/load/lib/report.sh
. "$script_dir/lib/report.sh"

usage() {
  sed -n '3,24p' "$0" | sed -e 's/^# \{0,1\}//' -e 's/^#$//'
  cat <<'EOF'

Scenarios:
  steady       constant VUs polling a device cursor (default 5m)
  drain        106 pages from one device, measuring egress bandwidth
  leaderboard  constant-arrival-rate reads against the global leaderboard
  all          steady, then drain, then leaderboard

Environment (defaults):
  CTT_LOAD_BASE_URL       http://127.0.0.1:18080/ctt-server
  CTT_LOAD_API_KEY        cttak_... (or CTT_LOAD_API_KEY_FILE, 0440)
  CTT_LOAD_API_KEYS_FILE  newline/comma separated keys for the leaderboard
  CTT_LOAD_DEVICE_ID      UUID owned by the key; all steady VUs share it
  CTT_LOAD_P95_MS         300
  CTT_LOAD_SERVER_ERROR_RATE 0.005
  CTT_LOAD_RATE_LIMITED_RATE 0.001
  CTT_LOAD_CLIENT_ERROR_RATE 0.0001
  CTT_LOAD_MIN_EGRESS_MBPS 0 (report only; set a floor to gate bandwidth)
  CTT_LOAD_VUS            10
  CTT_LOAD_POLL_INTERVAL_S 15
  CTT_LOAD_DURATION       5m
  CTT_LOAD_DRAIN_PAGES    106
  CTT_LOAD_DRAIN_MAX_MS   120000
  CTT_LOAD_LEADERBOARD_RATE  keys * 40 per minute
  CTT_LOAD_LEADERBOARD_DIMENSION TOTAL
  CTT_LOAD_ALLOW_REMOTE   0 (1 accepts a non-loopback target)

Output: one `scenario=... p95_ms=... egress_mbps=... verdict=...` line per
scenario, then `LOAD: PASS` or `LOAD: RED (reasons)`. k6 logs and exported
summaries stay in --out-dir. The API key is never printed.
EOF
}

scenario=''
out_dir=''
base_url=''
k6_bin=${CTT_LOAD_K6_BIN:-k6}
while [ $# -gt 0 ]; do
  case "$1" in
    --scenario)
      [ $# -ge 2 ] || { printf 'load: --scenario needs a value\n' >&2; exit 2; }
      scenario=$2
      shift 2
      ;;
    --out-dir)
      [ $# -ge 2 ] || { printf 'load: --out-dir needs a value\n' >&2; exit 2; }
      out_dir=$2
      shift 2
      ;;
    --base-url)
      [ $# -ge 2 ] || { printf 'load: --base-url needs a value\n' >&2; exit 2; }
      base_url=$2
      shift 2
      ;;
    --k6)
      [ $# -ge 2 ] || { printf 'load: --k6 needs a value\n' >&2; exit 2; }
      k6_bin=$2
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      printf 'load: unknown argument: %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

LOAD_SCENARIO=${scenario:-${CTT_LOAD_SCENARIO:-all}}
LOAD_OUT_DIR=${out_dir:-${CTT_LOAD_OUT_DIR:-}}
LOAD_BASE_URL=${base_url:-${CTT_LOAD_BASE_URL:-http://127.0.0.1:18080/ctt-server}}
LOAD_K6_BIN=$k6_bin
LOAD_REPO_ROOT=$repo_root

load_validate

if ! command -v jq >/dev/null 2>&1; then
  printf 'load: jq is required to read the k6 summary\n' >&2
  exit 3
fi
if ! command -v "$LOAD_K6_BIN" >/dev/null 2>&1; then
  printf 'load: k6 is required; install k6 or pass --k6 PATH (missing: %s)\n' "$LOAD_K6_BIN" >&2
  exit 3
fi

# k6's summary and executor APIs change across majors. Installer changes are
# outside this slice, so verify the binary that is about to be trusted.
k6_min_version=2.0.0
k6_max_version=3.0.0
k6_version_output=$("$LOAD_K6_BIN" version 2>/dev/null) || {
  printf 'load: cannot read the k6 version from %s\n' "$LOAD_K6_BIN" >&2
  exit 3
}
k6_version=$(printf '%s\n' "$k6_version_output" |
  sed -n 's/.*k6 v\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -n 1)
if [ -z "$k6_version" ]; then
  printf 'load: cannot parse the k6 version from: %s\n' "$k6_version_output" >&2
  exit 3
fi
case "$k6_version" in
  2.*) ;;
  *)
    printf 'load: k6 %s is outside the supported range %s..%s\n' \
      "$k6_version" "$k6_min_version" "$k6_max_version" >&2
    exit 3
    ;;
esac

run_scenario() {
  local name=$1
  local script=$2
  local summary="$LOAD_OUT_DIR/$name-summary.json"
  local log="$LOAD_OUT_DIR/$name-k6.log"
  local rc=0

  load_export_k6_env "$name"
  rm -f "$summary"
  export CTT_LOAD_SUMMARY_PATH="$summary"
  "$LOAD_K6_BIN" run "$script" >"$log" 2>&1 || rc=$?
  if load_report "$name" "$summary" "$rc" "$log"; then
    return 0
  fi
  if [ -n "$LOAD_REASONS" ]; then
    LOAD_REASONS="$LOAD_REASONS $name:$LOAD_LAST_BREACHES"
  else
    LOAD_REASONS="$name:$LOAD_LAST_BREACHES"
  fi
  return 1
}

LOAD_REASONS=''
load_failed=0

case "$LOAD_SCENARIO" in
  steady)
    run_scenario steady "$script_dir/k6/steady-poll.js" || load_failed=1
    ;;
  drain)
    run_scenario drain "$script_dir/k6/drain-106-pages.js" || load_failed=1
    ;;
  leaderboard)
    run_scenario leaderboard "$script_dir/k6/leaderboard-peak.js" || load_failed=1
    ;;
  all)
    run_scenario steady "$script_dir/k6/steady-poll.js" || load_failed=1
    run_scenario drain "$script_dir/k6/drain-106-pages.js" || load_failed=1
    run_scenario leaderboard "$script_dir/k6/leaderboard-peak.js" || load_failed=1
    ;;
esac

if [ "$load_failed" -ne 0 ]; then
  printf 'LOAD: RED (%s)\n' "$LOAD_REASONS"
  exit 1
fi
printf 'LOAD: PASS (out=%s)\n' "$LOAD_OUT_DIR"
exit 0
