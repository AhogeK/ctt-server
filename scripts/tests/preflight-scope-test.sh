#!/usr/bin/env bash
# Assert the preflight optimizations are present before enabling them.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

fail() { printf 'preflight-scope: FAIL %s\n' "$1" >&2; exit 1; }

grep -q 'appVersion' scripts/preflight.sh || fail 'no appVersion-only change detection'
grep -q 'run_parallel' scripts/preflight.sh || fail 'no parallel runner'
grep -q 'wait_parallel' scripts/preflight.sh || fail 'no parallel result aggregation'
grep -q 'PREFLIGHT: green' scripts/preflight.sh || fail 'green contract removed'

printf 'preflight-scope: PASS\n'
