#!/usr/bin/env bash
# Wait for one workflow run with a bounded low-frequency API read.
#
# Do not use `gh run watch` as the verdict: it can stay blocked after GitHub
# reports the run green. The API is the source of truth; 20 seconds is coarse
# enough for one run and still completes a normal CI job in a few reads.
#
# Usage: wait-for-run.sh <run-id> [deadline-seconds]
set -euo pipefail

run=${1:?usage: wait-for-run.sh <run-id> [deadline-seconds]}
deadline=${2:-1800}
interval=${WAIT_INTERVAL_SECONDS:-20}
start=$(date +%s)

while :; do
  read -r status conclusion attempt < <(
    gh run view "$run" --json status,conclusion,attempt \
      --jq '"\(.status) \(.conclusion // "none") \(.attempt)"'
  )
  printf 'run %s attempt %s status %s conclusion %s\n' \
    "$run" "$attempt" "$status" "$conclusion"

  if [ "$status" = completed ]; then
    if [ "$conclusion" = success ]; then
      echo "VERDICT: green"
      exit 0
    fi
    echo "VERDICT: RED"
    exit 1
  fi
  if [ "$(date +%s)" -ge $((start + deadline)) ]; then
    echo "VERDICT: RED (deadline ${deadline}s; read the API before treating CI as slow)"
    exit 3
  fi

  sleep "$interval"
done
