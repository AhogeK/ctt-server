#!/usr/bin/env bash
# Host-only fault drill: disconnect the frp client (frpc) on the deployment host.
#
# This drill is deliberately not part of the Docker stack drills. It stops the
# systemd unit that holds the tunnel client, proves the public path degrades
# while the local application keeps serving, waits for the TunnelDown alert,
# then starts the unit again and proves the public path and the probe recover.
#
# It never touches frps, nginx, the application containers or the data plane.
# The public URL is an operator input on purpose: the repository does not carry
# deployment addresses.
#
# Usage: scripts/drills/frpc-disconnect.sh --allow-host-tunnel --public-url URL
#        [--unit frpc] [--local-url URL] [--prometheus-url URL]
#        [--probe-job blackbox-public] [--alert-name TunnelDown]
#        [--alert-wait SECS] [--expected-public-code 503]
#        [--evidence DIR] [--timeout SECS] [--dry-run | --confirm]
# Exit: 0 green/dry-run; 1 red; 2 usage; 3 guard; 4 timeout; 5 recovery incomplete.
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/common.sh
. "$script_dir/lib/common.sh"

drill_init frpc-disconnect
drill_parse_common_args "$@"

drill_allow_host_tunnel=0
drill_unit=frpc
drill_public_url=${CTT_DRILL_PUBLIC_URL:-}
drill_local_url=${CTT_DRILL_LOCAL_URL:-http://127.0.0.1:18080/ctt-server/api/v1/config/public}
drill_prometheus_url=${CTT_PROMETHEUS_URL:-http://127.0.0.1:9090}
drill_probe_job=${CTT_PROBE_JOB:-blackbox-public}
drill_alert_name=TunnelDown
drill_alert_wait=300
drill_expected_public_code=503
while [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ]; do
  arg=${DRILL_EXTRA_ARGS[0]}
  DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
  case "$arg" in
    --allow-host-tunnel) drill_allow_host_tunnel=1 ;;
    --unit)
      [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ] || drill_usage_error "--unit needs a value"
      drill_unit=${DRILL_EXTRA_ARGS[0]}
      DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
      ;;
    --unit=*) drill_unit=${arg#*=} ;;
    --public-url)
      [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ] || drill_usage_error "--public-url needs a value"
      drill_public_url=${DRILL_EXTRA_ARGS[0]}
      DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
      ;;
    --public-url=*) drill_public_url=${arg#*=} ;;
    --local-url)
      [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ] || drill_usage_error "--local-url needs a value"
      drill_local_url=${DRILL_EXTRA_ARGS[0]}
      DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
      ;;
    --local-url=*) drill_local_url=${arg#*=} ;;
    --prometheus-url)
      [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ] || drill_usage_error "--prometheus-url needs a value"
      drill_prometheus_url=${DRILL_EXTRA_ARGS[0]}
      DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
      ;;
    --prometheus-url=*) drill_prometheus_url=${arg#*=} ;;
    --probe-job)
      [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ] || drill_usage_error "--probe-job needs a value"
      drill_probe_job=${DRILL_EXTRA_ARGS[0]}
      DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
      ;;
    --probe-job=*) drill_probe_job=${arg#*=} ;;
    --alert-name)
      [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ] || drill_usage_error "--alert-name needs a value"
      drill_alert_name=${DRILL_EXTRA_ARGS[0]}
      DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
      ;;
    --alert-name=*) drill_alert_name=${arg#*=} ;;
    --alert-wait)
      [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ] || drill_usage_error "--alert-wait needs a value"
      drill_alert_wait=${DRILL_EXTRA_ARGS[0]}
      DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
      ;;
    --alert-wait=*) drill_alert_wait=${arg#*=} ;;
    --expected-public-code)
      [ ${#DRILL_EXTRA_ARGS[@]} -gt 0 ] || drill_usage_error "--expected-public-code needs a value"
      drill_expected_public_code=${DRILL_EXTRA_ARGS[0]}
      DRILL_EXTRA_ARGS=("${DRILL_EXTRA_ARGS[@]:1}")
      ;;
    --expected-public-code=*) drill_expected_public_code=${arg#*=} ;;
    *) drill_usage_error "unexpected argument '$arg'" ;;
  esac
done
case "$drill_alert_wait" in
  '' | *[!0-9]*) drill_usage_error "--alert-wait needs a positive integer" ;;
esac
case "$drill_expected_public_code" in
  '' | *[!0-9]*) drill_usage_error "--expected-public-code needs an HTTP status" ;;
esac

if [ "$DRILL_DRY_RUN" = 1 ]; then
  cat <<EOF
DRILL PLAN: frpc-disconnect (host-only; requires --allow-host-tunnel)
host role: deployment host owning the frp client unit
unit: $drill_unit (frps is refused)
guards: Linux, systemd, passwordless sudo, unit exists and starts frpc (not frps),
        unit active, https public URL supplied by the operator, loopback local
        URL and Prometheus, Prometheus reachable
steps:
  1. baseline: GET $drill_local_url -> 200
     GET <public-url> -> 200
     Prometheus: sum(probe_success{job="$drill_probe_job"}) == count(...) > 0
  2. sudo systemctl stop $drill_unit; assert inactive
  3. within 90s: GET <public-url> -> $drill_expected_public_code
     within 15s: GET $drill_local_url -> 200 (the local application still serves)
     within 180s: sum(probe_success{job="$drill_probe_job"}) == 0
     within ${drill_alert_wait}s: alert $drill_alert_name is pending or firing
  4. sudo systemctl start $drill_unit; assert active
     within 180s: GET <public-url> -> 200 and all probes succeed
     within ${drill_alert_wait}s: alert $drill_alert_name is inactive
evidence: $DRILL_EVIDENCE_ROOT/frpc-disconnect/<UTC>-<pid>/{evidence.md,logs/}
note: stopping frpc causes a real public outage of the site behind the tunnel;
      run it in an announced window. Nothing Docker-backed is touched.
exit: 0 green, 1 red, 2 usage, 3 guard refusal (nothing touched), 4 timeout,
      5 tunnel recovery incomplete
EOF
  exit 0
fi

[ "$drill_allow_host_tunnel" = 1 ] ||
  drill_refuse "--allow-host-tunnel is required; this drill stops a real tunnel"

# Static target checks run before evidence and before any host access, so a
# wrong unit or a non-https public URL refuses without recording a run.
case "$drill_unit" in
  *frps*) drill_refuse "refusing to control '$drill_unit': frps belongs to the access host, this drill is the client" ;;
esac
case "$drill_unit" in
  *frpc*) ;;
  *) drill_refuse "unit '$drill_unit' does not name the frp client" ;;
esac
[ -n "$drill_public_url" ] ||
  drill_refuse "--public-url is required (the repository does not carry deployment addresses)"
case "$drill_public_url" in
  https://*) ;;
  *) drill_refuse "--public-url must be https://" ;;
esac
# A loopback URL is parsed, not prefix-matched: the authority must be exactly
# 127.0.0.1 or localhost, with no userinfo and only an optional numeric port.
# `http://127.0.0.1:8080@evil.invalid` must not pass, and neither may a host
# suffix such as 127.0.0.1.evil.invalid.
is_loopback_url() {
  local url=$1 rest authority host port
  case "$url" in
    http://*) rest=${url#http://} ;;
    *) return 1 ;;
  esac
  authority=${rest%%/*}
  case "$authority" in
    '' | *@* | *\?* | *#* | *:) return 1 ;;
  esac
  host=${authority%%:*}
  port=
  case "$authority" in
    *:*) port=${authority##*:} ;;
  esac
  host=${host,,}
  case "$host" in
    127.0.0.1 | localhost) ;;
    *) return 1 ;;
  esac
  if [ -n "$port" ]; then
    case "$port" in
      *[!0-9]*) return 1 ;;
    esac
    { [ "$port" -ge 1 ] && [ "$port" -le 65535 ]; } || return 1
  fi
  return 0
}
if ! is_loopback_url "$drill_local_url"; then
  drill_refuse "--local-url must be http://127.0.0.1[:port] or http://localhost[:port] without userinfo"
fi
if ! is_loopback_url "$drill_prometheus_url"; then
  drill_refuse "--prometheus-url must be http://127.0.0.1[:port] or http://localhost[:port] without userinfo"
fi

drill_require_execution
[ "$(uname -s)" = Linux ] || drill_refuse "the frpc drill requires the Linux deployment host"
drill_require_tool systemctl curl jq timeout
command -v sudo >/dev/null 2>&1 || [ "$(id -u)" -eq 0 ] ||
  drill_refuse "root or passwordless sudo is required to control the systemd unit"
SUDO=()
if [ "$(id -u)" -ne 0 ]; then
  sudo -n true 2>/dev/null || drill_refuse "passwordless sudo is required to stop and start $drill_unit"
  SUDO=(sudo -n)
fi

systemctl cat "$drill_unit" >/dev/null 2>&1 ||
  drill_refuse "systemd unit '$drill_unit' does not exist on this host"
exec_start=$(systemctl show -p ExecStart --value "$drill_unit" 2>/dev/null || true)
case "$exec_start" in
  *frps*) drill_refuse "unit '$drill_unit' starts frps; refusing" ;;
  *frpc*) ;;
  *) drill_refuse "unit '$drill_unit' does not start frpc ('$exec_start')" ;;
esac
[ "$(systemctl is-active "$drill_unit")" = active ] ||
  drill_refuse "unit '$drill_unit' is not active; there is nothing to disconnect"
DRILL_PROMETHEUS_URL=$drill_prometheus_url
if ! curl -sS --max-time 5 "$DRILL_PROMETHEUS_URL/api/v1/status/buildinfo" >/dev/null 2>&1; then
  drill_refuse "Prometheus at $DRILL_PROMETHEUS_URL is unreachable; the alert assertion cannot run"
fi
drill_guard_ok "unit '$drill_unit' is active and starts frpc: $exec_start"

DRILL_UNIT_STOPPED=0

drill_cleanup() {
  if [ "$DRILL_UNIT_STOPPED" = 1 ]; then
    drill_record "cleanup: starting $drill_unit"
    if timeout 60 "${SUDO[@]}" systemctl start "$drill_unit" \
      >>"$DRILL_LOG_DIR/cleanup.log" 2>&1; then
      DRILL_UNIT_STOPPED=0
    else
      drill_record "cleanup: systemctl start $drill_unit failed; restore the tunnel manually"
    fi
  fi
}

probe_sum() {
  local file="$DRILL_LOG_DIR/probe-sum.json"
  curl -sS --max-time 10 --get \
    --data-urlencode "query=sum(probe_success{job=\"$drill_probe_job\"})" \
    "$DRILL_PROMETHEUS_URL/api/v1/query" -o "$file" || return 1
  jq -r '.data.result[0].value[1] // "none"' "$file" 2>/dev/null
}

probe_count() {
  local file="$DRILL_LOG_DIR/probe-count.json"
  curl -sS --max-time 10 --get \
    --data-urlencode "query=count(probe_success{job=\"$drill_probe_job\"})" \
    "$DRILL_PROMETHEUS_URL/api/v1/query" -o "$file" || return 1
  jq -r '.data.result[0].value[1] // "none"' "$file" 2>/dev/null
}

alert_state() {
  local file="$DRILL_LOG_DIR/alert-state.json"
  curl -sS --max-time 10 "$DRILL_PROMETHEUS_URL/api/v1/rules?type=alert" -o "$file" || return 1
  jq -r --arg name "$drill_alert_name" \
    '.data.groups[].rules[] | select(.name == $name and .type == "alerting") | .state' \
    "$file" 2>/dev/null | head -n 1
}

# systemd state waits are separate from the Docker helper in lib/common.sh.
wait_unit_state() {
  local expected=$1 limit=$2 start=$SECONDS state=unknown
  while :; do
    state=$(systemctl is-active "$drill_unit" 2>/dev/null || true)
    if [ "$state" = "$expected" ]; then
      ev "- observed: unit $drill_unit is $state after $((SECONDS - start))s"
      return 0
    fi
    if [ $((SECONDS - start)) -ge "$limit" ]; then
      ev "- TIMEOUT: unit $drill_unit is ${state:-unknown}, expected $expected"
      return "$DRILL_EXIT_TIMEOUT"
    fi
    sleep 2
  done
}

drill_step "baseline: tunnel, public path and local path are healthy"
if ! wait_http "baseline-local" "$drill_local_url" 30 200 ''; then
  drill_red_now "the local application was not serving before the drill; the tunnel was not stopped"
fi
if ! wait_http "baseline-public" "$drill_public_url" 30 200 ''; then
  drill_red_now "the public path was not 200 before the drill; the tunnel was not stopped"
fi
probes_before=$(probe_sum)
probe_total=$(probe_count)
drill_record "- probe_success sum before: ${probes_before:-unknown} of count ${probe_total:-unknown}"
if [ -z "$probes_before" ] || [ -z "$probe_total" ] ||
  [ "$probes_before" = none ] || [ "$probe_total" = none ] ||
  ! awk -v s="$probes_before" -v c="$probe_total" 'BEGIN { exit !(c > 0 && s == c) }'; then
  drill_red_now "public probes were not all successful before the drill; the tunnel was not stopped"
fi
state_before=$(alert_state || true)
drill_record "- alert $drill_alert_name before: ${state_before:-unknown}"

drill_step "injection: stop the frp client unit"
# Arm recovery before the stop: even a partially failed `systemctl stop`
# leaves the client down, and the tunnel must come back on exit.
DRILL_UNIT_STOPPED=1
if ! run_logged "stop-frpc" 60 "${SUDO[@]}" systemctl stop "$drill_unit"; then
  drill_red_now "systemctl stop $drill_unit failed; the tunnel may still be up"
fi
if ! wait_unit_state inactive 20; then
  drill_record "vacuously: systemd did not report the unit inactive; continuing to observation"
fi

drill_step "observation: public path degrades, local path and alert behave"
observation_rc=0
if ! wait_http "public-tunnel-down" "$drill_public_url" 90 "$drill_expected_public_code" ''; then
  observation_rc=$?
fi
if ! wait_http "local-tunnel-down" "$drill_local_url" 15 200 ''; then
  [ "$observation_rc" -ne 0 ] || observation_rc=$?
fi

probes_zero=0
start_seconds=$SECONDS
while :; do
  sum=$(probe_sum)
  if [ "$sum" = 0 ]; then
    probes_zero=1
    drill_record "- probe_success sum during the outage: 0"
    break
  fi
  if [ $((SECONDS - start_seconds)) -ge 180 ]; then
    drill_record "- TIMEOUT: probes did not all fail within 180s (last: ${sum:-unreadable})"
    [ "$observation_rc" -ne 0 ] || observation_rc=$DRILL_EXIT_TIMEOUT
    break
  fi
  sleep 5
done

alert_observed=0
state=
start_seconds=$SECONDS
while :; do
  state=$(alert_state || true)
  case "$state" in
    pending | firing)
      alert_observed=1
      drill_record "- alert $drill_alert_name state during the outage: $state"
      break
      ;;
  esac
  if [ $((SECONDS - start_seconds)) -ge "$drill_alert_wait" ]; then
    drill_record "- TIMEOUT: alert $drill_alert_name did not fire within ${drill_alert_wait}s (last: ${state:-unknown})"
    [ "$observation_rc" -ne 0 ] || observation_rc=$DRILL_EXIT_TIMEOUT
    break
  fi
  sleep 5
done

drill_step "recovery: start the frp client and prove the public path returns"
recovery_rc=0
if run_logged "start-frpc" 60 "${SUDO[@]}" systemctl start "$drill_unit"; then
  DRILL_UNIT_STOPPED=0
  wait_unit_state active 30 ||
    recovery_rc=$DRILL_EXIT_RECOVERY
  wait_http "public-tunnel-recovered" "$drill_public_url" 180 200 '' ||
    recovery_rc=$DRILL_EXIT_RECOVERY
  probes_after=
  start_seconds=$SECONDS
  while :; do
    probes_after=$(probe_sum)
    total_after=$(probe_count)
    if [ -n "$probes_after" ] && [ -n "$total_after" ] &&
      [ "$probes_after" != none ] && [ "$total_after" != none ] &&
      awk -v s="$probes_after" -v c="$total_after" 'BEGIN { exit !(c > 0 && s == c) }'; then
      drill_record "- probe_success sum after recovery: $probes_after of $total_after"
      break
    fi
    if [ $((SECONDS - start_seconds)) -ge 180 ]; then
      drill_record "- TIMEOUT: probes did not recover within 180s (last: ${probes_after:-unreadable})"
      recovery_rc=$DRILL_EXIT_RECOVERY
      break
    fi
    sleep 5
  done
else
  drill_record "RED: systemctl start $drill_unit failed"
  recovery_rc=$DRILL_EXIT_RECOVERY
fi

if [ "$recovery_rc" -eq 0 ]; then
  state_after=unknown
  start_seconds=$SECONDS
  while :; do
    state_after=$(alert_state || true)
    if [ "$state_after" = inactive ]; then
      drill_record "- alert $drill_alert_name after recovery: inactive"
      break
    fi
    if [ $((SECONDS - start_seconds)) -ge "$drill_alert_wait" ]; then
      drill_record "- note: alert $drill_alert_name still ${state_after:-unknown} after recovery; probe is green"
      break
    fi
    sleep 5
  done
fi

if [ "$recovery_rc" -ne 0 ]; then
  drill_finish "$DRILL_EXIT_RECOVERY" RED "tunnel recovery incomplete; start $drill_unit and verify the public path"
elif [ "$observation_rc" -ne 0 ] || [ "$probes_zero" != 1 ] || [ "$alert_observed" != 1 ]; then
  drill_finish "$DRILL_EXIT_RED" RED "the outage did not produce the expected public/alert state; see logs"
else
  drill_finish 0 green "public path $drill_expected_public_code while frpc was stopped, local path 200, probes 0, $drill_alert_name $state, tunnel recovered"
fi
