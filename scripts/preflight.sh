#!/usr/bin/env bash
#
# Runs locally what CI runs, before the change leaves the machine.
#
# Red pull requests that were avoidable: a formatting violation, an image build
# whose context lacked a file, a checksum set that only a warm Gradle home hid,
# and a dependency range that needs every repository to answer. All four fail on
# the machine that wrote them; CI is the backstop for the change, not the first
# reader of it.
#
# Scope follows the change, so a documentation commit does not wait minutes:
#   always           spotlessCheck — cheapest gate, most common red
#   always           deployment-facts scan + behavior test — fast privacy gate
#                    before any push/PR, with no matched values in output
#   code changed     ./gradlew build — tests, coverage thresholds, check
#   migration        ./scripts/check-migrations.sh, then the two-version drill
#                    — a migration the running version cannot survive fails
#                    here, against the released branch, not during a cutover
#   resolution       ./gradlew bootJar with an empty GRADLE_USER_HOME — proves
#                    the change resolves from nothing, which is what a runner
#                    does; a warm home hides missing checksums and metadata.
#                    Only the Gradle distribution is shared: fetching it again
#                    would test the network, not the change, and its failures
#                    were the ones that blocked a push for no reason.
#   build inputs     docker build — Dockerfile, context, Gradle wiring
#   stack contract   ./scripts/tests/staging-stack-test.sh — deterministic
#                    check that staging, local and production keep disjoint
#                    ports, projects, databases and secret paths
#   load/drills      ./scripts/load/tests/load-harness-test.sh,
#                    ./scripts/load/tests/release-under-load-test.sh and
#                    ./scripts/drills/verify.sh — deterministic self-tests: no
#                    k6, no Docker, no host mutation
#   gate wiring      ./scripts/tests/preflight-scope-test.sh — this classifier
#                    and the one in CI answer the same question, and the test
#                    fails when either loses a trigger
#   --tree           run every step regardless of what the range touches
#   --base <ref>     compare against this ref instead of origin/develop;
#                    master-sync branches should use --base origin/master
#   --master         also: the range must carry no AI-only paths
#
# Usage: scripts/preflight.sh [--tree] [--master] [--base <ref>]
# Prints PREFLIGHT: green | PREFLIGHT: RED; exits non-zero on red.
set -uo pipefail

cd "$(dirname "$0")/.."
root=$(git rev-parse --show-toplevel)
cd "$root"
./scripts/check-worktree.sh

# Where the warm build keeps its caches; the cold step borrows only its Gradle
# distribution from here.
warm_home="${GRADLE_USER_HOME:-$HOME/.gradle}"
# pin the gate image: an unpinned scanner changes under the repository without
# a reviewed change, which is the same failure mode CI avoids with its pins.
promtool_image="prom/prometheus@sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c"

all_tree=0
master=0
base_arg=
while [ $# -gt 0 ]; do
  case "$1" in
    --tree) all_tree=1; shift ;;
    --master) master=1; shift ;;
    --base)
      [ $# -ge 2 ] || { echo 'missing --base value' >&2; exit 2; }
      base_arg=$2; shift 2 ;;
    --base=*)
      base_arg=${1#*=}; shift ;;
    -h | --help)
      sed -n '3,39p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [ -n "$base_arg" ]; then
  git rev-parse --verify --quiet "$base_arg^{commit}" >/dev/null || {
    echo "unknown base ref: $base_arg" >&2
    exit 2
  }
  base=$base_arg
elif git rev-parse --verify --quiet origin/develop >/dev/null; then
  base=origin/develop
else
  base=origin/master
fi

changed=$(
  {
    git diff --name-only "$base"...HEAD
    git diff --name-only
    git diff --cached --name-only
    git ls-files --others --exclude-standard
  } | sort -u
)

# A patch version bump changes a line inside gradle/, but neither dependency
# resolution nor the image's dependency layer depends on that string. Compare
# the catalog with appVersion removed so the expensive gates stay quiet for a
# release-only bump.
app_version_only_change() {
  local old current
  old=$(git show "$base:gradle/libs.versions.toml" 2>/dev/null | grep -v '^appVersion' || true)
  current=$(grep -v '^appVersion' gradle/libs.versions.toml 2>/dev/null || true)
  [ "$old" = "$current" ]
}

if [ "$all_tree" -eq 0 ] && printf '%s\n' "$changed" | grep -qx 'gradle/libs.versions.toml' && app_version_only_change; then
  changed=$(printf '%s\n' "$changed" | grep -v '^gradle/libs.versions.toml$' || true)
fi

matches() {
  printf '%s\n' "$changed" | grep -Eq "$1"
}

code_changed=0
resolve_changed=0
build_changed=0
boundary_changed=0
migrations_changed=0
backup_changed=0
staging_contract_changed=0
collab_notify_changed=0
contract_changed=0
gate_wiring_changed=0
load_drills_changed=0
if [ "$all_tree" -eq 1 ]; then
  code_changed=1
  resolve_changed=1
  build_changed=1
  migrations_changed=1
  backup_changed=1
  staging_contract_changed=1
  collab_notify_changed=1
  contract_changed=1
  gate_wiring_changed=1
  load_drills_changed=1
else
  # Anything the compiler, the formatter or the test suite reads.
  matches '^(src/|gradle/|gradle\.properties$|build\.gradle\.kts$|settings\.gradle\.kts$)' && code_changed=1
  # Anything that decides which artifacts are fetched, from where, and whether
  # their bytes are the ones we signed off on.
  matches '^(gradle/|gradle\.properties$|build\.gradle\.kts$|settings\.gradle\.kts$)' && resolve_changed=1
  # Anything the image build copies or executes. `gradle-retry.sh` is in the
  # build stage, so a change to it changes the image.
  matches '^(src/|gradle/|gradle\.properties$|build\.gradle\.kts$|settings\.gradle\.kts$|Dockerfile$|\.dockerignore$|\.github/scripts/gradle-retry\.sh$)' &&
    build_changed=1
  # A migration is the change a running version cannot ignore: the static gate
  # compares it against the released branch even when only SQL moved. Editing
  # either gate script, the wiring that calls them, or the workflow is the same
  # risk with the sign flipped — the thing that answers the question changed —
  # so the drill runs for those too.
  matches '^(src/main/resources/db/migration/|scripts/check-migrations\.sh$|scripts/migration-coexistence-drill\.sh$|scripts/tests/check-migrations-test\.sh$|scripts/preflight\.sh$|\.github/workflows/ci\.yml$)' &&
    migrations_changed=1
  # CI/Jenkins boundaries: the workflow trigger and the deploy ref are part of
  # the release contract, so a change to either must pass the same assertions.
  matches '^(\.github/workflows/ci\.yml$|Jenkinsfile$|scripts/tests/ci-workflow-boundary-test\.sh$)' && boundary_changed=1
  # Operational scripts fail on the host, not in a Java test: backup guards and
  # the tmux-based sudo bridge both need their shell behaviour tested.
  matches '^(deploy/backup/|deploy/observability/docker-compose\.yaml$|deploy/secrets/pgbackrest-cipher\.sh$|scripts/lib/(pgbackrest|pg-dump-offsite)\.sh$|scripts/remote-sudo\.sh$|scripts/tests/(pgbackrest|pg-dump-offsite|remote-sudo|restore-drill)-test\.sh$|deploy/observability/prometheus/rules/(alerts\.yml|tests/alerts_test\.yml)$)' &&
    backup_changed=1
  # The staging stack runs beside the local stack on one host. A port, project,
  # database, scrape target or secret path that drifts breaks a rehearsal rather
  # than a test, so every stack file, the staging Prometheus config and release
  # entry point, the ignore list secrets render through and any Compose change
  # run the static contract.
  matches '^(deploy/.*/stack\.env$|deploy/lib/load-stack\.sh$|deploy/staging/(prometheus\.yml|up\.sh)$|(deploy/.*/)?docker-compose.*\.ya?ml$|\.gitignore$|scripts/tests/staging-stack-test\.sh$)' &&
    staging_contract_changed=1
  # The collaboration notifier reads only the event payload, but its workflow,
  # script, test and documentation are one contract; a change to any of them
  # runs the offline test that pins it.
  matches '^(\.github/workflows/collab-notify\.yml$|scripts/ci/notify-collaboration\.sh$|scripts/tests/collab-notify-test\.sh$|docs/ci\.md$)' &&
    collab_notify_changed=1
  # The pull request contract reads only event data, but its workflow, checker,
  # test, template and documentation are one contract; editing any of them runs
  # the offline cases that pin it.
  matches '^(\.github/workflows/pr-contract\.yml$|scripts/check-pr-contract\.sh$|scripts/tests/check-pr-contract-test\.sh$|\.github/pull_request_template\.md$|docs/ci\.md$)' &&
    contract_changed=1
  # The scope test is the gate that checks the gates: it reads this script and
  # the workflow, so editing either — or the test itself — has to run it.
  matches '^(scripts/preflight\.sh$|scripts/tests/preflight-scope-test\.sh$|\.github/workflows/ci\.yml$)' &&
    gate_wiring_changed=1
  # The load scenarios and the fault drills need k6, a live stack or Docker;
  # their self-tests need none of that. A change to either tree can break one,
  # so both self-tests run for any of the four trees.
  matches '^(scripts/load/|deploy/load/|scripts/drills/|deploy/drills/)' && load_drills_changed=1
fi

step=""
run() {
  step=$1
  shift
  echo ""
  echo "== $step"
  if ! "$@"; then
    echo ""
    echo "PREFLIGHT: RED ($step)" >&2
    exit 1
  fi
}

pids=()
names=()

run_parallel() {
  local name=$1
  shift
  echo ""
  echo "== $name (parallel)"
  "$@" &
  pids+=("$!")
  names+=("$name")
}

wait_parallel() {
  local i failed=0
  for i in "${!pids[@]}"; do
    if ! wait "${pids[$i]}"; then
      echo ""
      echo "PREFLIGHT: RED (${names[$i]})" >&2
      failed=1
    fi
  done
  return "$failed"
}

# A branch bound for master may carry code and user-facing documentation, and
# nothing else: the AI workspace, its generated indexes and the develop-only
# plans must not ship.
if [ "$master" -eq 1 ]; then
  blocked=$(printf '%s\n' "$changed" | grep -E '^(memory-bank/|\.plans/|\.agents/|\.claude/|dev-docs/|docs/plans/|AGENTS\.md$|SKILL_GRAPH\.md$|skills-lock\.json$)' || true)
  if [ -n "$blocked" ]; then
    echo "AI-only paths must not reach master:" >&2
    printf '%s\n' "$blocked" >&2
    echo ""
    echo "PREFLIGHT: RED (master range)" >&2
    exit 1
  fi
  echo "checked: the range carries no AI-only paths"
fi

run "deployment facts" ./scripts/check-deployment-facts.sh --base "$base"
run "deployment facts test" ./scripts/tests/check-deployment-facts-test.sh
if [ "$staging_contract_changed" -eq 1 ]; then
  run "staging stack" ./scripts/tests/staging-stack-test.sh
else
  echo ""
  echo "== staging stack: skipped, the range touches no stack or Compose contract"
fi
run "format" ./gradlew -q spotlessCheck
if [ "$collab_notify_changed" -eq 1 ]; then
  run "collaboration notification" ./scripts/tests/collab-notify-test.sh
else
  echo ""
  echo "== collaboration notification: skipped, the range touches no notifier file"
fi
if [ "$contract_changed" -eq 1 ]; then
  run "pull request contract" ./scripts/tests/check-pr-contract-test.sh
else
  echo ""
  echo "== pull request contract: skipped, the range touches no contract file"
fi
if [ "$boundary_changed" -eq 1 ]; then
  run "ci boundary" ./scripts/tests/ci-workflow-boundary-test.sh
else
  echo ""
  echo "== ci boundary: skipped, the range touches no CI/Jenkins boundary"
fi
if [ "$gate_wiring_changed" -eq 1 ]; then
  run "gate wiring" ./scripts/tests/preflight-scope-test.sh
else
  echo ""
  echo "== gate wiring: skipped, the range touches no gate wiring"
fi
if [ "$load_drills_changed" -eq 1 ]; then
  run "load harness" ./scripts/load/tests/load-harness-test.sh
  run "cutover under load" ./scripts/load/tests/release-under-load-test.sh
  run "fault drills" ./scripts/drills/verify.sh
else
  echo ""
  echo "== load harness, cutover under load and fault drills: skipped, the range touches no load or drill tree"
fi
if [ "$migrations_changed" -eq 1 ]; then
  run_parallel "migrations" ./scripts/check-migrations.sh
  run_parallel "migration gate test" ./scripts/tests/check-migrations-test.sh
  run_parallel "migration drill" ./scripts/migration-coexistence-drill.sh
else
  echo ""
  echo "== migrations: skipped, the range touches no migration"
fi
if [ "$backup_changed" -eq 1 ]; then
  run "pgbackrest scripts" ./scripts/tests/pgbackrest-test.sh
  run "pg-dump-offsite scripts" ./scripts/tests/pg-dump-offsite-test.sh
  run "remote sudo" ./scripts/tests/remote-sudo-test.sh
  run "restore drill" ./scripts/tests/restore-drill-test.sh
  run "promtool rules" docker run --rm --entrypoint promtool \
    -v "$PWD/deploy/observability/prometheus:/etc/prometheus:ro" \
    "$promtool_image" check rules /etc/prometheus/rules/alerts.yml
  run "promtool rule tests" docker run --rm --entrypoint promtool \
    -v "$PWD/deploy/observability/prometheus:/etc/prometheus:ro" \
    "$promtool_image" test rules /etc/prometheus/rules/tests/alerts_test.yml
else
  echo ""
  echo "== pgbackrest: skipped, the range touches no backup code or rules"
fi

if [ "$code_changed" -eq 1 ]; then
  run_parallel "build and test" ./gradlew build
else
  echo ""
  echo "== build and test: skipped, no code in the range"
fi

cold_resolve() {
  local home status
  home=$(mktemp -d "${TMPDIR:-/tmp}/preflight-gradle.XXXXXX")
  # Every other part of the home stays empty, which is the whole point; the
  # distribution is the same bytes the warm build already runs, so reusing it
  # keeps a download out of a step that is about resolution.
  if [ -d "$warm_home/wrapper" ]; then
    ln -s "$warm_home/wrapper" "$home/wrapper"
  fi
  # Resolution fails on a 429 or a reset as readily as on a real defect; the
  # retry script separates the two, so the gate does not cry wolf.
  if GRADLE_USER_HOME="$home" GRADLE_RETRY_LOG="$home/resolve.log" \
      .github/scripts/gradle-retry.sh bootJar -x test --no-daemon -q; then
    status=0
  else
    status=$?
  fi
  rm -rf "$home"
  return "$status"
}

image_build() {
  local status
  # The container build resolves from the same mirror gradle.properties names;
  # a machine whose network cannot reach it can point both at another copy.
  # The array is expanded behind `+` because bash 3.2 treats an empty one as
  # unset, and macOS still ships that version.
  local build_args=()
  if [ -n "${ORG_GRADLE_PROJECT_artifactMirrorUrl:-}" ]; then
    build_args+=(--build-arg "ARTIFACT_MIRROR_URL=$ORG_GRADLE_PROJECT_artifactMirrorUrl")
  fi
  if docker build --quiet ${build_args[@]+"${build_args[@]}"} -t ctt-preflight:local .; then
    status=0
  else
    status=$?
  fi
  # The image is a means to an end; leaving it behind would be a leak of its own.
  docker image rm -f ctt-preflight:local >/dev/null 2>&1 || true
  return "$status"
}

if [ "$resolve_changed" -eq 1 ]; then
  run_parallel "cold resolve" cold_resolve
else
  echo ""
  echo "== cold resolve: skipped, no resolution wiring in the range"
fi

if [ "$build_changed" -eq 1 ]; then
  run_parallel "image build" image_build
else
  echo ""
  echo "== image build: skipped, no build inputs in the range"
fi

if ! wait_parallel; then
  exit 1
fi

echo ""
echo "PREFLIGHT: green"
