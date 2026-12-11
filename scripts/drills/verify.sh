#!/usr/bin/env bash
# Self-check for the P5.3 fault drills.
#
# Proves without Docker, curl, systemd or a live stack that:
#   - every script parses and --help exits 0,
#   - every drill prints a plan under --dry-run and exits 0,
#   - the production/staging/confirmation/allow-flag guards refuse with exit 3
#     in the early, pre-matrix scenarios,
#   - an invalid option, a relaxed disk bound, or a drill failure inside
#     `all --dry-run` exits non-zero,
#   - a functional-stub guard matrix breaks one isolation fact per case against
#     a simulated live stack; each case must refuse with exit 3 and issue no
#     destructive command, so removing a guard turns the case red; every matrix
#     invocation is recorded with its exit, action log and evidence paths,
#   - a failed stop in stop-db and frpc is still followed by a start,
#   - stop-db and stop-redis keep wait_http's exit code: a readiness probe
#     that never reports 503 during the outage is red, never green, and the
#     final RED names the probe that actually failed,
#   - kill-app proves the restart policy only with a host-process SIGKILL and
#     reports BLOCKED (exit 6) when no safe path exists; docker kill, a manual
#     stop, is never accepted as proof,
#   - early dry-run and refusal paths, before the matrix stubs replace the
#     recording stubs, invoke no external command and write no evidence.
#
# The external commands are replaced by stubs that record any invocation, so a
# leak in the guard order turns into a FAIL here instead of an incident. This
# script never executes a drill.
#
# Usage: scripts/drills/verify.sh
# Prints DRILLS: green | DRILLS: RED; exits non-zero on red.
set -uo pipefail

cd "$(dirname -- "$0")/../.." || exit 2

fail=0
last_output=
note() { printf '%s\n' "$*"; }
bad() {
  printf 'FAIL: %s\n' "$*" >&2
  fail=1
}

for file in scripts/drills/*.sh scripts/drills/lib/*.sh; do
  if bash -n "$file"; then
    note "syntax ok: $file"
  else
    bad "syntax: $file"
  fi
done

tmp=$(mktemp -d "${TMPDIR:-/tmp}/ctt-drill-verify-XXXXXX") || exit 2
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
stub_log="$tmp/stub.log"
: >"$stub_log"

# Every external command a drill could reach during a dry run or a guard
# refusal; each records its argv, which must stay empty.
for tool in docker systemctl curl jq sudo losetup mount umount mkfs.ext4 kill; do
  cat >"$tmp/bin/$tool" <<'STUB'
#!/usr/bin/env bash
printf '%s %s\n' "$(basename "$0")" "$*" >>"$STUB_LOG"
exit 1
STUB
  chmod +x "$tmp/bin/$tool"
done
export STUB_LOG=$stub_log

run_case() {
  local name=$1 expected=$2
  shift 2
  local rc=0
  last_output=$(PATH="$tmp/bin:$PATH" "$@" 2>&1) || rc=$?
  if [ "$rc" -ne "$expected" ]; then
    bad "$name: expected exit $expected, got $rc"
    printf '%s\n' "$last_output" >&2
    return 1
  fi
  note "ok: $name (exit $expected)"
  return 0
}

expect_output() {
  local name=$1 pattern=$2
  if printf '%s\n' "$last_output" | grep -q -- "$pattern"; then
    note "ok: $name mentions '$pattern'"
  else
    bad "$name: output does not mention '$pattern'"
  fi
}

for drill in stop-db stop-redis kill-app disk-full outbox-stuck frpc-disconnect; do
  run_case "$drill --help" 0 "scripts/drills/$drill.sh" --help || true
done

run_case "all --dry-run" 0 scripts/drills/run-drill.sh all --dry-run --evidence "$tmp/evidence"
plans=$(printf '%s\n' "$last_output" | grep -c 'DRILL PLAN:')
if [ "$plans" -eq 6 ]; then
  note "ok: all --dry-run printed six plans"
else
  bad "all --dry-run printed $plans plans, expected 6"
fi

run_case "stop-db --dry-run" 0 scripts/drills/stop-db.sh --dry-run --evidence "$tmp/evidence"
expect_output "stop-db --dry-run" 'docker stop --time 10 ctt-postgres'
expect_output "stop-db --dry-run" 'OUT_OF_SERVICE'

run_case "stop-redis --dry-run" 0 scripts/drills/stop-redis.sh --dry-run --evidence "$tmp/evidence"
expect_output "stop-redis --dry-run" 'docker stop --time 10 ctt-redis'

run_case "kill-app --dry-run" 0 scripts/drills/kill-app.sh --dry-run --evidence "$tmp/evidence"
expect_output "kill-app --dry-run" 'SIGKILL the container'
expect_output "kill-app --dry-run" 'RestartCount'
expect_output "kill-app --dry-run" 'BLOCKED'

run_case "disk-full --dry-run" 0 scripts/drills/disk-full.sh --dry-run --evidence "$tmp/evidence"
expect_output "disk-full --dry-run" 'loop'
expect_output "disk-full --dry-run" 'ENOSPC'
expect_output "disk-full --dry-run" 'never filled'

run_case "outbox-stuck --dry-run" 0 scripts/drills/outbox-stuck.sh --dry-run --evidence "$tmp/evidence"
expect_output "outbox-stuck --dry-run" 'mail_outbox'
expect_output "outbox-stuck --dry-run" 'cttserver_business_mail_pending_oldest_seconds'

run_case "frpc-disconnect --dry-run" 0 scripts/drills/frpc-disconnect.sh \
  --dry-run --allow-host-tunnel --public-url https://example.invalid --evidence "$tmp/evidence"
expect_output "frpc-disconnect --dry-run" 'frps is refused'
expect_output "frpc-disconnect --dry-run" 'TunnelDown'

# Guard refusals must happen before evidence and before any external command.
run_case "production is refused" 3 scripts/drills/stop-db.sh \
  --stack prod --confirm --evidence "$tmp/evidence"
run_case "staging needs --allow-staging" 3 scripts/drills/stop-redis.sh \
  --stack staging --confirm --evidence "$tmp/evidence"
run_case "execution needs --confirm" 3 scripts/drills/kill-app.sh \
  --evidence "$tmp/evidence"
run_case "frpc needs --allow-host-tunnel" 3 scripts/drills/frpc-disconnect.sh \
  --confirm --public-url https://example.invalid --evidence "$tmp/evidence"
run_case "disk-full refuses production" 3 scripts/drills/disk-full.sh \
  --stack prod --confirm --evidence "$tmp/evidence"

# Usage errors stay distinct from guard refusals.
run_case "outbox min-age must exceed the threshold" 2 scripts/drills/outbox-stuck.sh \
  --min-age-seconds 300 --dry-run
run_case "unknown option" 2 scripts/drills/stop-db.sh --bogus --dry-run
run_case "all cannot execute" 2 scripts/drills/run-drill.sh all --confirm
run_case "all propagates a drill failure" 2 scripts/drills/run-drill.sh all --dry-run --bogus

# Usage bounds for disk-full: the size cap and the absolute host floor cannot
# be relaxed by a flag.
run_case "disk-full enforces its hard size cap" 2 scripts/drills/disk-full.sh \
  --size-mb 512 --dry-run
run_case "disk-full floor cannot be lowered" 2 scripts/drills/disk-full.sh \
  --min-host-free-mib 10 --dry-run

# --- Guard matrix with a simulated live stack -------------------------------
# These stubs answer like the real containers and record every destructive
# command. Each case breaks one isolation fact; it passes only when the drill
# refuses (exit 3) and issues no stop, kill or start. Removing the matching
# guard lets the drill proceed, which changes the exit code or the action log
# and fails the case. Two recovery cases assert that a failed stop is still
# followed by a start.
fixture="$tmp/fixture"
mkdir -p "$fixture"
export STUB_FIXTURE=$fixture

cat >"$tmp/bin/docker" <<'STUB'
#!/usr/bin/env bash
set -u
fixture=$STUB_FIXTURE
record() { printf '%s\n' "$*" >>"$fixture/actions.log"; }
project_of() {
  if [ -f "$fixture/$1.project" ]; then cat "$fixture/$1.project"; else cat "$fixture/project"; fi
}
exists() { [ -f "$fixture/$1.state" ]; }
cmd=$1
shift
case "$cmd" in
  info)
    if [ "${1:-}" = "-f" ] && [ "${2:-}" = '{{.Name}}' ]; then
      cat "$fixture/engine-name" 2>/dev/null || echo Linux
    fi
    exit 0
    ;;
  inspect)
    tmpl= name=
    while [ $# -gt 0 ]; do
      case "$1" in
        -f) tmpl=$2; shift 2 ;;
        *) name=$1; shift ;;
      esac
    done
    [ -n "$name" ] || exit 1
    if [ -z "$tmpl" ]; then exists "$name" || exit 1; exit 0; fi
    case "$tmpl" in
      '{{.State.Status}}') exists "$name" && cat "$fixture/$name.state" || exit 1 ;;
      '{{.RestartCount}}') cat "$fixture/$name.restarts" 2>/dev/null || echo 0 ;;
      '{{.State.StartedAt}}') cat "$fixture/$name.started" 2>/dev/null || echo before ;;
      '{{.State.Pid}}') cat "$fixture/$name.pid" 2>/dev/null || echo 0 ;;
      '{{.HostConfig.RestartPolicy.Name}}') cat "$fixture/$name.restart" 2>/dev/null || echo unless-stopped ;;
      *Health*) echo healthy ;;
      *Config.Labels*) project_of "$name" ;;
      *Config.Env*) [ -f "$fixture/$name.env" ] && cat "$fixture/$name.env" || exit 1 ;;
      *OOMKilled*) cat "$fixture/kill-inspect" 2>/dev/null || echo 'running|0|false' ;;
      *) exit 1 ;;
    esac
    ;;
  stop)
    name=${!#}
    record "docker stop $name"
    if [ -f "$fixture/fail-stop" ]; then exit 1; fi
    echo exited >"$fixture/$name.state"
    ;;
  start)
    name=${!#}
    record "docker start $name"
    echo running >"$fixture/$name.state"
    ;;
  top)
    name=$1
    record "docker top $name"
    pid=$(cat "$fixture/$name.pid" 2>/dev/null) || exit 1
    printf 'UID PID PPID C STIME TTY TIME CMD\n'
    printf 'root %s 1 0 00:00 ? 00:00:00 java\n' "$pid"
    ;;
  kill)
    # Docker treats kill as a manual stop: the container stays exited and the
    # restart policy does not act. A drill that uses this cannot turn green.
    name=${!#}
    record "docker kill $name"
    echo exited >"$fixture/$name.state"
    ;;
  exec)
    record "docker exec"
    exit 0
    ;;
  *) exit 1 ;;
esac
STUB
cat >"$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -u
out=/dev/null url= write=0 query=
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -w) write=1; shift 2 ;;
    --max-time) shift 2 ;;
    --get) shift ;;
    --data-urlencode) query=$2; shift 2 ;;
    http*) url=$1; shift ;;
    *) shift ;;
  esac
done
pg=$(cat "$STUB_FIXTURE/ctt-postgres.state" 2>/dev/null || echo missing)
stg_pg=$(cat "$STUB_FIXTURE/ctt-stg-postgres.state" 2>/dev/null || echo missing)
redis_ok=1
for redis in ctt-redis ctt-stg-redis; do
  if [ -f "$STUB_FIXTURE/$redis.state" ] && [ "$(cat "$STUB_FIXTURE/$redis.state")" != running ]; then
    redis_ok=0
  fi
done
dep_down=0
if { [ "$pg" != running ] && [ "$stg_pg" != running ]; } || [ "$redis_ok" != 1 ]; then
  dep_down=1
fi
case "$url" in
  *status/buildinfo*) body='{"status":"success"}'; code=200 ;;
  *actuator/health/readiness*)
    if [ -f "$STUB_FIXTURE/readiness-stuck" ]; then
      # The outage fixture keeps readiness UP: the drill must not accept it.
      body='{"status":"UP"}'
      code=200
    elif { [ "$pg" = running ] || [ "$stg_pg" = running ]; } && [ "$redis_ok" = 1 ]; then
      body='{"status":"UP"}'
      code=200
    else
      body='{"status":"OUT_OF_SERVICE"}'
      code=503
    fi
    ;;
  *actuator/health/liveness*)
    if [ -f "$STUB_FIXTURE/liveness-stuck" ] && [ "$dep_down" = 1 ]; then
      body='{"status":"DOWN"}'
      code=503
    else
      body='{"status":"UP"}'
      code=200
    fi
    ;;
  *api/v1/config/public*)
    if [ -f "$STUB_FIXTURE/api-stuck" ] && [ "$dep_down" = 1 ]; then
      body='{"status":"error"}'
      code=500
    else
      body='{}'
      code=200
    fi
    ;;
  *actuator/prometheus*) body='cttserver_business_mail_pending_oldest_seconds 0.0'; code=200 ;;
  *api/v1/query*)
    case "$query" in
      *count\(probe_success*) body='{"data":{"result":[{"value":[0,"1"]}]}}' ;;
      *sum\(probe_success*) body='{"data":{"result":[{"value":[0,"1"]}]}}' ;;
      *) body='{"data":{"result":[{"value":[0,"1"]}]}}' ;;
    esac
    code=200
    ;;
  *api/v1/rules*) body='{"data":{"groups":[]}}'; code=200 ;;
  *) body='{}'; code=200 ;;
esac
printf '%s' "$body" >"$out"
[ "$write" = 1 ] && printf '%s' "$code"
exit 0
STUB
cat >"$tmp/bin/sudo" <<'STUB'
#!/usr/bin/env bash
set -u
[ "${1:-}" = "-n" ] && shift
if [ -f "$STUB_FIXTURE/fail-sudo" ]; then exit 1; fi
exec "$@"
STUB
cat >"$tmp/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
set -u
fixture=$STUB_FIXTURE
record() { printf '%s\n' "$*" >>"$fixture/actions.log"; }
case "${1:-}" in
  cat) exit 0 ;;
  show) cat "$fixture/frpc.exec" 2>/dev/null || echo '{ path=/usr/bin/frpc ; }' ;;
  is-active) cat "$fixture/frpc.state" 2>/dev/null || echo active ;;
  stop)
    record "systemctl stop $2"
    if [ -f "$fixture/fail-systemctl-stop" ]; then exit 1; fi
    echo inactive >"$fixture/frpc.state"
    ;;
  start)
    record "systemctl start $2"
    echo active >"$fixture/frpc.state"
    ;;
  *) exit 1 ;;
esac
STUB
cat >"$tmp/bin/uname" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "-srm" ]; then echo 'Linux fixture 6.0 aarch64'; else echo Linux; fi
STUB
cat >"$tmp/bin/jq" <<'STUB'
#!/usr/bin/env bash
set -u
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    -r) shift ;;
    --arg) shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
count=${#args[@]}
[ "$count" -ge 2 ] || exit 1
filter=${args[count - 2]}
file=${args[count - 1]}
case "$filter" in
  *value\[1\]*)
    sed -n 's/.*"value":\[[0-9.]*,"\([^"]*\)".*/\1/p' "$file" | head -n 1
    ;;
  *length*) echo 1 ;;
  *rules* | *state*) cat "$STUB_FIXTURE/alert-state" 2>/dev/null || echo inactive ;;
  *) echo 0 ;;
esac
STUB
cat >"$tmp/bin/kill" <<'STUB'
#!/usr/bin/env bash
# Simulates a host-process SIGKILL: the container's main process dies and the
# restart policy brings the container back, unless kill-no-restart says it
# does not (the manual-stop behaviour Docker has for docker kill).
set -u
fixture=$STUB_FIXTURE
record() { printf '%s\n' "$*" >>"$fixture/actions.log"; }
sig=${1:-}
sig=${sig#-}
pid=${2:-}
record "kill -$sig $pid"
if [ -f "$fixture/fail-kill" ]; then exit 1; fi
for pid_file in "$fixture"/*.pid; do
  [ -e "$pid_file" ] || continue
  [ "$pid" = "$(cat "$pid_file")" ] || continue
  name=$(basename "$pid_file" .pid)
  if [ -f "$fixture/kill-no-restart" ]; then
    echo exited >"$fixture/$name.state"
  else
    n=$(cat "$fixture/$name.restarts" 2>/dev/null || echo 0)
    echo $((n + 1)) >"$fixture/$name.restarts"
    echo after >"$fixture/$name.started"
    if [ -f "$fixture/kill-stays-restarting" ]; then
      echo restarting >"$fixture/$name.state"
    else
      echo running >"$fixture/$name.state"
    fi
  fi
  exit 0
done
exit 1
STUB
chmod +x "$tmp/bin/docker" "$tmp/bin/curl" "$tmp/bin/sudo" \
  "$tmp/bin/systemctl" "$tmp/bin/uname" "$tmp/bin/jq" "$tmp/bin/kill"

fixture_reset() {
  rm -rf "$fixture"
  mkdir -p "$fixture"
  : >"$fixture/actions.log"
  echo ctt-local-sim >"$fixture/project"
  printf '%s\n' 'SPRING_PROFILES_ACTIVE=local' \
    'SPRING_DATASOURCE_URL=jdbc:postgresql://127.0.0.1:15432/ctt_server' \
    'SPRING_DATA_REDIS_PORT=16379' 'SPRING_MAIL_HOST=127.0.0.1' \
    'MANAGEMENT_PORT=8081' 'SERVER_PORT=18081' >"$fixture/ctt-app-blue.env"
  printf '%s\n' 'POSTGRES_USER=ctt' 'POSTGRES_DB=ctt_server' >"$fixture/ctt-postgres.env"
  for container in ctt-app-blue ctt-postgres ctt-redis; do
    echo running >"$fixture/$container.state"
  done
  echo 0 >"$fixture/ctt-app-blue.restarts"
  echo before >"$fixture/ctt-app-blue.started"
  echo 4242 >"$fixture/ctt-app-blue.pid"
  echo unless-stopped >"$fixture/ctt-app-blue.restart"
  echo Linux >"$fixture/engine-name"
  echo active >"$fixture/frpc.state"
  echo '{ path=/usr/bin/frpc ; argv[]=/usr/bin/frpc ; }' >"$fixture/frpc.exec"
}

fixture_app_env() {
  local datasource=$1 smtp=$2 profile=$3 redis_port=$4 app=${5:-ctt-app-blue}
  printf '%s\n' "SPRING_PROFILES_ACTIVE=$profile" \
    "SPRING_DATASOURCE_URL=$datasource" \
    "SPRING_DATA_REDIS_PORT=$redis_port" \
    "SPRING_MAIL_HOST=$smtp" 'MANAGEMENT_PORT=8081' 'SERVER_PORT=18081' \
    >"$fixture/$app.env"
}

fixture_local() {
  fixture_reset
  fixture_app_env \
    "${1:-jdbc:postgresql://127.0.0.1:15432/ctt_server}" \
    "${2:-127.0.0.1}" "${3:-local}" "${4:-16379}"
}

fixture_staging() {
  local project=$1 datasource=$2
  fixture_reset
  echo "$project" >"$fixture/project"
  fixture_app_env "$datasource" 127.0.0.1 local 26379 ctt-stg-app-blue
  printf '%s\n' 'POSTGRES_USER=ctt' 'POSTGRES_DB=ctt_server_staging' \
    >"$fixture/ctt-stg-postgres.env"
  for container in ctt-stg-app-blue ctt-stg-postgres ctt-stg-redis; do
    echo running >"$fixture/$container.state"
  done
  echo 0 >"$fixture/ctt-stg-app-blue.restarts"
  echo before >"$fixture/ctt-stg-app-blue.started"
  echo 4343 >"$fixture/ctt-stg-app-blue.pid"
  echo unless-stopped >"$fixture/ctt-stg-app-blue.restart"
}


matrix_log="$tmp/matrix.log"
: >"$matrix_log"
matrix_cases=0
stub_case() {
  local name=$1 expected=$2 rc=0 created actions
  shift 2
  matrix_cases=$((matrix_cases + 1))
  : >"$fixture/actions.log"
  find "$fixture/evidence" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | sort >"$tmp/evidence.before" || true
  last_output=$(PATH="$tmp/bin:$PATH" "$@" 2>&1) || rc=$?
  find "$fixture/evidence" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | sort >"$tmp/evidence.after" || true
  created=$(comm -13 "$tmp/evidence.before" "$tmp/evidence.after" | paste -sd, -)
  actions=$(tr '\n' ' ' <"$fixture/actions.log")
  printf '%s\texit=%s\tactions=[%s]\tevidence=[%s]\n' "$name" "$rc" "$actions" "$created" >>"$matrix_log"
  if [ "$rc" -ne "$expected" ]; then
    bad "guard: $name: expected exit $expected, got $rc"
    printf '%s\n' "$last_output" >&2
    return 1
  fi
  note "ok: guard: $name (exit $expected)"
}

assert_no_actions() {
  if [ -s "$fixture/actions.log" ]; then
    bad "guard: $1 issued a destructive command: $(tr '\n' ' ' <"$fixture/actions.log")"
  else
    note "ok: guard: $1 touched no container or unit"
  fi
}

assert_not_green() {
  if printf '%s\n' "$last_output" | grep -q 'DRILL: green'; then
    bad "$1 claimed green"
  else
    note "ok: $1 did not claim green"
  fi
}

guard_case() {
  local name=$1 expected=$2
  shift 2
  if stub_case "$name" "$expected" "$@"; then
    assert_no_actions "$name"
  elif [ -s "$fixture/actions.log" ]; then
    printf '  actions: %s\n' "$(tr '\n' ' ' <"$fixture/actions.log")" >&2
  fi
}

fixture_local
if stub_case "positive control stop-db" 0 scripts/drills/stop-db.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"; then
  if grep -qx 'docker stop ctt-postgres' "$fixture/actions.log" &&
    grep -qx 'docker start ctt-postgres' "$fixture/actions.log"; then
    note "ok: guard: positive control stop-db issued stop and start"
  else
    bad "guard: positive control stop-db did not issue stop and start"
  fi
  if printf '%s\n' "$last_output" | grep -q 'confirmed: readiness 503 OUT_OF_SERVICE'; then
    note "ok: stop-db observed 503 OUT_OF_SERVICE during the outage"
  else
    bad "stop-db did not observe 503 OUT_OF_SERVICE during the outage"
  fi
fi

fixture_local
if stub_case "positive control stop-redis" 0 scripts/drills/stop-redis.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"; then
  if grep -qx 'docker stop ctt-redis' "$fixture/actions.log" &&
    grep -qx 'docker start ctt-redis' "$fixture/actions.log"; then
    note "ok: guard: positive control stop-redis issued stop and start"
  else
    bad "guard: positive control stop-redis did not issue stop and start"
  fi
  if printf '%s\n' "$last_output" | grep -q 'confirmed: readiness 503 OUT_OF_SERVICE'; then
    note "ok: stop-redis observed 503 OUT_OF_SERVICE during the outage"
  else
    bad "stop-redis did not observe 503 OUT_OF_SERVICE during the outage"
  fi
fi

# The final verdict note must name the probe that actually failed; stdout only
# carries the RED record, so read the evidence.md the drill printed.
assert_verdict_note() {
  local name=$1 pattern=$2 dir
  dir=$(printf '%s\n' "$last_output" | sed -n 's/^evidence: //p' | tail -n 1)
  if [ -n "$dir" ] && [ -f "$dir/evidence.md" ] && grep -q -- "$pattern" "$dir/evidence.md"; then
    note "ok: $name verdict names '$pattern'"
  else
    bad "$name verdict does not name '$pattern'"
  fi
}

# Mutation tests for the verdict: `if ! wait_http; then rc=$?` kept the
# negated 0 and turned these runs green. Each case keeps one probe healthy
# during the outage, so only the preserved exit code makes it red, and the
# final RED must name the probe that actually failed.
for drill in stop-db stop-redis; do
  fixture_local
  : >"$fixture/readiness-stuck"
  if stub_case "$drill without a 503 observation is red" 4 \
    env DRILL_READINESS_DOWN_TIMEOUT=2 scripts/drills/$drill.sh \
    --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"; then
    assert_not_green "$drill without a 503"
    assert_verdict_note "$drill readiness" 'readiness never reported 503 OUT_OF_SERVICE'
  fi

  fixture_local
  : >"$fixture/liveness-stuck"
  if stub_case "$drill with a failing liveness is red" 4 \
    env DRILL_LIVENESS_DOWN_TIMEOUT=2 scripts/drills/$drill.sh \
    --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"; then
    assert_not_green "$drill with a failing liveness"
    assert_verdict_note "$drill liveness" 'liveness did not stay 200 UP'
  fi

  fixture_local
  : >"$fixture/api-stuck"
  if stub_case "$drill with a failing public endpoint is red" 4 \
    env DRILL_LIVENESS_DOWN_TIMEOUT=2 scripts/drills/$drill.sh \
    --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"; then
    assert_not_green "$drill with a failing public endpoint"
    assert_verdict_note "$drill public endpoint" 'public endpoint did not stay 200'
  fi
done

fixture_local
echo ctt-prod >"$fixture/project"
guard_case "production Compose project" 3 scripts/drills/stop-db.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"

fixture_local
echo ctt-local-other >"$fixture/ctt-postgres.project"
guard_case "containers in different projects" 3 scripts/drills/stop-db.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"

fixture_local "jdbc:postgresql://127.0.0.1:15432/ctt_server_prod" 127.0.0.1 local 16379
guard_case "production datasource" 3 scripts/drills/stop-db.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"

fixture_local "jdbc:postgresql://127.0.0.1:15432/ctt_server" 127.0.0.1 prod 16379
guard_case "production profile" 3 scripts/drills/kill-app.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"

fixture_local "jdbc:postgresql://127.0.0.1:15432/ctt_server" smtp.resend.com local 16379
guard_case "real mail provider" 3 scripts/drills/outbox-stuck.sh \
  --confirm --app-container ctt-app-blue --rows 1 --evidence "$fixture/evidence"

fixture_local "jdbc:postgresql://127.0.0.1:15432/ctt_server" 127.0.0.1 local 9999
guard_case "non-local Redis port" 3 scripts/drills/stop-redis.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"

fixture_local
cp "$fixture/ctt-app-blue.env" "$fixture/ctt-db-admin.env"
echo running >"$fixture/ctt-db-admin.state"
echo 0 >"$fixture/ctt-db-admin.restarts"
guard_case "non-allow-listed container name" 3 scripts/drills/stop-db.sh \
  --confirm --app-container ctt-db-admin --evidence "$fixture/evidence"

fixture_local
cp "$fixture/ctt-app-blue.env" "$fixture/ctt-app-green.env"
echo running >"$fixture/ctt-app-green.state"
echo 0 >"$fixture/ctt-app-green.restarts"
guard_case "two running colours need a choice" 3 scripts/drills/stop-db.sh \
  --confirm --evidence "$fixture/evidence"

fixture_local
echo exited >"$fixture/ctt-redis.state"
guard_case "stopped target container" 3 scripts/drills/stop-redis.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"

fixture_staging ctt-local-other ctt_server_staging
guard_case "staging project mismatch" 3 scripts/drills/stop-db.sh \
  --stack staging --allow-staging --confirm --app-container ctt-stg-app-blue \
  --evidence "$fixture/evidence"

fixture_staging ctt-staging ctt_server
guard_case "staging datasource is local" 3 scripts/drills/stop-db.sh \
  --stack staging --allow-staging --confirm --app-container ctt-stg-app-blue \
  --evidence "$fixture/evidence"

fixture_local
printf '%s\n' 'POSTGRES_USER=ctt' 'POSTGRES_DB=ctt_server_other' >"$fixture/ctt-postgres.env"
guard_case "database container serves the wrong database" 3 scripts/drills/outbox-stuck.sh \
  --confirm --app-container ctt-app-blue --rows 1 --evidence "$fixture/evidence"

fixture_local
guard_case "frps is refused" 3 scripts/drills/frpc-disconnect.sh \
  --confirm --allow-host-tunnel --unit frps --public-url https://example.invalid \
  --evidence "$fixture/evidence"
guard_case "frpc unit name is required" 3 scripts/drills/frpc-disconnect.sh \
  --confirm --allow-host-tunnel --unit backup --public-url https://example.invalid \
  --evidence "$fixture/evidence"
guard_case "public URL is required" 3 scripts/drills/frpc-disconnect.sh \
  --confirm --allow-host-tunnel --evidence "$fixture/evidence"
guard_case "public URL must be https" 3 scripts/drills/frpc-disconnect.sh \
  --confirm --allow-host-tunnel --public-url http://example.invalid \
  --evidence "$fixture/evidence"

fixture_local
echo '{ path=/usr/bin/frps ; argv[]=/usr/bin/frps ; }' >"$fixture/frpc.exec"
guard_case "unit that starts frps" 3 scripts/drills/frpc-disconnect.sh \
  --confirm --allow-host-tunnel --public-url https://example.invalid \
  --evidence "$fixture/evidence"

fixture_local
echo inactive >"$fixture/frpc.state"
guard_case "inactive tunnel unit" 3 scripts/drills/frpc-disconnect.sh \
  --confirm --allow-host-tunnel --public-url https://example.invalid \
  --evidence "$fixture/evidence"


# kill-app must prove the restart policy with a host-process SIGKILL, never
# with docker kill, which Docker treats as a manual stop. The kill stub
# restarts the container unless the case asks it not to.
fixture_local
if stub_case "kill-app proves the restart policy with a host SIGKILL" 0 \
  env DRILL_RESTART_OBSERVE_TIMEOUT=2 scripts/drills/kill-app.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"; then
  if grep -qx 'kill -9 4242' "$fixture/actions.log"; then
    note "ok: kill-app delivered SIGKILL to the container's host PID"
  else
    bad "kill-app did not deliver SIGKILL to the container's host PID"
  fi
  if grep -q '^docker kill' "$fixture/actions.log"; then
    bad "kill-app used docker kill, which is a manual stop and not restart-policy proof"
  else
    note "ok: kill-app never used docker kill"
  fi
  if printf '%s\n' "$last_output" | grep -q 'DRILL: green'; then
    note "ok: kill-app reported green after the restart policy acted"
  else
    bad "kill-app did not report green after the restart policy acted"
  fi
fi

fixture_local
: >"$fixture/fail-sudo"
if stub_case "kill-app blocks without a safe host SIGKILL path" 6 \
  env DRILL_RESTART_OBSERVE_TIMEOUT=2 scripts/drills/kill-app.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"; then
  assert_no_actions "blocked kill-app"
  if printf '%s\n' "$last_output" | grep -q 'DRILL: BLOCKED'; then
    note "ok: blocked kill-app reported BLOCKED"
  else
    bad "blocked kill-app did not report BLOCKED"
  fi
  assert_not_green "blocked kill-app"
fi

fixture_local
echo other-host >"$fixture/engine-name"
if stub_case "kill-app blocks when the engine is another host" 6 \
  env DRILL_RESTART_OBSERVE_TIMEOUT=2 scripts/drills/kill-app.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"; then
  assert_no_actions "remote engine without a route"
  if printf '%s\n' "$last_output" | grep -q 'is not this host'; then
    note "ok: kill-app named the engine/host mismatch"
  else
    bad "kill-app did not name the engine/host mismatch"
  fi
fi

fixture_local
echo no >"$fixture/ctt-app-blue.restart"
if stub_case "kill-app is red without a restart policy" 1 \
  env DRILL_RESTART_OBSERVE_TIMEOUT=2 scripts/drills/kill-app.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"; then
  assert_no_actions "missing restart policy"
  assert_not_green "missing restart policy"
fi

fixture_local
: >"$fixture/kill-no-restart"
echo 'exited|137|false' >"$fixture/kill-inspect"
if stub_case "host SIGKILL without a restart-policy restart is red" 1 \
  env DRILL_RESTART_OBSERVE_TIMEOUT=2 scripts/drills/kill-app.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"; then
  assert_not_green "host SIGKILL without a restart"
  if grep -qx 'docker start ctt-app-blue' "$fixture/actions.log"; then
    note "ok: kill-app started the container explicitly after the policy failed"
  else
    bad "kill-app did not recover the container after the policy failed"
  fi
  if printf '%s\n' "$last_output" | grep -q 'RestartCount did not increment'; then
    note "ok: kill-app recorded that RestartCount did not increment"
  else
    bad "kill-app did not record the missing restart"
  fi
fi

fixture_local
: >"$fixture/kill-stays-restarting"
echo 'restarting|137|false' >"$fixture/kill-inspect"
if stub_case "kill-app is red when the restarted container never settles" 5 \
  env DRILL_RESTART_OBSERVE_TIMEOUT=2 DRILL_RECOVERY_TIMEOUT=2 \
  scripts/drills/kill-app.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"; then
  assert_not_green "restarted container never settling"
  if grep -qx 'docker start ctt-app-blue' "$fixture/actions.log"; then
    bad "kill-app started the container manually after the restart policy acted"
  else
    note "ok: kill-app did not start the container manually after the restart policy acted"
  fi
  if printf '%s\n' "$last_output" | grep -q 'did not settle into running'; then
    note "ok: kill-app recorded that the restarted container never settled"
  else
    bad "kill-app did not record the unsettled restart"
  fi
fi

# The verdict still rejects OOM and a non-SIGKILL exit from the observed state.
fixture_local
echo 'running|0|true' >"$fixture/kill-inspect"
if stub_case "kill-app rejects OOMKilled" 1 scripts/drills/kill-app.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"; then
  assert_not_green "kill-app with OOMKilled=true"
fi

fixture_local
echo 'exited|143|false' >"$fixture/kill-inspect"
stub_case "kill-app rejects a non-SIGKILL exit" 1 scripts/drills/kill-app.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"

fixture_local
echo 'exited|137|false' >"$fixture/kill-inspect"
if stub_case "kill-app accepts an observed SIGKILL exit" 0 scripts/drills/kill-app.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"; then
  if printf '%s\n' "$last_output" | grep -q 'exit=137'; then
    note "ok: kill-app verdict includes the observed exit 137"
  else
    bad "kill-app verdict omitted the observed exit 137"
  fi
fi

# Loopback URL guards parse the authority; userinfo, a host suffix, a
# non-numeric port, zero or an empty port are all refused.
for bad_url in \
  'http://127.0.0.1:8080@evil.invalid/' \
  'http://127.0.0.1@evil.invalid/' \
  'http://127.0.0.1.evil.invalid/' \
  'http://localhost@evil.invalid/' \
  'http://localhost:0/' \
  'http://localhost:abc/' \
  'http://localhost:/'; do
  fixture_local
  guard_case "loopback URL rejected: $bad_url" 3 scripts/drills/frpc-disconnect.sh \
    --confirm --allow-host-tunnel --public-url https://example.invalid \
    --local-url "$bad_url" --timeout 20 --evidence "$fixture/evidence"
done

fixture_local
guard_case "prometheus URL rejects userinfo" 3 scripts/drills/frpc-disconnect.sh \
  --confirm --allow-host-tunnel --public-url https://example.invalid \
  --prometheus-url 'http://127.0.0.1:9090@evil.invalid/' --timeout 20 \
  --evidence "$fixture/evidence"
# Recovery is armed before the destructive call: a failed stop must still be
# followed by a start on the way out.
fixture_local
: >"$fixture/fail-stop"
if stub_case "failed database stop is recovered" 1 scripts/drills/stop-db.sh \
  --confirm --app-container ctt-app-blue --evidence "$fixture/evidence"; then
  if grep -qx 'docker start ctt-postgres' "$fixture/actions.log"; then
    note "ok: guard: failed stop was followed by docker start"
  else
    bad "guard: failed stop was not recovered"
  fi
fi

fixture_local
: >"$fixture/fail-systemctl-stop"
if stub_case "failed tunnel stop is recovered" 1 scripts/drills/frpc-disconnect.sh \
  --confirm --allow-host-tunnel --public-url https://example.invalid \
  --evidence "$fixture/evidence"; then
  if grep -qx 'systemctl start frpc' "$fixture/actions.log"; then
    note "ok: guard: failed tunnel stop was followed by systemctl start"
  else
    bad "guard: failed tunnel stop was not recovered"
  fi
fi

matrix_lines=$(wc -l <"$matrix_log" | tr -d ' ')
if [ "$matrix_cases" -gt 0 ] && [ "$matrix_lines" -eq "$matrix_cases" ]; then
  note "ok: guard matrix recorded $matrix_cases invocations with exit, actions and evidence"
else
  bad "guard matrix recorded $matrix_lines of $matrix_cases invocations"
fi

if [ -s "$stub_log" ]; then
  bad "an early dry-run or refusal path invoked an external command"
  sed 's/^/  /' "$stub_log" >&2
else
  note "ok: early dry-run/refusal paths invoked no external command"
fi

if [ -d "$tmp/evidence" ] && [ -n "$(find "$tmp/evidence" -mindepth 1 -print -quit)" ]; then
  bad "an early dry-run or refusal path wrote evidence"
  find "$tmp/evidence" -mindepth 1 -print >&2
else
  note "ok: early dry-run/refusal paths wrote no evidence"
fi

if [ "$fail" -eq 0 ]; then
  printf 'DRILLS: green\n'
  exit 0
fi
printf 'DRILLS: RED\n'
exit 1
