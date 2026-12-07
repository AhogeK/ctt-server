#!/usr/bin/env bash
# Wait for every check on one pull request without interval polling.
#
# `gh run watch <run-id>` can stay blocked after GitHub reports the run green;
# on 2026-12-07 that cost 20 minutes. This waiter subscribes once to the PR's
# check-suite completion events and reads the current checks once at the start
# and after each event, so a normal PR costs one subscription plus one check
# read per check suite, not a request every 10 seconds.
#
# Usage: wait-for-pr.sh <pr-number> [deadline-seconds]
set -euo pipefail

pr=${1:?usage: wait-for-pr.sh <pr-number> [deadline-seconds]}
deadline=${2:-900}
start=$(date +%s)

pr_url=$(gh pr view "$pr" --json url --jq '.url')

print_states() {
  jq -r '[.[].state] | join(",")' <<<"$1"
}

count_bad() {
  jq '[.[] | select(.state == "FAILURE" or .state == "ERROR" or .state == "CANCELLED"
      or .state == "TIMED_OUT" or .state == "ACTION_REQUIRED")] | length' <<<"$1"
}

count_pending() {
  jq '[.[] | select(.state != "SUCCESS" and .state != "SKIPPED")] | length' <<<"$1"
}

remaining() {
  local left=$((deadline - ($(date +%s) - start)))
  if [ "$left" -lt 1 ]; then left=1; fi
  printf '%s' "$left"
}

checks=$(gh pr checks "$pr" --json state)
states=$(print_states "$checks")
bad=$(count_bad "$checks")
pending=$(count_pending "$checks")

while :; do
  printf 'PR %s checks: %s\n' "$pr" "$states"
  if [ "$bad" -gt 0 ]; then
    echo "VERDICT: RED ($bad failed check(s))"
    exit 1
  fi
  if [ "$pending" -eq 0 ]; then
    echo "VERDICT: green"
    exit 0
  fi

  if ! gh event listen \
        --resource "$pr_url" \
        --event com.github.pull_request.check_suite.status.changed.v1 \
        --count 1 \
        --timeout "$(remaining)" >/dev/null 2>&1; then
    checks=$(gh pr checks "$pr" --json state)
    states=$(print_states "$checks")
    bad=$(count_bad "$checks")
    pending=$(count_pending "$checks")
    printf 'PR %s checks after event timeout: %s\n' "$pr" "$states"
    if [ "$bad" -eq 0 ] && [ "$pending" -eq 0 ]; then
      echo "VERDICT: green"
      exit 0
    fi
    echo "VERDICT: RED (event deadline ${deadline}s; read the API before treating CI as slow)"
    exit 3
  fi

  checks=$(gh pr checks "$pr" --json state)
  states=$(print_states "$checks")
  bad=$(count_bad "$checks")
  pending=$(count_pending "$checks")
done
