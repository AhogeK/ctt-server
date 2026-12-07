#!/usr/bin/env bash
# Wait for every check on one pull request with a hard deadline.
#
# `gh run watch <run-id>` can keep waiting after GitHub already reports the run
# completed; on 2026-12-07 a green PR was left waiting 20 minutes by that bare
# watcher. Watch the pull request checks instead, bound the wait, and verify the
# terminal states from the API before printing a verdict.
#
# Usage: wait-for-pr.sh <pr-number> [deadline-seconds]
set -euo pipefail

pr=${1:?usage: wait-for-pr.sh <pr-number> [deadline-seconds]}
deadline=${2:-900}

if command -v timeout >/dev/null 2>&1; then
  timer=timeout
elif command -v gtimeout >/dev/null 2>&1; then
  timer=gtimeout
else
  echo "wait-for-pr: neither timeout nor gtimeout is available" >&2
  exit 2
fi

set +e
"$timer" "$deadline" gh pr checks "$pr" --watch --fail-fast --interval 10 >/dev/null
watched=$?
set -e

if [ "$watched" -eq 124 ]; then
  echo "VERDICT: RED (PR $pr watch deadline ${deadline}s; read the API conclusion before treating CI as slow)"
  exit 3
fi
if [ "$watched" -ne 0 ]; then
  echo "VERDICT: RED (PR $pr checks failed or watch errored, exit $watched)"
  exit 1
fi

states=$(gh pr checks "$pr" --json state --jq '[.[].state] | join(",")')
bad=$(gh pr checks "$pr" --json state --jq '[.[] | select(.state != "SUCCESS" and .state != "SKIPPED")] | length')
if [ "$bad" -eq 0 ]; then
  echo "PR $pr checks: $states"
  echo "VERDICT: green"
  exit 0
fi

echo "PR $pr checks: $states"
echo "VERDICT: RED ($bad non-success check(s))"
exit 1
