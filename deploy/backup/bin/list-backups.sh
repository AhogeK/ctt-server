#!/usr/bin/env bash
# Show local pgBackRest state and verified offsite ciphertexts together.
# The output is deliberately symbolic: no absolute paths, hostnames, users or
# key identifiers are included, because this command is also an operator aid.
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
pgbackrest_metrics="/var/lib/node_exporter/textfile_collector/pgbackrest.prom"
ssh_host_file="$HOME/.config/ctt-backup/SSH_HOST"
ssh_user="cttbackup"
ssh_key="$HOME/.ssh/ctt_offsite_ed25519"
known_hosts="$HOME/.ssh/known_hosts_offsite"
ssh_host=""

while [ $# -gt 0 ]; do
  case "$1" in
    --metrics-dir) [ $# -ge 2 ] || { echo "--metrics-dir needs a path" >&2; exit 2; }; pgbackrest_metrics=$2/pgbackrest.prom; shift 2 ;;
    --ssh-host-file) [ $# -ge 2 ] || { echo "--ssh-host-file needs a path" >&2; exit 2; }; ssh_host_file=$2; shift 2 ;;
    --ssh-host) [ $# -ge 2 ] || { echo "--ssh-host needs a value" >&2; exit 2; }; ssh_host=$2; shift 2 ;;
    --ssh-user) [ $# -ge 2 ] || { echo "--ssh-user needs a value" >&2; exit 2; }; ssh_user=$2; shift 2 ;;
    --ssh-key) [ $# -ge 2 ] || { echo "--ssh-key needs a path" >&2; exit 2; }; ssh_key=$2; shift 2 ;;
    --known-hosts) [ $# -ge 2 ] || { echo "--known-hosts needs a path" >&2; exit 2; }; known_hosts=$2; shift 2 ;;
    -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [ -z "$ssh_host" ]; then
  [ -r "$ssh_host_file" ] || { echo "the host-local SSH target file is missing" >&2; exit 1; }
  ssh_host=$(tr -d '\r\n' <"$ssh_host_file")
fi
case "$ssh_host" in
  ''|*[!A-Za-z0-9._-]*) echo "the SSH target is invalid" >&2; exit 1 ;;
esac

printf 'pgBackRest\n'
prom="$pgbackrest_metrics"
if [ -r "$prom" ]; then
  status=$(sed -n 's/^ctt_pgbackrest_status{[^}]*} //p' "$prom" | tail -1)
  age=$(sed -n 's/^ctt_pgbackrest_full_backup_age_seconds{[^}]*} //p' "$prom" | tail -1)
  printf '  stanza=ctt-prod status=%s newest_full_age_seconds=%s\n' "${status:-unavailable}" "${age:-unavailable}"
else
  printf '  stanza=ctt-prod status=unavailable newest_full_age_seconds=unavailable\n'
fi

printf 'offsite\n'
if ssh \
    -i "$ssh_key" \
    -o BatchMode=yes \
    -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile="$known_hosts" \
    -o ForwardAgent=no \
    -o ClearAllForwardings=yes \
    -o ConnectTimeout=10 \
    -p 22 \
    "$ssh_user@$ssh_host" "list"; then
  :
else
  printf '  unavailable\n'
fi
