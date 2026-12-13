#!/usr/bin/env bash
# Publish pgBackRest state as node_exporter textfile metrics (P4.1).
#
#   ./deploy/backup/bin/metrics.sh [--textfile-dir DIR] [--pgbackrest-bin CMD] [--status 0|1] [--verify-status 0|1] [--now EPOCH]
#
# Runs after a backup or check as the postgres OS user. A failure to read
# pgBackRest information is itself a failed status: the previous green sample
# must never stay in place when the repository or cipher include is broken.
set -euo pipefail

textfile_dir="/var/lib/node_exporter/textfile_collector"
pgbackrest_bin="pgbackrest"
stanza="ctt-prod"
check_status=""
verify_status=""
now_override=""

while [ $# -gt 0 ]; do
  case "$1" in
    --textfile-dir)
      [ $# -ge 2 ] || { echo "--textfile-dir needs a path" >&2; exit 2; }
      textfile_dir=$2
      shift 2
      ;;
    --pgbackrest-bin)
      [ $# -ge 2 ] || { echo "--pgbackrest-bin needs a command" >&2; exit 2; }
      pgbackrest_bin=$2
      shift 2
      ;;
    --status)
      [ $# -ge 2 ] || { echo "--status needs 0 or 1" >&2; exit 2; }
      check_status=$2
      shift 2
      ;;
    --verify-status)
      [ $# -ge 2 ] || { echo "--verify-status needs 0 or 1" >&2; exit 2; }
      verify_status=$2
      shift 2
      ;;
    --now)
      [ $# -ge 2 ] || { echo "--now needs a Unix timestamp" >&2; exit 2; }
      now_override=$2
      shift 2
      ;;
    -h|--help)
      sed -n '2,7p' "$0"
      exit 0
      ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

case "$check_status" in
  ''|0|1) ;;
  *) echo "--status must be 0 or 1" >&2; exit 2 ;;
esac
case "$verify_status" in
  ''|0|1) ;;
  *) echo "--verify-status must be 0 or 1" >&2; exit 2 ;;
esac
case "$now_override" in
  ''|*[!0-9]*) [ -z "$now_override" ] || { echo "--now must be a Unix timestamp" >&2; exit 2; } ;;
esac

mkdir -p -- "$textfile_dir"
tmp="$(mktemp "$textfile_dir/.pgbackrest.XXXXXX")"
trap 'rm -f "$tmp"' EXIT

# Capture info first so a failed command cannot bypass the exit trap and leave
# the previous textfile sample in place. A failed read publishes status 0.
info_status=0
info_json=$("$pgbackrest_bin" --stanza="$stanza" info --output=json 2>/dev/null) || info_status=$?

printf '%s\n' "$info_json" |
python3 -c '
import json
import sys
import time

stanza_name = sys.argv[1]
override = sys.argv[2]
verify_override = sys.argv[3]
info_status = int(sys.argv[4])
now = int(sys.argv[5]) if sys.argv[5] else int(time.time())
raw = sys.stdin.read()
row = None

if info_status == 0:
    try:
        data = json.loads(raw)
        if isinstance(data, dict) and "stanza" in data:
            data = data["stanza"]
        rows = data if isinstance(data, list) else [data]
        row = next((item for item in rows if item.get("name") == stanza_name), None)
    except (ValueError, TypeError, AttributeError):
        row = None

if row is None:
    status = 0
    full_age = "+Inf"
    last_time = 0
else:
    status = 1 if row.get("status", {}).get("code", 1) == 0 else 0
    full_times = []
    last_time = 0
    for backup in row.get("backup", []):
        timestamp = backup.get("timestamp", {})
        seconds = int(timestamp.get("stop", timestamp.get("seconds", timestamp.get("start", 0))))
        last_time = max(last_time, seconds)
        if backup.get("type") == "full":
            full_times.append(seconds)
    full_age = now - max(full_times) if full_times else "+Inf"

if override:
    status = int(override)
if info_status != 0:
    status = 0
    full_age = "+Inf"
    last_time = 0

print("# HELP ctt_pgbackrest_status Stanza and last check status; 1 when ok.")
print("# TYPE ctt_pgbackrest_status gauge")
print(f"ctt_pgbackrest_status{{stanza=\"{stanza_name}\"}} {status}")
print("# HELP ctt_pgbackrest_full_backup_age_seconds Age of the newest full backup.")
print("# TYPE ctt_pgbackrest_full_backup_age_seconds gauge")
print(f"ctt_pgbackrest_full_backup_age_seconds{{stanza=\"{stanza_name}\"}} {full_age}")
print("# HELP ctt_pgbackrest_last_backup_timestamp_seconds Unix time of the newest backup.")
print("# TYPE ctt_pgbackrest_last_backup_timestamp_seconds gauge")
print(f"ctt_pgbackrest_last_backup_timestamp_seconds{{stanza=\"{stanza_name}\"}} {last_time}")
if verify_override:
    verify = int(verify_override)
else:
    verify = 1 if info_status == 0 and row is not None else 0
print("# HELP ctt_pgbackrest_verify_status Last repository verify result; 1 when ok.")
print("# TYPE ctt_pgbackrest_verify_status gauge")
print(f"ctt_pgbackrest_verify_status{{stanza=\"{stanza_name}\"}} {verify}")
' "$stanza" "$check_status" "$verify_status" "$info_status" "$now_override" >"$tmp"

chmod 0644 "$tmp"
mv -f "$tmp" "$textfile_dir/pgbackrest.prom"
trap - EXIT
echo "metrics: $textfile_dir/pgbackrest.prom"
