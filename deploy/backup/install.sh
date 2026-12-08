#!/usr/bin/env bash
# Install pgBackRest host configuration and timers on the deployment host.
#
#   sudo ./deploy/backup/install.sh --pgdata /var/lib/postgresql/19/main
#
# The PostgreSQL restart is deliberately not done here: a restart is a
# production event and must be authorized and observed separately. This script
# installs files, enables timers, and then prints the remaining commands.
set -euo pipefail

pgdata=""
while [ $# -gt 0 ]; do
  case "$1" in
    --pgdata)
      [ $# -ge 2 ] || { echo "--pgdata needs the live data directory" >&2; exit 2; }
      pgdata=$2
      shift 2
      ;;
    -h|--help)
      echo "usage: install.sh --pgdata /var/lib/postgresql/<version>/main"
      exit 0
      ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$pgdata" in
  /var/lib/postgresql/*/main) ;;
  *) echo "--pgdata must be /var/lib/postgresql/<version>/main" >&2; exit 2 ;;
esac
[ "$(id -u)" -eq 0 ] || { echo "run this installer with sudo" >&2; exit 2; }
command -v pgbackrest >/dev/null || { echo "pgbackrest is not installed" >&2; exit 1; }

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd -- "$script_dir/../.." && pwd)
# shellcheck source=scripts/lib/pgbackrest.sh
. "$repo/scripts/lib/pgbackrest.sh"

install -d -o root -g postgres -m 0750 /etc/pgbackrest/conf.d
install -d -o postgres -g postgres -m 0770 /var/lib/pgbackrest
install -d -o postgres -g postgres -m 0750 /var/log/pgbackrest
install -d -o postgres -g postgres -m 0755 /var/lib/node_exporter/textfile_collector

config_tmp=$(mktemp)
trap 'rm -f "$config_tmp"' EXIT
pgbackrest_render_config "$repo/deploy/backup/templates/pgbackrest.conf.example" "$pgdata" >"$config_tmp"
install -o root -g postgres -m 0640 "$config_tmp" /etc/pgbackrest/pgbackrest.conf
rm -f "$config_tmp"
trap - EXIT

install -o root -g root -m 0755 "$script_dir/bin/pgbackrest-archive-push" /usr/local/bin/pgbackrest-archive-push
for name in backup check metrics restore-drill; do
  install -o root -g root -m 0755 "$script_dir/bin/$name.sh" "/usr/local/bin/ctt-pgbackrest-$name"
done
for unit in "$script_dir"/systemd/*; do
  install -o root -g root -m 0644 "$unit" "/etc/systemd/system/$(basename "$unit")"
done

version=${pgdata#/var/lib/postgresql/}
version=${version%%/*}
conf_dir="/etc/postgresql/$version/main/conf.d"
install -d -o root -g root -m 0755 "$conf_dir"
cat >"$conf_dir/99-pgbackrest.conf" <<'EOF'
# pgBackRest WAL archiving (P4.1). This file is installed by deploy/backup/install.sh.
wal_level = replica
archive_mode = on
archive_command = '/usr/local/bin/pgbackrest-archive-push %p'
archive_timeout = 60
EOF
chmod 0644 "$conf_dir/99-pgbackrest.conf"

systemctl daemon-reload
echo "installed pgBackRest config, scripts and timers"
cat <<'EOF'
Remaining steps:
  1. Render the cipher include to /etc/pgbackrest/conf.d/90-cipher.conf.
  2. sudo systemctl restart postgresql
  3. sudo -u postgres pgbackrest --stanza=ctt-prod stanza-create
  4. sudo -u postgres pgbackrest --stanza=ctt-prod --log-level-console=info check
  5. sudo -u postgres pgbackrest --stanza=ctt-prod --type=full backup
  6. sudo -u postgres pgbackrest --stanza=ctt-prod verify --output=text
  7. sudo systemctl enable --now pgbackrest-full.timer pgbackrest-diff.timer pgbackrest-check.timer
EOF
