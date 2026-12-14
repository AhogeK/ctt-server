#!/usr/bin/env bash
# Wait for every check on one pull request with a bounded low-frequency API read.
#
# Do not use `gh event listen` or `gh run watch` as the CI verdict:
# - event subscriptions miss suites that completed before the subscription attached;
# - `gh run watch` can stay blocked after GitHub reports the run green.
# A 20-second API poll is intentionally coarse: it is reliable, bounded by a
# deadline, and cheap enough for one PR (at most ~45 reads in 15 minutes).
#
# Usage: wait-for-pr.sh <pr-number> [deadline-seconds]
set -euo pipefail

pr=${1:?usage: wait-for-pr.sh <pr-number> [deadline-seconds]}
deadline=${2:-900}
interval=${WAIT_INTERVAL_SECONDS:-20}
no_check_grace=${WAIT_NO_CHECK_GRACE_SECONDS:-180}
start=$(date +%s)

remaining() {
  local left=$((deadline - ($(date +%s) - start)))
  if [ "$left" -lt 1 ]; then left=1; fi
  printf '%s' "$left"
}

while :; do
  rollup=$(gh pr view "$pr" --json statusCheckRollup,mergeStateStatus,headRefName,headRefOid)
  check_count=$(jq '.statusCheckRollup | length' <<<"$rollup")
  states=$(jq -r '[.statusCheckRollup[]? | "\(.name)=\(.status // "?")/\(.conclusion // "?")"] | join(",")' <<<"$rollup")
  bad=$(jq '[.statusCheckRollup[]?
      | select(.conclusion == "FAILURE" or .conclusion == "ERROR"
          or .conclusion == "CANCELLED" or .conclusion == "TIMED_OUT"
          or .conclusion == "ACTION_REQUIRED" or .conclusion == "STARTUP_FAILURE")] | length' <<<"$rollup")
  pending=$(jq '[.statusCheckRollup[]?
      | select(.status != "COMPLETED"
          or (.conclusion != "SUCCESS" and .conclusion != "SKIPPED" and .conclusion != "NEUTRAL"))] | length' <<<"$rollup")

  printf 'PR %s checks: %s\n' "$pr" "$states"

  if [ "$bad" -gt 0 ]; then
    echo "VERDICT: RED ($bad failed check(s))"
    exit 1
  fi

  branch=$(jq -r '.headRefName // ""' <<<"$rollup")
  head=$(jq -r '.headRefOid // ""' <<<"$rollup")
  active_runs=0
  if [ -n "$branch" ] && [ -n "$head" ]; then
    active_runs=$(gh run list --branch "$branch" --commit "$head" --limit 20 \
      --json status --jq '[.[] | select(.status != "completed")] | length')
  fi
  if [ "${active_runs:-0}" -gt 0 ]; then
    printf 'PR %s has %s active workflow run(s); waiting\n' "$pr" "$active_runs"
    sleep "$interval"
    continue
  fi

  if [ "$check_count" -eq 0 ]; then
    elapsed=$(($(date +%s) - start))
    if [ "$elapsed" -lt "$no_check_grace" ]; then
      sleep "$interval"
      continue
    fi
    if [ "$(jq -r '.mergeStateStatus // ""' <<<"$rollup")" = CLEAN ]; then
      echo "VERDICT: green (no checks reported after ${no_check_grace}s; merge state CLEAN)"
      exit 0
    fi
    echo "VERDICT: RED (no checks reported after ${no_check_grace}s; merge state is not CLEAN)"
    exit 3
  fi

  if [ "$pending" -eq 0 ]; then
    echo "VERDICT: green"
    exit 0
  fi
  if [ "$(date +%s)" -ge $((start + deadline)) ]; then
    echo "VERDICT: RED (deadline ${deadline}s; read the API before treating CI as slow)"
    exit 3
  fi

  sleep "$interval"
done
