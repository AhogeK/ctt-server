#!/usr/bin/env bash
# Assert the preflight optimizations are present before enabling them.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

fail() { printf 'preflight-scope: FAIL %s\n' "$1" >&2; exit 1; }

grep -q 'appVersion' scripts/preflight.sh || fail 'no appVersion-only change detection'
grep -q 'run_parallel' scripts/preflight.sh || fail 'no parallel runner'
grep -q 'wait_parallel' scripts/preflight.sh || fail 'no parallel result aggregation'
grep -q -- '--base' scripts/preflight.sh || fail 'no explicit --base support'
grep -q 'base_arg' scripts/preflight.sh || fail '--base value is not validated or used'
grep -q 'PREFLIGHT: green' scripts/preflight.sh || fail 'green contract removed'
grep -q '^migrations_changed=0$' scripts/preflight.sh || fail 'migrations flag is not initialised'
grep -q '^  migrations_changed=1$' scripts/preflight.sh || fail 'all-tree branch does not enable the migration gate'
grep -q '^  resolve_changed=1$' scripts/preflight.sh || fail 'all-tree branch does not enable the cold resolve gate'
if grep -q 'prom/prometheus:latest' scripts/preflight.sh; then
  fail 'promtool gate uses an unpinned image'
fi
# --- the staging stack contract gate --------------------------------------

grep -q '^staging_contract_changed=0$' scripts/preflight.sh ||
  fail 'the staging-stack flag is not initialised'
grep -q '^  staging_contract_changed=1$' scripts/preflight.sh ||
  fail 'the all-tree branch does not enable the staging-stack test'
grep -qF 'deploy/.*/stack\.env$|deploy/lib/load-stack\.sh$|deploy/staging/(prometheus\.yml|up\.sh)$|(deploy/.*/)?docker-compose.*\.ya?ml$|\.gitignore$|scripts/tests/staging-stack-test\.sh$' scripts/preflight.sh ||
  fail 'the staging stack classifier is missing'
grep -qF 'run "staging stack" ./scripts/tests/staging-stack-test.sh' scripts/preflight.sh ||
  fail 'the staging-stack test is not part of preflight'

# The fixture proves the trigger and the gate are wired, not just present: a
# throwaway repository holds the real scripts/preflight.sh and stub gates, and
# each case changes one path whose value the staging contract covers.
fixture=$(mktemp -d "${TMPDIR:-/tmp}/preflight-scope.XXXXXX")
trap 'rm -rf "$fixture"' EXIT

stub() {
  mkdir -p "$(dirname "$1")"
  cat >"$1" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$(basename "$0")" >>"${GATE_LOG:?}"
exit 0
STUB
  chmod +x "$1"
}

probe_run() {
  local source=$1 probe=$2 repo log out
  repo="$fixture/repo"
  log="$fixture/invocations"
  out="$fixture/output"
  : >"$log"
  rm -rf "$repo"
  mkdir -p "$repo"
  git -C "$repo" init -q
  git -C "$repo" config user.email preflight-scope@example.invalid
  git -C "$repo" config user.name 'preflight scope test'
  git -C "$repo" config commit.gpgsign false
  mkdir -p "$repo/scripts/tests"
  cp "$source" "$repo/scripts/preflight.sh"
  chmod +x "$repo/scripts/preflight.sh"
  stub "$repo/scripts/check-deployment-facts.sh"
  stub "$repo/scripts/tests/check-deployment-facts-test.sh"
  stub "$repo/scripts/tests/staging-stack-test.sh"
  stub "$repo/gradlew"
  git -C "$repo" add -A
  git -C "$repo" commit -qm 'fixture base'
  mkdir -p "$(dirname "$repo/$probe")"
  : >"$repo/$probe"
  last_status=0
  GATE_LOG="$log" "$repo/scripts/preflight.sh" --base HEAD >"$out" 2>&1 || last_status=$?
  last_log=$log
  last_out=$out
}

expect_staging() {
  probe_run "$1" "$2"
  [ "$last_status" -eq 0 ] ||
    fail "$3: preflight exited $last_status: $(tail -n 3 "$last_out" | tr '\n' ' ')"
  grep -qx 'staging-stack-test.sh' "$last_log" ||
    fail "$3: the staging-stack test did not run"
}

expect_no_staging() {
  probe_run "$1" "$2"
  [ "$last_status" -eq 0 ] ||
    fail "$3: preflight exited $last_status: $(tail -n 3 "$last_out" | tr '\n' ' ')"
  if grep -qx 'staging-stack-test.sh' "$last_log"; then
    fail "$3: the staging-stack test ran"
  fi
}

expect_staging scripts/preflight.sh 'deploy/staging/stack.env' 'a staging stack change'
expect_staging scripts/preflight.sh 'deploy/prod/stack.env' 'a production stack change'
expect_staging scripts/preflight.sh 'deploy/lib/load-stack.sh' 'a loader change'
expect_staging scripts/preflight.sh 'docker-compose.local.yaml' 'a local Compose change'
expect_staging scripts/preflight.sh 'deploy/staging/docker-compose.staging.yaml' 'a staging Compose change'
expect_staging scripts/preflight.sh 'deploy/staging/prometheus.yml' 'a staging Prometheus change'
expect_staging scripts/preflight.sh 'deploy/staging/up.sh' 'a staging release entry point change'
expect_staging scripts/preflight.sh '.gitignore' 'the secret ignore list'
expect_no_staging scripts/preflight.sh 'docs/probe.md' 'a documentation change'
expect_no_staging scripts/preflight.sh 'deploy/staging-other/probe.txt' 'a path that only shares the prefix'

# The positive cases above turn red when the trigger or the gate disappears;
# these runs prove the mutation really disables the gate, so a case cannot pass
# because the probe itself stopped matching.
mutated_trigger="$fixture/preflight-no-staging-trigger.sh"
sed 's/staging_contract_changed=1/staging_contract_changed=0/' scripts/preflight.sh >"$mutated_trigger"
chmod +x "$mutated_trigger"
expect_no_staging "$mutated_trigger" 'deploy/staging/stack.env' 'a deleted staging trigger'

mutated_gate="$fixture/preflight-no-staging-gate.sh"
sed 's#run "staging stack" ./scripts/tests/staging-stack-test.sh#: #' scripts/preflight.sh >"$mutated_gate"
chmod +x "$mutated_gate"
expect_no_staging "$mutated_gate" 'deploy/staging/stack.env' 'a deleted staging gate'

printf 'preflight-scope: PASS\n'
