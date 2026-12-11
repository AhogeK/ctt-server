# Summary parsing and the threshold verdict for the P5.1 load harness.
#
# Sourced by run.sh. The runner owns the verdict: k6 thresholds are the same
# numbers (passed through the environment), but a summary is the evidence a
# nightly run keeps, so the contract is checked here as well.

load_breach() {
  if [ -n "$LOAD_LAST_BREACHES" ]; then
    LOAD_LAST_BREACHES="$LOAD_LAST_BREACHES,$1"
  else
    LOAD_LAST_BREACHES=$1
  fi
}

load_lt() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 < b + 0) }'
}

load_ge() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 >= b + 0) }'
}

load_log_tail() {
  local log=$1
  [ -s "$log" ] || return 0
  printf 'load: last lines of %s\n' "$log" >&2
  tail -n 10 "$log" >&2
}

load_invalid_summary() {
  local name=$1
  local rc=$2
  local log=$3
  load_breach invalid_summary
  printf 'scenario=%s verdict=RED breaches=%s k6_exit=%s k6_log=%s\n' \
    "$name" "$LOAD_LAST_BREACHES" "$rc" "$log"
  load_log_tail "$log"
  return 1
}

# Prints one machine-readable verdict line for a scenario.
# Returns 0 when every signal is inside its threshold, 1 otherwise.
load_report() {
  local name=$1
  local summary=$2
  local rc=$3
  local log=$4
  LOAD_LAST_BREACHES=''

  if [ ! -s "$summary" ]; then
    load_breach summary_missing
    printf 'scenario=%s verdict=RED breaches=%s k6_exit=%s k6_log=%s\n' \
      "$name" "$LOAD_LAST_BREACHES" "$rc" "$log"
    load_log_tail "$log"
    return 1
  fi

  # A missing metric is not a zero. handleSummary records what k6 did not emit
  # before this parser sees a field, so an incomplete run can never pass.
  local missing
  missing=$(jq -r '.missing_metrics // [] | join(",")' "$summary" 2>/dev/null) || missing='invalid'
  if [ -z "$missing" ]; then
    missing=$(jq -r 'if (.missing_metrics | type) == "array" then empty else "invalid" end' \
      "$summary" 2>/dev/null) || missing='invalid'
  fi
  if [ -n "$missing" ]; then
    load_breach "missing_metrics:$missing"
    printf 'scenario=%s verdict=RED breaches=%s missing_metrics=%s k6_exit=%s k6_log=%s\n' \
      "$name" "$LOAD_LAST_BREACHES" "$missing" "$rc" "$log"
    load_log_tail "$log"
    return 1
  fi

  local p95 duration_ms bytes requests server_rate limited_rate client_rate
  if ! p95=$(jq -er '.p95_ms' "$summary" 2>/dev/null) ||
    ! duration_ms=$(jq -er '.duration_ms' "$summary" 2>/dev/null) ||
    ! bytes=$(jq -er '.data_received_bytes' "$summary" 2>/dev/null) ||
    ! requests=$(jq -er '.requests' "$summary" 2>/dev/null) ||
    ! server_rate=$(jq -er '.server_error_rate' "$summary" 2>/dev/null) ||
    ! limited_rate=$(jq -er '.rate_limited_rate' "$summary" 2>/dev/null) ||
    ! client_rate=$(jq -er '.client_error_rate' "$summary" 2>/dev/null); then
    load_invalid_summary "$name" "$rc" "$log"
    return 1
  fi
  load_ge "$requests" 1 || load_breach no_requests

  local pages='' expected_pages='' drain_ms='' payload_bytes='' drain_complete=''
  local expected_requests='' dropped='' duration_s=''
  local bandwidth_ms=$duration_ms
  if [ "$name" = 'drain' ]; then
    if ! pages=$(jq -er '.drain_pages' "$summary" 2>/dev/null) ||
      ! payload_bytes=$(jq -er '.drain_payload_bytes' "$summary" 2>/dev/null) ||
      ! drain_ms=$(jq -er '.drain_duration_ms' "$summary" 2>/dev/null) ||
      ! drain_complete=$(jq -er '.drain_complete' "$summary" 2>/dev/null); then
      load_invalid_summary "$name" "$rc" "$log"
      return 1
    fi
    expected_pages=$LOAD_DRAIN_PAGES
    if [ "$drain_ms" != '0' ]; then
      bandwidth_ms=$drain_ms
    fi
    load_ge "$pages" "$expected_pages" || load_breach drain_pages
    load_lt "$drain_ms" "$LOAD_DRAIN_MAX_MS" || load_breach drain_duration
    load_ge "$drain_complete" 0.99 || load_breach drain_complete
  fi

  if [ "$name" = 'steady' ]; then
    # A VU starts at t=0 and again after each poll interval, so floor(duration
    # / interval) is the guaranteed floor per VU. One missed iteration per VU
    # is tolerated; a run that did nothing still falls far below it.
    duration_s=$(load_duration_seconds "$LOAD_STEADY_DURATION")
    expected_requests=$(awk -v vus="$LOAD_STEADY_VUS" -v d="$duration_s" \
      -v i="$LOAD_STEADY_INTERVAL" \
      'BEGIN { per = int(d / i); if (per < 1) per = 1; printf "%d", vus * per }')
    awk -v requests="$requests" -v vus="$LOAD_STEADY_VUS" -v expected="$expected_requests" \
      'BEGIN { exit !((requests + vus) >= expected) }' || load_breach sample_count
  elif [ "$name" = 'leaderboard' ]; then
    # The arrival-rate executor should produce rate * duration / 60 iterations.
    # k6 omits a zero-valued dropped_iterations counter, so absence is not a
    # missing required metric: a real drop still shows up as a sample
    # shortfall, and a present non-zero counter is a hard breach.
    dropped=$(jq -er '.dropped_iterations // "not-reported"' "$summary" 2>/dev/null) ||
      dropped='not-reported'
    duration_s=$(load_duration_seconds "$LOAD_LEADERBOARD_DURATION")
    expected_requests=$(awk -v rate="$LOAD_LEADERBOARD_RATE" -v d="$duration_s" \
      'BEGIN { printf "%d", int(rate * d / 60) }')
    if [ "$expected_requests" -ge 1 ] && ! load_ge "$requests" "$expected_requests"; then
      load_breach sample_count
    fi
    load_lt "$dropped" 1 || load_breach dropped_iterations
  fi

  load_lt "$p95" "$LOAD_P95_MS" || load_breach p95
  load_lt "$server_rate" "$LOAD_SERVER_ERROR_RATE" || load_breach server_errors
  load_lt "$limited_rate" "$LOAD_RATE_LIMITED_RATE" || load_breach rate_limited
  load_lt "$client_rate" "$LOAD_CLIENT_ERROR_RATE" || load_breach client_errors

  if load_lt "$duration_ms" 1; then
    load_breach duration_zero
  fi

  local seconds mbps
  seconds=$(awk -v ms="$bandwidth_ms" 'BEGIN { printf "%.2f", ms / 1000 }')
  mbps=$(awk -v bytes="$bytes" -v ms="$bandwidth_ms" \
    'BEGIN { if (ms <= 0) { printf "0.000000" } else { printf "%.6f", (bytes * 8 * 1000) / (ms * 1000000) } }')
  if load_lt "$LOAD_MIN_EGRESS_MBPS" 0.0000001; then
    :
  elif load_lt "$mbps" "$LOAD_MIN_EGRESS_MBPS"; then
    load_breach egress
  fi

  if [ "$rc" -eq 99 ]; then
    load_breach k6_threshold
  elif [ "$rc" -ne 0 ]; then
    load_breach "k6_exit_$rc"
  fi

  local verdict='PASS'
  [ -z "$LOAD_LAST_BREACHES" ] || verdict='RED'
  local line="scenario=$name p95_ms=$p95 p95_limit_ms=$LOAD_P95_MS egress_mbps=$mbps"
  line="$line egress_floor_mbps=$LOAD_MIN_EGRESS_MBPS server_error_rate=$server_rate"
  line="$line server_error_limit=$LOAD_SERVER_ERROR_RATE rate_limited_rate=$limited_rate"
  line="$line rate_limited_limit=$LOAD_RATE_LIMITED_RATE client_error_rate=$client_rate"
  line="$line client_error_limit=$LOAD_CLIENT_ERROR_RATE duration_s=$seconds requests=$requests"
  line="$line k6_exit=$rc"
  if [ "$name" = 'steady' ] || [ "$name" = 'leaderboard' ]; then
    line="$line expected_requests=$expected_requests"
  fi
  if [ "$name" = 'leaderboard' ]; then
    line="$line dropped_iterations=$dropped"
  fi
  if [ "$name" = 'drain' ]; then
    line="$line pages=$pages expected_pages=$expected_pages drain_ms=$drain_ms"
    line="$line drain_limit_ms=$LOAD_DRAIN_MAX_MS payload_bytes=$payload_bytes"
    line="$line drain_complete=$drain_complete"
  fi
  line="$line verdict=$verdict breaches=${LOAD_LAST_BREACHES:-none}"
  printf '%s\n' "$line"

  if [ "$verdict" = 'RED' ]; then
    load_log_tail "$log"
    return 1
  fi
  return 0
}
