#!/usr/bin/env bash
# Assert the preflight optimizations, the staging contract and the load/drill
# gates before enabling them.
#
# The static checks pin the pieces that are easy to delete by accident. The
# fixture below proves they are wired: a throwaway repository holds the real
# scripts/preflight.sh and stub gates, so each of the four harness trees is
# changed once and the expected self-tests must run. A deleted trigger or a
# deleted gate command therefore leaves an invocation missing and turns this
# test red — the mutation cases at the end prove that.
set -euo pipefail

# `git -C` only changes directory: GIT_DIR and its companions are exported by
# git hooks for the checkout they run in, and they override it. Left in place,
# the fixture repositories below would be initialized, staged and committed
# inside the invoking worktree instead of the temporary directory.
sanitize_git_env() {
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_NAMESPACE \
    GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
}
sanitize_git_env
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

# The master denylist is the release boundary for the AI workspace: its
# skills, the generated skill graph and the lock file stay on develop.
grep -qF '\.claude/' scripts/preflight.sh ||
  fail 'the master denylist dropped .claude/'
grep -qF 'SKILL_GRAPH\.md$' scripts/preflight.sh ||
  fail 'the master denylist dropped SKILL_GRAPH.md'
grep -qF 'skills-lock\.json$' scripts/preflight.sh ||
  fail 'the master denylist dropped skills-lock.json'

# --- the staging stack contract gate --------------------------------------

grep -q '^staging_contract_changed=0$' scripts/preflight.sh ||
  fail 'the staging-stack flag is not initialised'
grep -q '^  staging_contract_changed=1$' scripts/preflight.sh ||
  fail 'the all-tree branch does not enable the staging-stack test'
grep -qF 'deploy/.*/stack\.env$|deploy/lib/load-stack\.sh$|deploy/staging/(prometheus\.yml|up\.sh)$|(deploy/.*/)?docker-compose.*\.ya?ml$|\.gitignore$|scripts/tests/staging-stack-test\.sh$' scripts/preflight.sh ||
  fail 'the staging stack classifier is missing'
grep -qF 'run "staging stack" ./scripts/tests/staging-stack-test.sh' scripts/preflight.sh ||
  fail 'the staging-stack test is not part of preflight'

# --- the collaboration notifier gate --------------------------------------

grep -q '^collab_notify_changed=0$' scripts/preflight.sh ||
  fail 'the collaboration notifier flag is not initialised'
grep -q '^  collab_notify_changed=1$' scripts/preflight.sh ||
  fail 'all-tree branch does not enable the collaboration notifier test'
grep -qF "matches '^(\.github/workflows/collab-notify\.yml$|scripts/ci/notify-collaboration\.sh$|scripts/tests/collab-notify-test\.sh$|docs/ci\.md$)'" scripts/preflight.sh ||
  fail 'the collaboration notifier classifier is missing or incomplete'
grep -qF 'run "collaboration notification" ./scripts/tests/collab-notify-test.sh' scripts/preflight.sh ||
  fail 'the collaboration notifier test is not part of preflight'

# --- the pull request contract gate ---------------------------------------

grep -q '^contract_changed=0$' scripts/preflight.sh ||
  fail 'the pull request contract flag is not initialised'
grep -q '^  contract_changed=1$' scripts/preflight.sh ||
  fail 'all-tree branch does not enable the pull request contract test'
grep -qF "matches '^(\.github/workflows/pr-contract\.yml$|scripts/check-pr-contract\.sh$|scripts/tests/check-pr-contract-test\.sh$|\.github/pull_request_template\.md$|docs/ci\.md$)'" scripts/preflight.sh ||
  fail 'the pull request contract classifier is missing or incomplete'
grep -qF 'run "pull request contract" ./scripts/tests/check-pr-contract-test.sh' scripts/preflight.sh ||
  fail 'the pull request contract test is not part of preflight'

# --- the load/drill gates -------------------------------------------------

grep -q '^gate_wiring_changed=0$' scripts/preflight.sh || fail 'gate-wiring flag is not initialised'
grep -q '^  gate_wiring_changed=1$' scripts/preflight.sh || fail 'all-tree branch does not enable the gate-wiring test'
grep -q '^load_drills_changed=0$' scripts/preflight.sh || fail 'load/drill flag is not initialised'
grep -q '^  load_drills_changed=1$' scripts/preflight.sh || fail 'all-tree branch does not enable the load/drill gates'
grep -qF "matches '^(scripts/preflight\.sh$|scripts/tests/preflight-scope-test\.sh$|\.github/workflows/ci\.yml$)'" scripts/preflight.sh ||
  fail 'the gate-wiring scope does not cover the preflight, its test and the workflow'
grep -qF "matches '^(scripts/load/|deploy/load/|scripts/drills/|deploy/drills/)' && load_drills_changed=1" scripts/preflight.sh ||
  fail 'the load/drill classifier is missing or narrower than the four trees'
grep -qF 'run "gate wiring" ./scripts/tests/preflight-scope-test.sh' scripts/preflight.sh ||
  fail 'the gate-wiring test is not part of preflight'
grep -qF 'run "load harness" ./scripts/load/tests/load-harness-test.sh' scripts/preflight.sh ||
  fail 'the load-harness self-test is not part of preflight'
grep -qF 'run "cutover under load" ./scripts/load/tests/release-under-load-test.sh' scripts/preflight.sh ||
  fail 'the cutover-under-load self-test is not part of preflight'
grep -qF 'run "fault drills" ./scripts/drills/verify.sh' scripts/preflight.sh ||
  fail 'the fault-drill self-test is not part of preflight'

# The workflow and the local gate classify the same trees; every assertion
# here has a mutation below that proves deleting the line is noticed.
check_ci() {
  ruby -ryaml - "$1" <<'RUBY'
jobs = YAML.load_file(ARGV.fetch(0)).fetch("jobs")
changes = jobs.fetch("changes")
outputs = changes.fetch("outputs")
abort("changes.outputs.load_drills is not published") unless outputs.fetch("load_drills", "").include?("steps.classify.outputs.load_drills")
abort("changes.outputs.code was removed") unless outputs.key?("code")
abort("changes.outputs.migrations was removed") unless outputs.key?("migrations")
abort("changes.outputs.collab_notify is not published") unless outputs.fetch("collab_notify", "").include?("steps.classify.outputs.collab_notify")
abort("changes.outputs.pr_contract is not published") unless outputs.fetch("pr_contract", "").include?("steps.classify.outputs.pr_contract")

classifier = changes.fetch("steps").find { |step| step["id"] == "classify" }
abort("the classifier step is missing") unless classifier
script = classifier.fetch("run").to_s
%w[scripts/load/* deploy/load/* scripts/drills/* deploy/drills/*].each do |pattern|
  abort("the classifier does not match #{pattern}") unless script.include?(pattern)
end
abort("a push does not enable the load/drill gates") unless script.include?("load_drills=true")
abort("the classifier does not publish load_drills") unless script.include?("load_drills=$load_drills")
classifier_lines = script.lines.map(&:strip)
abort("a push does not enable the collaboration notifier test") unless classifier_lines.include?('echo "collab_notify=true" >> "$GITHUB_OUTPUT"')
abort("the classifier does not publish collab_notify") unless classifier_lines.include?('echo "collab_notify=$collab_notify" >> "$GITHUB_OUTPUT"')
case_path = classifier_lines.index("scripts/tests/collab-notify-test.sh | docs/ci.md)")
abort("the classifier does not end the collaboration case with the test and docs paths") unless case_path
abort("the collaboration case does not assign collab_notify=true") unless classifier_lines[case_path + 1] == "collab_notify=true"
abort("a push does not enable the pull request contract test") unless classifier_lines.include?('echo "pr_contract=true" >> "$GITHUB_OUTPUT"')
abort("the classifier does not publish pr_contract") unless classifier_lines.include?('echo "pr_contract=$pr_contract" >> "$GITHUB_OUTPUT"')
contract_path = classifier_lines.index(".github/pull_request_template.md | docs/ci.md)")
abort("the classifier does not end the pull request contract case with the template and docs paths") unless contract_path
abort("the pull request contract case does not assign pr_contract=true") unless classifier_lines[contract_path + 1] == "pr_contract=true"

steps = jobs.fetch("quality").fetch("steps")
{
  "./scripts/load/tests/load-harness-test.sh" => "load harness",
  "./scripts/load/tests/release-under-load-test.sh" => "cutover under load",
  "./scripts/drills/verify.sh" => "fault drills",
}.each do |command, label|
  step = steps.find { |candidate| candidate["run"].to_s.strip == command }
  abort("the #{label} self-test is not a CI step") unless step
  guard = step["if"].to_s
  abort("the #{label} self-test is not scoped by the classifier") unless guard.include?("needs.changes.outputs.load_drills == 'true'")
  abort("the #{label} self-test does not require the code gate") unless guard.include?("needs.changes.outputs.code == 'true'")
end

notifier_step = steps.find { |candidate| candidate["run"].to_s.strip == "./scripts/tests/collab-notify-test.sh" }
abort("the collaboration notifier test is not a CI step") unless notifier_step
notifier_guard = notifier_step["if"].to_s
abort("the collaboration notifier test is not scoped by its classifier output") unless notifier_guard.include?("needs.changes.outputs.collab_notify == 'true'")
abort("the collaboration notifier test is hidden behind the code gate") if notifier_guard.include?("needs.changes.outputs.code")
contract_step = steps.find { |candidate| candidate["run"].to_s.strip == "./scripts/tests/check-pr-contract-test.sh" }
abort("the pull request contract test is not a CI step") unless contract_step
contract_guard = contract_step["if"].to_s
abort("the pull request contract test is not scoped by its classifier output") unless contract_guard.include?("needs.changes.outputs.pr_contract == 'true'")
abort("the pull request contract test is hidden behind the code gate") if contract_guard.include?("needs.changes.outputs.code")
checkout = steps.find { |candidate| candidate["uses"].to_s.start_with?("actions/checkout@") }
abort("the quality job has no checkout") unless checkout
abort("the checkout does not run for a notifier-only change") unless checkout["if"].to_s.include?("needs.changes.outputs.collab_notify == 'true'")
abort("the checkout does not run for a contract-only change") unless checkout["if"].to_s.include?("needs.changes.outputs.pr_contract == 'true'")
RUBY
}

check_ci .github/workflows/ci.yml || fail 'the CI wiring does not match the local gate'

# --- behavioural proof the wiring runs -----------------------------------

fixture=$(mktemp -d "${TMPDIR:-/tmp}/preflight-scope.XXXXXX")
trap 'rm -rf "$fixture"' EXIT
case_no=0

stub() {
  mkdir -p "$(dirname "$1")"
  cat >"$1" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$(basename "$0")" >>"${GATE_LOG:?}"
exit 0
STUB
  chmod +x "$1"
}

# Builds a repository whose only change is one untracked probe file, then runs
# the given preflight against it. Every gate it may call is a stub, so the log
# is the complete set of steps that ran.
probe_run() {
  local source=$1 probe=$2
  shift 2
  local repo log out
  sanitize_git_env
  case_no=$((case_no + 1))
  repo="$fixture/repo-$case_no"
  log="$fixture/invocations-$case_no"
  out="$fixture/output-$case_no"
  : >"$log"
  mkdir -p "$repo"
  git -C "$repo" init -q
  [ "$(git -C "$repo" rev-parse --absolute-git-dir)" = "$(cd "$repo" && pwd -P)/.git" ] ||
    fail "$repo is not the repository the fixture writes to"
  git -C "$repo" config user.email preflight-scope@example.invalid
  git -C "$repo" config user.name 'preflight scope test'
  git -C "$repo" config commit.gpgsign false
  mkdir -p "$repo/scripts"
  cp "$source" "$repo/scripts/preflight.sh"
  chmod +x "$repo/scripts/preflight.sh"
  stub "$repo/scripts/check-deployment-facts.sh"
  stub "$repo/scripts/tests/check-deployment-facts-test.sh"
  stub "$repo/scripts/tests/preflight-scope-test.sh"
  stub "$repo/scripts/tests/staging-stack-test.sh"
  stub "$repo/scripts/tests/collab-notify-test.sh"
  stub "$repo/scripts/tests/check-pr-contract-test.sh"
  stub "$repo/scripts/load/tests/load-harness-test.sh"
  stub "$repo/scripts/load/tests/release-under-load-test.sh"
  stub "$repo/scripts/drills/verify.sh"
  # A probe under .github/workflows also satisfies the existing boundary and
  # migration scopes; stub those so the case observes only the gate wiring.
  stub "$repo/scripts/tests/ci-workflow-boundary-test.sh"
  stub "$repo/scripts/check-migrations.sh"
  stub "$repo/scripts/tests/check-migrations-test.sh"
  stub "$repo/scripts/migration-coexistence-drill.sh"
  stub "$repo/gradlew"
  git -C "$repo" add -A
  git -C "$repo" commit -qm 'fixture base'
  mkdir -p "$(dirname "$repo/$probe")"
  if [ -e "$repo/$probe" ]; then
    # A tracked stub cannot be added as a new file; touching it is still a
    # change the classifier must see.
    printf '\n' >>"$repo/$probe"
  else
    : >"$repo/$probe"
  fi
  last_status=0
  GATE_LOG="$log" "$repo/scripts/preflight.sh" --base HEAD "$@" >"$out" 2>&1 || last_status=$?
  last_log=$log
  last_out=$out
}

both_ran() {
  grep -qx 'load-harness-test.sh' "$1" &&
    grep -qx 'release-under-load-test.sh' "$1" &&
    grep -qx 'verify.sh' "$1"
}

expect_both() {
  probe_run "$1" "$2"
  [ "$last_status" -eq 0 ] ||
    fail "$3: preflight exited $last_status: $(tail -n 3 "$last_out" | tr '\n' ' ')"
  if ! both_ran "$last_log"; then
    fail "$3: the load harness, cutover and fault-drill self-tests did not all run"
  fi
}

expect_neither() {
  probe_run "$1" "$2"
  [ "$last_status" -eq 0 ] ||
    fail "$3: preflight exited $last_status: $(tail -n 3 "$last_out" | tr '\n' ' ')"
  if grep -qx 'load-harness-test.sh' "$last_log" ||
    grep -qx 'release-under-load-test.sh' "$last_log" ||
    grep -qx 'verify.sh' "$last_log"; then
    fail "$3: a load or fault-drill self-test ran"
  fi
}

expect_both scripts/preflight.sh 'scripts/load/probe.txt' 'a scripts/load change'
expect_both scripts/preflight.sh 'deploy/load/probe.txt' 'a deploy/load change'
expect_both scripts/preflight.sh 'scripts/drills/probe.txt' 'a scripts/drills change'
expect_both scripts/preflight.sh 'deploy/drills/probe.txt' 'a deploy/drills change'
probe_run scripts/preflight.sh '.github/workflows/ci.yml'
[ "$last_status" -eq 0 ] || fail "a workflow change broke preflight: $last_status"
grep -qx 'preflight-scope-test.sh' "$last_log" ||
  fail 'a workflow change did not run the gate-wiring test'
expect_neither scripts/preflight.sh 'docs/probe.md' 'a documentation change'
expect_neither scripts/preflight.sh 'scripts/loading/probe.txt' 'a path that only shares the prefix'

# The collaboration notifier gate: each of its four files runs the offline
# test, and unrelated paths do not.
collab_ran() {
  grep -qx 'collab-notify-test.sh' "$1"
}

expect_collab() {
  probe_run "$1" "$2"
  [ "$last_status" -eq 0 ] ||
    fail "$3: preflight exited $last_status: $(tail -n 3 "$last_out" | tr '\n' ' ')"
  collab_ran "$last_log" ||
    fail "$3: the collaboration notifier test did not run"
}

expect_no_collab() {
  probe_run "$1" "$2"
  [ "$last_status" -eq 0 ] ||
    fail "$3: preflight exited $last_status: $(tail -n 3 "$last_out" | tr '\n' ' ')"
  if collab_ran "$last_log"; then
    fail "$3: the collaboration notifier test ran"
  fi
}

expect_collab scripts/preflight.sh '.github/workflows/collab-notify.yml' 'a notifier workflow change'
expect_collab scripts/preflight.sh 'scripts/ci/notify-collaboration.sh' 'a notifier script change'
expect_collab scripts/preflight.sh 'scripts/tests/collab-notify-test.sh' 'a notifier test change'
expect_collab scripts/preflight.sh 'docs/ci.md' 'a notifier documentation change'
expect_no_collab scripts/preflight.sh 'docs/probe.md' 'an unrelated documentation change'
expect_no_collab scripts/preflight.sh 'scripts/ci-other/probe.sh' 'a path that only shares the prefix'

# The pull request contract gate: each of its five files runs the checker test,
# and unrelated paths do not.
contract_ran() {
  grep -qx 'check-pr-contract-test.sh' "$1"
}

expect_contract() {
  probe_run "$1" "$2"
  [ "$last_status" -eq 0 ] ||
    fail "$3: preflight exited $last_status: $(tail -n 3 "$last_out" | tr '\n' ' ')"
  contract_ran "$last_log" ||
    fail "$3: the pull request contract test did not run"
}

expect_no_contract() {
  probe_run "$1" "$2"
  [ "$last_status" -eq 0 ] ||
    fail "$3: preflight exited $last_status: $(tail -n 3 "$last_out" | tr '\n' ' ')"
  if contract_ran "$last_log"; then
    fail "$3: the pull request contract test ran"
  fi
}

expect_contract scripts/preflight.sh '.github/workflows/pr-contract.yml' 'a contract workflow change'
expect_contract scripts/preflight.sh 'scripts/check-pr-contract.sh' 'a contract checker change'
expect_contract scripts/preflight.sh 'scripts/tests/check-pr-contract-test.sh' 'a contract test change'
expect_contract scripts/preflight.sh '.github/pull_request_template.md' 'a template change'
expect_contract scripts/preflight.sh 'docs/ci.md' 'a contract documentation change'
expect_no_contract scripts/preflight.sh 'docs/probe.md' 'an unrelated documentation change'
expect_no_contract scripts/preflight.sh 'scripts/check-pr-contract-other.sh' 'a path that only shares the prefix'

# The master denylist: the AI workspace, its generated indexes and lock file
# are develop-only. Each entry blocks a master range on its own and ordinary
# documentation still passes; the mutations below prove the block comes from
# the regex, so a removed entry leaves the positive cases red.
master_blocked() {
  probe_run "$1" "$2" --master
  [ "$last_status" -ne 0 ] ||
    fail "$3: preflight accepted the path on a master range"
  grep -Fq 'AI-only paths must not reach master' "$last_out" ||
    fail "$3: preflight failed without naming the master denylist"
  grep -Fqx -- "$2" "$last_out" ||
    fail "$3: the blocked path is not printed"
  [ ! -s "$last_log" ] ||
    fail "$3: a gate ran before the master range was rejected"
}

master_allowed() {
  probe_run "$1" "$2" --master
  [ "$last_status" -eq 0 ] ||
    fail "$3: preflight rejected a permitted master change: $(tail -n 3 "$last_out" | tr '\n' ' ')"
  grep -qx 'check-deployment-facts.sh' "$last_log" ||
    fail "$3: the permitted range did not reach the gates"
}

master_blocked scripts/preflight.sh '.claude/skills/probe.md' 'an AI workspace file'
master_blocked scripts/preflight.sh 'SKILL_GRAPH.md' 'the skill graph index'
master_blocked scripts/preflight.sh 'skills-lock.json' 'the skills lock file'
master_allowed scripts/preflight.sh 'docs/probe.md' 'a user-facing documentation change'

# A regressed entry must stop blocking, which is what turns the cases above
# into a regression test instead of a tautology.
mutated_claude="$fixture/preflight-no-claude-denylist.sh"
sed 's#|\\\.claude/##' scripts/preflight.sh >"$mutated_claude"
chmod +x "$mutated_claude"
master_allowed "$mutated_claude" '.claude/skills/probe.md' 'a deleted .claude/ denylist entry'

mutated_skill_graph="$fixture/preflight-no-skill-graph-denylist.sh"
sed 's#|SKILL_GRAPH\\\.md\$##' scripts/preflight.sh >"$mutated_skill_graph"
chmod +x "$mutated_skill_graph"
master_allowed "$mutated_skill_graph" 'SKILL_GRAPH.md' 'a deleted SKILL_GRAPH.md denylist entry'

mutated_skills_lock="$fixture/preflight-no-skills-lock-denylist.sh"
sed 's#|skills-lock\\\.json\$##' scripts/preflight.sh >"$mutated_skills_lock"
chmod +x "$mutated_skills_lock"
master_allowed "$mutated_skills_lock" 'skills-lock.json' 'a deleted skills-lock.json denylist entry'

# The staging contract gate: the trigger and the gate are wired for every path
# the stack contract covers, and silent for the paths it does not.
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

mutated_staging_trigger="$fixture/preflight-no-staging-trigger.sh"
sed 's/staging_contract_changed=1/staging_contract_changed=0/' scripts/preflight.sh >"$mutated_staging_trigger"
chmod +x "$mutated_staging_trigger"
expect_no_staging "$mutated_staging_trigger" 'deploy/staging/stack.env' 'a deleted staging trigger'

mutated_staging_gate="$fixture/preflight-no-staging-gate.sh"
sed 's#run "staging stack" ./scripts/tests/staging-stack-test.sh#: #' scripts/preflight.sh >"$mutated_staging_gate"
chmod +x "$mutated_staging_gate"
expect_no_staging "$mutated_staging_gate" 'deploy/staging/stack.env' 'a deleted staging gate'

mutated_collab_trigger="$fixture/preflight-no-collab-trigger.sh"
sed 's/collab_notify_changed=1/collab_notify_changed=0/' scripts/preflight.sh >"$mutated_collab_trigger"
chmod +x "$mutated_collab_trigger"
expect_no_collab "$mutated_collab_trigger" 'scripts/ci/notify-collaboration.sh' 'a deleted notifier trigger'

mutated_collab_gate="$fixture/preflight-no-collab-gate.sh"
sed 's#run "collaboration notification" ./scripts/tests/collab-notify-test.sh#: #' scripts/preflight.sh >"$mutated_collab_gate"
chmod +x "$mutated_collab_gate"
expect_no_collab "$mutated_collab_gate" 'scripts/tests/collab-notify-test.sh' 'a deleted notifier gate'

mutated_contract_trigger="$fixture/preflight-no-contract-trigger.sh"
sed 's/contract_changed=1/contract_changed=0/' scripts/preflight.sh >"$mutated_contract_trigger"
chmod +x "$mutated_contract_trigger"
expect_no_contract "$mutated_contract_trigger" 'scripts/check-pr-contract.sh' 'a deleted contract trigger'

mutated_contract_gate="$fixture/preflight-no-contract-gate.sh"
sed 's#run "pull request contract" ./scripts/tests/check-pr-contract-test.sh#: #' scripts/preflight.sh >"$mutated_contract_gate"
chmod +x "$mutated_contract_gate"
expect_no_contract "$mutated_contract_gate" 'scripts/check-pr-contract.sh' 'a deleted contract gate'

# The positive cases above are what turns red when a trigger or a gate is
# removed. This run records that the mutation really disables the gate, so the
# case cannot pass because the probe itself stopped matching.
mutated_trigger="$fixture/preflight-no-trigger.sh"
grep -v 'load_drills_changed=1' scripts/preflight.sh >"$mutated_trigger"
chmod +x "$mutated_trigger"
expect_neither "$mutated_trigger" 'scripts/load/probe.txt' 'a deleted load/drill trigger'

mutated_gate="$fixture/preflight-no-drills.sh"
grep -v 'run "fault drills"' scripts/preflight.sh >"$mutated_gate"
chmod +x "$mutated_gate"
probe_run "$mutated_gate" 'scripts/drills/probe.txt'
[ "$last_status" -eq 0 ] || fail "a deleted fault-drill command broke preflight: $last_status"
if grep -qx 'verify.sh' "$last_log"; then
  fail 'a deleted fault-drill command still ran the fault drills'
fi
grep -qx 'load-harness-test.sh' "$last_log" ||
  fail 'deleting the fault-drill command also stopped the load harness'
grep -qx 'release-under-load-test.sh' "$last_log" ||
  fail 'deleting the fault-drill command also stopped the cutover test'

mutated_cutover="$fixture/preflight-no-cutover.sh"
grep -v 'run "cutover under load"' scripts/preflight.sh >"$mutated_cutover"
chmod +x "$mutated_cutover"
probe_run "$mutated_cutover" 'scripts/load/probe.txt'
[ "$last_status" -eq 0 ] || fail "a deleted cutover command broke preflight: $last_status"
if grep -qx 'release-under-load-test.sh' "$last_log"; then
  fail 'a deleted cutover command still ran the cutover test'
fi
grep -qx 'load-harness-test.sh' "$last_log" ||
  fail 'deleting the cutover command also stopped the load harness'

# The CI mutations: the same checker must reject a workflow that lost the
# output or the step, or it would pass on a tree where CI runs nothing.
mutated_ci="$fixture/ci-no-output.yml"
grep -vF 'load_drills: ${{ steps.classify.outputs.load_drills }}' .github/workflows/ci.yml >"$mutated_ci"
if check_ci "$mutated_ci" 2>/dev/null; then
  fail 'a deleted CI output still passed the wiring check'
fi

mutated_step="$fixture/ci-no-drills-step.yml"
grep -vF 'run: ./scripts/drills/verify.sh' .github/workflows/ci.yml >"$mutated_step"
if check_ci "$mutated_step" 2>/dev/null; then
  fail 'a deleted CI gate step still passed the wiring check'
fi

mutated_cutover_step="$fixture/ci-no-cutover-step.yml"
grep -vF 'run: ./scripts/load/tests/release-under-load-test.sh' .github/workflows/ci.yml >"$mutated_cutover_step"
if check_ci "$mutated_cutover_step" 2>/dev/null; then
  fail 'a deleted cutover CI step still passed the wiring check'
fi

mutated_collab_output="$fixture/ci-no-collab-output.yml"
grep -vF 'collab_notify: ${{ steps.classify.outputs.collab_notify }}' .github/workflows/ci.yml >"$mutated_collab_output"
if check_ci "$mutated_collab_output" 2>/dev/null; then
  fail 'a deleted collaboration output still passed the wiring check'
fi

mutated_collab_step="$fixture/ci-no-collab-step.yml"
grep -vF 'run: ./scripts/tests/collab-notify-test.sh' .github/workflows/ci.yml >"$mutated_collab_step"
if check_ci "$mutated_collab_step" 2>/dev/null; then
  fail 'a deleted collaboration CI step still passed the wiring check'
fi

mutated_collab_push="$fixture/ci-no-collab-push.yml"
grep -vF 'echo "collab_notify=true" >> "$GITHUB_OUTPUT"' .github/workflows/ci.yml >"$mutated_collab_push"
if check_ci "$mutated_collab_push" 2>/dev/null; then
  fail 'a deleted push enablement still passed the wiring check'
fi

mutated_collab_assignment="$fixture/ci-no-collab-assignment.yml"
sed '/^[[:space:]]*collab_notify=true$/d' .github/workflows/ci.yml >"$mutated_collab_assignment"
if check_ci "$mutated_collab_assignment" 2>/dev/null; then
  fail 'a deleted case assignment still passed the wiring check'
fi

mutated_collab_docs="$fixture/ci-no-collab-docs.yml"
sed 's#scripts/tests/collab-notify-test.sh | docs/ci.md)#scripts/tests/collab-notify-test.sh)#' .github/workflows/ci.yml >"$mutated_collab_docs"
if check_ci "$mutated_collab_docs" 2>/dev/null; then
  fail 'a deleted docs/ci.md case path still passed the wiring check'
fi

mutated_contract_output="$fixture/ci-no-contract-output.yml"
grep -vF 'pr_contract: ${{ steps.classify.outputs.pr_contract }}' .github/workflows/ci.yml >"$mutated_contract_output"
if check_ci "$mutated_contract_output" 2>/dev/null; then
  fail 'a deleted pull request contract output still passed the wiring check'
fi

mutated_contract_step="$fixture/ci-no-contract-step.yml"
grep -vF 'run: ./scripts/tests/check-pr-contract-test.sh' .github/workflows/ci.yml >"$mutated_contract_step"
if check_ci "$mutated_contract_step" 2>/dev/null; then
  fail 'a deleted pull request contract step still passed the wiring check'
fi

mutated_contract_push="$fixture/ci-no-contract-push.yml"
grep -vF 'echo "pr_contract=true" >> "$GITHUB_OUTPUT"' .github/workflows/ci.yml >"$mutated_contract_push"
if check_ci "$mutated_contract_push" 2>/dev/null; then
  fail 'a deleted pull request contract push enablement still passed the wiring check'
fi

mutated_contract_assignment="$fixture/ci-no-contract-assignment.yml"
sed '/^[[:space:]]*pr_contract=true$/d' .github/workflows/ci.yml >"$mutated_contract_assignment"
if check_ci "$mutated_contract_assignment" 2>/dev/null; then
  fail 'a deleted pull request contract case assignment still passed the wiring check'
fi

# A git hook exports its repository's environment for the checkout it judges.
# `git -C` does not undo that, so the sanitizer must: with every variable that
# can redirect git at this worktree set, a probe still has to leave it intact.
invoking_git_dir=$(git rev-parse --absolute-git-dir)
invoking_common_dir=$(git rev-parse --git-common-dir)
head_before=$(git rev-parse HEAD)
status_before=$(git status --porcelain)
export GIT_DIR="$invoking_git_dir" \
  GIT_WORK_TREE="$PWD" \
  GIT_INDEX_FILE="$invoking_git_dir/index" \
  GIT_COMMON_DIR="$invoking_common_dir" \
  GIT_NAMESPACE=scope-regression \
  GIT_OBJECT_DIRECTORY="$invoking_common_dir/objects" \
  GIT_ALTERNATE_OBJECT_DIRECTORIES="$invoking_common_dir/objects"
expect_both scripts/preflight.sh 'scripts/load/probe.txt' 'an exported repository environment'
sanitize_git_env
[ "$(git rev-parse HEAD)" = "$head_before" ] ||
  fail 'the fixture committed into the invoking worktree'
[ "$(git status --porcelain)" = "$status_before" ] ||
  fail 'the fixture changed the invoking worktree'

printf 'preflight-scope: PASS\n'
