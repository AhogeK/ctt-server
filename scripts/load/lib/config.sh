# Defaults and validation for the P5.1 load harness.
#
# Sourced by run.sh. Every value comes from a CTT_LOAD_* environment
# variable; nothing here prints a credential. Configuration errors exit 2.

load_config_error() {
  printf 'load: config error: %s\n' "$1" >&2
  exit 2
}

load_is_uint() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

load_is_number() {
  printf '%s' "$1" | grep -Eq '^[0-9]+([.][0-9]+)?$'
}

load_is_duration() {
  printf '%s' "$1" | grep -Eq '^[0-9]+(ms|s|m|h)$'
}

load_is_uuid() {
  printf '%s' "$1" | grep -Eiq '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
}

load_require_uint() {
  load_is_uint "$2" || load_config_error "$1 must be a non-negative integer"
}

load_require_number() {
  load_is_number "$2" || load_config_error "$1 must be a non-negative number"
}

load_require_duration() {
  load_is_duration "$2" || load_config_error "$1 must be a duration such as 30s, 5m or 1h"
}

load_trim() {
  printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# Converts a k6-style duration (500ms, 30s, 5m, 1h) to seconds for the
# expected-sample arithmetic. Validation has already rejected other shapes.
load_duration_seconds() {
  local raw=$1
  local value=${raw%[a-z]*}
  local unit=${raw#"$value"}
  case "$unit" in
    ms) awk -v v="$value" 'BEGIN { printf "%.3f", v / 1000 }' ;;
    s) printf '%s' "$value" ;;
    m) awk -v v="$value" 'BEGIN { printf "%.0f", v * 60 }' ;;
    h) awk -v v="$value" 'BEGIN { printf "%.0f", v * 3600 }' ;;
    *) printf '0' ;;
  esac
}

# A load run is authenticated, and the pull endpoint advances a watermark, so
# a non-loopback target needs an explicit operator decision.
load_require_loopback_or_acceptance() {
  local url=$1
  if printf '%s' "$url" | grep -Eq '^https?://(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?(/|$)'; then
    return 0
  fi
  if [ "${CTT_LOAD_ALLOW_REMOTE:-0}" != '1' ]; then
    load_config_error \
      "CTT_LOAD_BASE_URL points outside loopback; set CTT_LOAD_ALLOW_REMOTE=1 to accept writes there"
  fi
}

load_normalise_base_url() {
  local url=$1
  case "$url" in
    http://* | https://*) ;;
    *) load_config_error 'CTT_LOAD_BASE_URL must start with http:// or https://' ;;
  esac
  case "$url" in
    *\?* | *\#* | *' '*)
      load_config_error 'CTT_LOAD_BASE_URL must not contain a query, fragment or space'
      ;;
  esac
  while [ "${url%/}" != "$url" ]; do
    url=${url%/}
  done
  printf '%s' "$url"
}

# Steady and drain use one account, so only the single-key sources apply. A
# multi-key file is a leaderboard concept and is deliberately ignored here.
load_collect_single_key() {
  local raw=''
  if [ -n "${CTT_LOAD_API_KEY_FILE:-}" ]; then
    [ -r "$CTT_LOAD_API_KEY_FILE" ] ||
      load_config_error "CTT_LOAD_API_KEY_FILE is not readable: $CTT_LOAD_API_KEY_FILE"
    raw=$(head -n 1 "$CTT_LOAD_API_KEY_FILE")
  elif [ -n "${CTT_LOAD_API_KEY:-}" ]; then
    raw=$CTT_LOAD_API_KEY
  fi
  raw=$(printf '%s' "$raw" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  if [ -z "$raw" ]; then
    load_config_error \
      'set CTT_LOAD_API_KEY_FILE or CTT_LOAD_API_KEY (leaderboard: CTT_LOAD_API_KEYS_FILE or CTT_LOAD_API_KEYS)'
  fi
  case "$raw" in
    cttak_*) ;;
    *) load_config_error 'each API key must start with cttak_' ;;
  esac
  LOAD_SINGLE_KEY=$raw
}

# The leaderboard needs one key per ~55 requests/min. It prefers the multi-key
# sources and falls back to the single key, which is valid for a smaller peak.
load_collect_leaderboard_keys() {
  local raw=''
  if [ -n "${CTT_LOAD_API_KEYS_FILE:-}" ]; then
    [ -r "$CTT_LOAD_API_KEYS_FILE" ] ||
      load_config_error "CTT_LOAD_API_KEYS_FILE is not readable: $CTT_LOAD_API_KEYS_FILE"
    raw=$(cat "$CTT_LOAD_API_KEYS_FILE")
  elif [ -n "${CTT_LOAD_API_KEYS:-}" ]; then
    raw=$CTT_LOAD_API_KEYS
  fi

  if [ -z "$(load_trim "$raw")" ]; then
    if [ -z "${LOAD_SINGLE_KEY:-}" ]; then
      load_collect_single_key
    fi
    LOAD_KEYS=$LOAD_SINGLE_KEY
    LOAD_KEY_COUNT=1
    return 0
  fi

  LOAD_KEYS=$(printf '%s' "$raw" | tr ',;' '\n' | tr -s '[:space:]' '\n' | sed -e '/^$/d')
  LOAD_KEY_COUNT=0
  while IFS= read -r key; do
    case "$key" in
      cttak_*) ;;
      *) load_config_error 'each API key must start with cttak_' ;;
    esac
    LOAD_KEY_COUNT=$((LOAD_KEY_COUNT + 1))
  done <<EOF
$LOAD_KEYS
EOF
}

load_validate() {
  case "$LOAD_SCENARIO" in
    steady | drain | leaderboard | all) ;;
    *)
      load_config_error "unknown scenario: $LOAD_SCENARIO (use steady, drain, leaderboard or all)"
      ;;
  esac

  LOAD_BASE_URL=$(load_normalise_base_url "$LOAD_BASE_URL")
  load_require_loopback_or_acceptance "$LOAD_BASE_URL"

  LOAD_P95_MS=${CTT_LOAD_P95_MS:-300}
  load_require_number CTT_LOAD_P95_MS "$LOAD_P95_MS"
  LOAD_SERVER_ERROR_RATE=${CTT_LOAD_SERVER_ERROR_RATE:-0.005}
  load_require_number CTT_LOAD_SERVER_ERROR_RATE "$LOAD_SERVER_ERROR_RATE"
  LOAD_RATE_LIMITED_RATE=${CTT_LOAD_RATE_LIMITED_RATE:-0.001}
  load_require_number CTT_LOAD_RATE_LIMITED_RATE "$LOAD_RATE_LIMITED_RATE"
  LOAD_CLIENT_ERROR_RATE=${CTT_LOAD_CLIENT_ERROR_RATE:-0.0001}
  load_require_number CTT_LOAD_CLIENT_ERROR_RATE "$LOAD_CLIENT_ERROR_RATE"
  LOAD_MIN_EGRESS_MBPS=${CTT_LOAD_MIN_EGRESS_MBPS:-0}
  load_require_number CTT_LOAD_MIN_EGRESS_MBPS "$LOAD_MIN_EGRESS_MBPS"

  LOAD_STEADY_VUS=${CTT_LOAD_VUS:-10}
  LOAD_STEADY_INTERVAL=${CTT_LOAD_POLL_INTERVAL_S:-15}
  LOAD_STEADY_DURATION=${CTT_LOAD_DURATION:-5m}
  LOAD_STEADY_CURSOR=${CTT_LOAD_STEADY_CURSOR:-0}
  LOAD_DRAIN_PAGES=${CTT_LOAD_DRAIN_PAGES:-106}
  LOAD_DRAIN_START=${CTT_LOAD_DRAIN_START_CHANGE_ID:-0}
  LOAD_DRAIN_MAX_MS=${CTT_LOAD_DRAIN_MAX_MS:-120000}
  LOAD_DRAIN_MAX_DURATION=${CTT_LOAD_DRAIN_MAX_DURATION:-10m}
  LOAD_LEADERBOARD_DIMENSION=${CTT_LOAD_LEADERBOARD_DIMENSION:-TOTAL}
  LOAD_LEADERBOARD_PERIOD=${CTT_LOAD_LEADERBOARD_PERIOD:-}
  LOAD_LEADERBOARD_LANGUAGE=${CTT_LOAD_LEADERBOARD_LANGUAGE:-}
  LOAD_LEADERBOARD_LIMIT=${CTT_LOAD_LEADERBOARD_LIMIT:-20}
  LOAD_LEADERBOARD_VUS=${CTT_LOAD_LEADERBOARD_VUS:-10}
  LOAD_LEADERBOARD_DURATION=${CTT_LOAD_LEADERBOARD_DURATION:-1m}
  LOAD_LEADERBOARD_RATE=${CTT_LOAD_LEADERBOARD_RATE:-}

  load_require_uint CTT_LOAD_VUS "$LOAD_STEADY_VUS"
  [ "$LOAD_STEADY_VUS" -ge 1 ] || load_config_error 'CTT_LOAD_VUS must be at least 1'
  load_require_number CTT_LOAD_POLL_INTERVAL_S "$LOAD_STEADY_INTERVAL"
  awk -v v="$LOAD_STEADY_INTERVAL" 'BEGIN { exit !(v > 0) }' ||
    load_config_error 'CTT_LOAD_POLL_INTERVAL_S must be greater than zero'
  load_require_duration CTT_LOAD_DURATION "$LOAD_STEADY_DURATION"
  load_require_uint CTT_LOAD_STEADY_CURSOR "$LOAD_STEADY_CURSOR"

  load_require_uint CTT_LOAD_DRAIN_PAGES "$LOAD_DRAIN_PAGES"
  [ "$LOAD_DRAIN_PAGES" -ge 1 ] || load_config_error 'CTT_LOAD_DRAIN_PAGES must be at least 1'
  load_require_uint CTT_LOAD_DRAIN_START_CHANGE_ID "$LOAD_DRAIN_START"
  load_require_uint CTT_LOAD_DRAIN_MAX_MS "$LOAD_DRAIN_MAX_MS"
  [ "$LOAD_DRAIN_MAX_MS" -ge 1 ] || load_config_error 'CTT_LOAD_DRAIN_MAX_MS must be at least 1'
  load_require_duration CTT_LOAD_DRAIN_MAX_DURATION "$LOAD_DRAIN_MAX_DURATION"

  load_require_uint CTT_LOAD_LEADERBOARD_LIMIT "$LOAD_LEADERBOARD_LIMIT"
  [ "$LOAD_LEADERBOARD_LIMIT" -ge 1 ] && [ "$LOAD_LEADERBOARD_LIMIT" -le 100 ] ||
    load_config_error 'CTT_LOAD_LEADERBOARD_LIMIT must be between 1 and 100'
  load_require_uint CTT_LOAD_LEADERBOARD_VUS "$LOAD_LEADERBOARD_VUS"
  [ "$LOAD_LEADERBOARD_VUS" -ge 1 ] || load_config_error 'CTT_LOAD_LEADERBOARD_VUS must be at least 1'
  load_require_duration CTT_LOAD_LEADERBOARD_DURATION "$LOAD_LEADERBOARD_DURATION"

  case "$LOAD_LEADERBOARD_DIMENSION" in
    TOTAL | STREAK | NIGHT_OWL | EARLY_BIRD | GROWTH | ACTIVE_DAYS | LANGUAGE) ;;
    *) load_config_error 'CTT_LOAD_LEADERBOARD_DIMENSION is not a leaderboard dimension' ;;
  esac
  if [ -n "$LOAD_LEADERBOARD_PERIOD" ]; then
    case "$LOAD_LEADERBOARD_PERIOD" in
      ALL | WEEK | MONTH | YEAR) ;;
      *) load_config_error 'CTT_LOAD_LEADERBOARD_PERIOD must be ALL, WEEK, MONTH or YEAR' ;;
    esac
  fi
  if [ "$LOAD_LEADERBOARD_DIMENSION" = 'STREAK' ] && [ -n "$LOAD_LEADERBOARD_PERIOD" ] &&
    [ "$LOAD_LEADERBOARD_PERIOD" != 'ALL' ]; then
    load_config_error 'STREAK supports only the ALL period'
  fi
  if [ "$LOAD_LEADERBOARD_DIMENSION" = 'GROWTH' ] && [ "$LOAD_LEADERBOARD_PERIOD" = 'ALL' ]; then
    load_config_error 'GROWTH does not support the ALL period'
  fi
  if [ "$LOAD_LEADERBOARD_DIMENSION" = 'LANGUAGE' ]; then
    [ -n "$LOAD_LEADERBOARD_LANGUAGE" ] ||
      load_config_error 'CTT_LOAD_LEADERBOARD_LANGUAGE is required for dimension=LANGUAGE'
  elif [ -n "$LOAD_LEADERBOARD_LANGUAGE" ]; then
    load_config_error 'CTT_LOAD_LEADERBOARD_LANGUAGE is only valid for dimension=LANGUAGE'
  fi

  if [ "$LOAD_SCENARIO" = 'steady' ] || [ "$LOAD_SCENARIO" = 'all' ]; then
    awk -v vus="$LOAD_STEADY_VUS" -v interval="$LOAD_STEADY_INTERVAL" \
      'BEGIN { exit !((vus * 60 / interval) <= 540) }' ||
      load_config_error \
        "CTT_LOAD_VUS at CTT_LOAD_POLL_INTERVAL_S would exceed 600 pulls/min per account; lower VUs or raise the interval"
  fi

  if [ "$LOAD_SCENARIO" = 'steady' ] || [ "$LOAD_SCENARIO" = 'drain' ] ||
    [ "$LOAD_SCENARIO" = 'all' ]; then
    load_collect_single_key
  fi
  if [ "$LOAD_SCENARIO" = 'leaderboard' ] || [ "$LOAD_SCENARIO" = 'all' ]; then
    load_collect_leaderboard_keys
  fi

  if [ "$LOAD_SCENARIO" = 'leaderboard' ] || [ "$LOAD_SCENARIO" = 'all' ]; then
    case "$LOAD_LEADERBOARD_RATE" in
      '') LOAD_LEADERBOARD_RATE=$((LOAD_KEY_COUNT * 40)) ;;
      *)
        load_require_uint CTT_LOAD_LEADERBOARD_RATE "$LOAD_LEADERBOARD_RATE"
        [ "$LOAD_LEADERBOARD_RATE" -ge 1 ] ||
          load_config_error 'CTT_LOAD_LEADERBOARD_RATE must be at least 1'
        ;;
    esac
    awk -v rate="$LOAD_LEADERBOARD_RATE" -v keys="$LOAD_KEY_COUNT" \
      'BEGIN { exit !((rate / keys) <= 55) }' ||
      load_config_error \
        "CTT_LOAD_LEADERBOARD_RATE leaves more than 55 requests/min per account; add keys or lower the rate"
  fi

  if [ "$LOAD_SCENARIO" = 'steady' ] || [ "$LOAD_SCENARIO" = 'drain' ] || [ "$LOAD_SCENARIO" = 'all' ]; then
    [ -n "${CTT_LOAD_DEVICE_ID:-}" ] ||
      load_config_error 'CTT_LOAD_DEVICE_ID is required for the steady and drain scenarios'
    load_is_uuid "$CTT_LOAD_DEVICE_ID" ||
      load_config_error 'CTT_LOAD_DEVICE_ID must be a UUID'
    LOAD_DEVICE_ID=$CTT_LOAD_DEVICE_ID
  fi

  if [ -z "${LOAD_OUT_DIR:-}" ]; then
    LOAD_OUT_DIR="$LOAD_REPO_ROOT/.omp/acceptance/p5-1/runs/$(date -u +%Y%m%dT%H%M%SZ)"
  fi
  mkdir -p "$LOAD_OUT_DIR" ||
    load_config_error "cannot create the output directory: $LOAD_OUT_DIR"
}

load_export_k6_env() {
  local scenario=$1
  export CTT_LOAD_BASE_URL="$LOAD_BASE_URL"
  export CTT_LOAD_SCENARIO_NAME="$scenario"
  export CTT_LOAD_P95_MS="$LOAD_P95_MS"
  export CTT_LOAD_SERVER_ERROR_RATE="$LOAD_SERVER_ERROR_RATE"
  export CTT_LOAD_RATE_LIMITED_RATE="$LOAD_RATE_LIMITED_RATE"
  export CTT_LOAD_CLIENT_ERROR_RATE="$LOAD_CLIENT_ERROR_RATE"

  case "$scenario" in
    steady)
      export CTT_LOAD_API_KEY="$LOAD_SINGLE_KEY"
      unset CTT_LOAD_API_KEYS
      export CTT_LOAD_DEVICE_ID="$LOAD_DEVICE_ID"
      export CTT_LOAD_VUS="$LOAD_STEADY_VUS"
      export CTT_LOAD_POLL_INTERVAL_S="$LOAD_STEADY_INTERVAL"
      export CTT_LOAD_DURATION="$LOAD_STEADY_DURATION"
      export CTT_LOAD_STEADY_CURSOR="$LOAD_STEADY_CURSOR"
      ;;
    drain)
      export CTT_LOAD_API_KEY="$LOAD_SINGLE_KEY"
      unset CTT_LOAD_API_KEYS
      export CTT_LOAD_DEVICE_ID="$LOAD_DEVICE_ID"
      export CTT_LOAD_DRAIN_PAGES="$LOAD_DRAIN_PAGES"
      export CTT_LOAD_DRAIN_START_CHANGE_ID="$LOAD_DRAIN_START"
      export CTT_LOAD_DRAIN_MAX_MS="$LOAD_DRAIN_MAX_MS"
      export CTT_LOAD_DRAIN_MAX_DURATION="$LOAD_DRAIN_MAX_DURATION"
      ;;
    leaderboard)
      unset CTT_LOAD_API_KEY
      export CTT_LOAD_API_KEYS="$LOAD_KEYS"
      export CTT_LOAD_LEADERBOARD_RATE="$LOAD_LEADERBOARD_RATE"
      export CTT_LOAD_LEADERBOARD_DURATION="$LOAD_LEADERBOARD_DURATION"
      export CTT_LOAD_LEADERBOARD_VUS="$LOAD_LEADERBOARD_VUS"
      export CTT_LOAD_LEADERBOARD_DIMENSION="$LOAD_LEADERBOARD_DIMENSION"
      export CTT_LOAD_LEADERBOARD_PERIOD="$LOAD_LEADERBOARD_PERIOD"
      export CTT_LOAD_LEADERBOARD_LANGUAGE="$LOAD_LEADERBOARD_LANGUAGE"
      export CTT_LOAD_LEADERBOARD_LIMIT="$LOAD_LEADERBOARD_LIMIT"
      ;;
  esac
}
