#!/usr/bin/env bash
# Run pgbackrest check and publish the result even when it fails (P4.1).
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
pgbackrest_bin="pgbackrest"
metrics_bin="$script_dir/metrics.sh"
if [ ! -x "$metrics_bin" ] && [ -x /usr/local/bin/ctt-pgbackrest-metrics ]; then
  metrics_bin=/usr/local/bin/ctt-pgbackrest-metrics
fi
stanza="ctt-prod"

while [ $# -gt 0 ]; do
  case "$1" in
    --pgbackrest-bin)
      [ $# -ge 2 ] || { echo "--pgbackrest-bin needs a command" >&2; exit 2; }
      pgbackrest_bin=$2
      shift 2
      ;;
    --metrics-bin)
      [ $# -ge 2 ] || { echo "--metrics-bin needs a command" >&2; exit 2; }
      metrics_bin=$2
      shift 2
      ;;
    -h|--help)
      echo "usage: check.sh [--pgbackrest-bin CMD] [--metrics-bin CMD]"
      exit 0
      ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

status=1
if ! "$pgbackrest_bin" --stanza="$stanza" --log-level-console=info check; then
  status=0
fi

# This runs on failure too: a check that cannot reach the repository must still
# turn the metric red, otherwise the dashboard keeps showing the last good run.
"$metrics_bin" --pgbackrest-bin "$pgbackrest_bin" --status "$status"

[ "$status" -eq 1 ] || { echo "CHECK: RED" >&2; exit 1; }
echo "CHECK: green"
