#!/usr/bin/env bash
# Create one encrypted production pg_dump and publish it to the access host.
#
# Runs as the deployment-host user that can read the rendered DB password and
# holds the dedicated SSH key. No plaintext dump is ever written to disk: the
# stream goes pg_dump -> age -> SSH stdin -> receiver staging ciphertext.
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/lib/pg-dump-offsite.sh
helper="$HOME/.local/lib/ctt-backup/pg-dump-offsite.sh"
if [ ! -f "$helper" ]; then helper="$script_dir/../../../scripts/lib/pg-dump-offsite.sh"; fi
. "$helper"

recipient_file="$HOME/.config/ctt-backup/age/recipient"
pin_file="$HOME/.local/lib/ctt-backup/pg-dump-offsite.age.pub"
metrics_dir="$HOME/.local/state/ctt-backup/metrics"
state_file="$HOME/.local/state/ctt-backup/offsite.state"
db_host="127.0.0.1"
db_port="5432"
db_name="ctt_server_prod"
db_user="ctt_app"
db_password_file="$HOME/.config/ctt-backup/DB_PASSWORD"
ssh_host_file="$HOME/.config/ctt-backup/SSH_HOST"
ssh_user="cttbackup"
ssh_key="$HOME/.ssh/ctt_offsite_ed25519"
known_hosts="$HOME/.ssh/known_hosts_offsite"
ssh_host=""
dump_bin="pg_dump"
age_bin="$HOME/.local/bin/age"
ssh_bin="ssh"
sha256sum_bin="sha256sum"
now=""

while [ $# -gt 0 ]; do
  case "$1" in
    --recipient-file) [ $# -ge 2 ] || { echo "--recipient-file needs a path" >&2; exit 2; }; recipient_file=$2; shift 2 ;;
    --pin-file) [ $# -ge 2 ] || { echo "--pin-file needs a path" >&2; exit 2; }; pin_file=$2; shift 2 ;;
    --metrics-dir) [ $# -ge 2 ] || { echo "--metrics-dir needs a path" >&2; exit 2; }; metrics_dir=$2; shift 2 ;;
    --state-file) [ $# -ge 2 ] || { echo "--state-file needs a path" >&2; exit 2; }; state_file=$2; shift 2 ;;
    --db-name) [ $# -ge 2 ] || { echo "--db-name needs a value" >&2; exit 2; }; db_name=$2; shift 2 ;;
    --db-user) [ $# -ge 2 ] || { echo "--db-user needs a value" >&2; exit 2; }; db_user=$2; shift 2 ;;
    --db-password-file) [ $# -ge 2 ] || { echo "--db-password-file needs a path" >&2; exit 2; }; db_password_file=$2; shift 2 ;;
    --age-bin) [ $# -ge 2 ] || { echo "--age-bin needs a path" >&2; exit 2; }; age_bin=$2; shift 2 ;;
    --ssh-host-file) [ $# -ge 2 ] || { echo "--ssh-host-file needs a path" >&2; exit 2; }; ssh_host_file=$2; shift 2 ;;
    --ssh-host) [ $# -ge 2 ] || { echo "--ssh-host needs a value" >&2; exit 2; }; ssh_host=$2; shift 2 ;;
    --ssh-user) [ $# -ge 2 ] || { echo "--ssh-user needs a value" >&2; exit 2; }; ssh_user=$2; shift 2 ;;
    --ssh-key) [ $# -ge 2 ] || { echo "--ssh-key needs a path" >&2; exit 2; }; ssh_key=$2; shift 2 ;;
    --known-hosts) [ $# -ge 2 ] || { echo "--known-hosts needs a path" >&2; exit 2; }; known_hosts=$2; shift 2 ;;
    --now) [ $# -ge 2 ] || { echo "--now needs a Unix timestamp" >&2; exit 2; }; now=$2; shift 2 ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

last_success=0
count=0
if [ -f "$state_file" ]; then
  saved_last=$(sed -n 's/^last_success=//p' "$state_file" | head -1)
  saved_count=$(sed -n 's/^count=//p' "$state_file" | head -1)
  case "$saved_last" in ''|*[!0-9]*) ;; *) last_success=$saved_last ;; esac
  case "$saved_count" in ''|*[!0-9]*) ;; *) count=$saved_count ;; esac
fi

# Publishing starts before validation: an early missing file or invalid flag
# must still turn status red instead of leaving the previous green sample.
status=0
work=""
metric_now=$(date +%s)
finish() {
  local result=$?
  trap - EXIT
  [ -n "$work" ] && [ -d "$work" ] && rm -rf -- "$work"
  mkdir -p -- "$metrics_dir" "$(dirname -- "$state_file")"
  tmp=$(mktemp "$metrics_dir/.offsite-dump.XXXXXX")
  pg_dump_offsite_render_metrics "$status" "$last_success" "$count" "$metric_now" >"$tmp"
  chmod 0644 "$tmp"
  mv -f -- "$tmp" "$metrics_dir/offsite-dump.prom"
  if [ "$result" -eq 0 ]; then
    state_tmp=$(mktemp "$(dirname -- "$state_file")/.offsite-state.XXXXXX")
    printf 'last_success=%s\ncount=%s\n' "$last_success" "$count" >"$state_tmp"
    chmod 0600 "$state_tmp"
    mv -f -- "$state_tmp" "$state_file"
  fi
  exit "$result"
}
trap finish EXIT

[ -n "$now" ] || now=$metric_now
case "$now" in *[!0-9]*) echo "--now must be a Unix timestamp" >&2; exit 2 ;; esac
[ -r "$recipient_file" ] || { echo "the backup recipient file is missing" >&2; exit 1; }
[ -r "$pin_file" ] || { echo "the pinned backup recipient is missing" >&2; exit 1; }
[ -r "$db_password_file" ] || { echo "the rendered DB password is missing" >&2; exit 1; }
[ -f "$ssh_key" ] || { echo "the dedicated SSH key is missing" >&2; exit 1; }
[ -f "$known_hosts" ] || { echo "the pinned known_hosts file is missing" >&2; exit 1; }
if [ -z "$ssh_host" ]; then
  [ -r "$ssh_host_file" ] || { echo "the host-local SSH target file is missing" >&2; exit 1; }
  ssh_host=$(tr -d '\r\n' <"$ssh_host_file")
fi
case "$ssh_host" in
  ''|*[!A-Za-z0-9._-]*) echo "the SSH target is invalid" >&2; exit 1 ;;
esac
recipient=$(tr -d '\r\n' <"$recipient_file")
pinned=$(tr -d '\r\n' <"$pin_file")
case "$recipient" in
  age1*) ;;
  *) echo "the backup recipient is not an age public key" >&2; exit 1 ;;
esac
[ "$recipient" = "$pinned" ] || { echo "the backup recipient does not match the committed key" >&2; exit 1; }

name=$(pg_dump_offsite_artifact_name "$now") || exit 1

umask 077
work=$(mktemp -d)
cipher="$work/$name"

export PGPASSWORD
PGPASSWORD=$(cat "$db_password_file")
set -o pipefail
"$dump_bin" --format=custom --compress=6 --host="$db_host" --port="$db_port" \
  --username="$db_user" --dbname="$db_name" |
  "$age_bin" -r "$recipient" >"$cipher"
unset PGPASSWORD
[ -s "$cipher" ] || { echo "the encrypted dump is empty" >&2; exit 1; }
digest=$("$sha256sum_bin" "$cipher" | awk '{print $1}')
pg_dump_offsite_validate_digest "$digest" || exit 1

# The forced command already owns the receiver path and --root. Only the
# validated action travels over SSH; no operator-supplied path is forwarded.
"$ssh_bin" \
  -i "$ssh_key" \
  -o BatchMode=yes \
  -o IdentitiesOnly=yes \
  -o StrictHostKeyChecking=yes \
  -o UserKnownHostsFile="$known_hosts" \
  -o ForwardAgent=no \
  -o ClearAllForwardings=yes \
  -o ConnectTimeout=10 \
  -p 22 \
  "$ssh_user@$ssh_host" \
  "put $name $digest" <"$cipher"

listing=$("$ssh_bin" \
  -i "$ssh_key" \
  -o BatchMode=yes \
  -o IdentitiesOnly=yes \
  -o StrictHostKeyChecking=yes \
  -o UserKnownHostsFile="$known_hosts" \
  -o ForwardAgent=no \
  -o ClearAllForwardings=yes \
  -o ConnectTimeout=10 \
  -p 22 \
  "$ssh_user@$ssh_host" \
  "list")
count=$(printf '%s\n' "$listing" | awk 'NF == 4 && $4 == "yes" { n++ } END { print n+0 }')
case "$count" in *[!0-9]*) count=0 ;; esac
if ! printf '%s\n' "$listing" | awk -v n="$name" '$1 == n && $4 == "yes" { found = 1 } END { exit !found }'; then
  echo "the published dump is not verified in the listing" >&2
  exit 1
fi
# Only a completed publish and listing may advance the success timestamp. A
# failed listing after an accepted put is still a red run: the count cannot be
# trusted, so the previous success time must remain visible.
last_success=$now
status=1
echo "offsite dump: verified $name ($count copies retained)"
