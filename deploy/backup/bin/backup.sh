#!/usr/bin/env bash
# Run a pgBackRest backup, verify the repository, then expire old backups.
#
#   ./deploy/backup/bin/backup.sh --type full|diff
#
# Runs as the postgres OS user from systemd, never through sudo. Expiry is a
# separate step on purpose: a backup that finished is not yet proof that the
# repository can be read, and expire-auto=n keeps a failed verify from deleting
# the last known-good full backup.
set -euo pipefail

kind=""
pgbackrest_bin="pgbackrest"
metrics_bin="/usr/local/bin/ctt-pgbackrest-metrics"
while [ $# -gt 0 ]; do
  case "$1" in
    --type)
      [ $# -ge 2 ] || { echo "--type needs full or diff" >&2; exit 2; }
      kind=$2
      shift 2
      ;;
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
      sed -n '2,8p' "$0"
      exit 0
      ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

case "$kind" in
  full|diff) ;;
  *) echo "backup type must be full or diff" >&2; exit 2 ;;
esac

stanza="ctt-prod"
echo "== pgBackRest $kind backup for stanza $stanza"
"$pgbackrest_bin" --stanza="$stanza" --type="$kind" --log-level-console=info backup

echo "== verify repository"
verify_status=1
if ! "$pgbackrest_bin" --stanza="$stanza" verify --output=text; then
  verify_status=0
fi
"$metrics_bin" --pgbackrest-bin "$pgbackrest_bin" --verify-status "$verify_status"

[ "$verify_status" -eq 1 ] || { echo "BACKUP: RED (verify failed)" >&2; exit 1; }

# Only a verified repository may expire backups. The metric above is published
# before expiry so a failed repository cannot leave the previous status green.
echo "== expire backups beyond retention"
"$pgbackrest_bin" --stanza="$stanza" expire
echo "BACKUP: green ($kind, verified, expired)"
