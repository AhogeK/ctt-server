#!/usr/bin/env bash
# Shared helpers for the pgBackRest host scripts.
# No secret value is ever exported or passed on a command line.

pgbackrest_render_config() {
  local template=$1
  local pgdata=$2

  if [ ! -f "$template" ]; then
    echo "missing pgBackRest template: $template" >&2
    return 1
  fi
  case "$pgdata" in
    /*) ;;
    *) echo "PGDATA must be an absolute path" >&2; return 1 ;;
  esac

  awk -v data="$pgdata" '{ gsub(/<PGDATA>/, data); print }' "$template"
}

pgbackrest_render_cipher_config() {
  local pass extra

  if ! IFS= read -r pass; then
    echo "no passphrase on stdin" >&2
    return 1
  fi
  if IFS= read -r extra; then
    echo "the passphrase must be a single line" >&2
    return 1
  fi
  if [ -z "$pass" ]; then
    echo "the pgBackRest passphrase is empty" >&2
    return 1
  fi
  case "$pass" in
    *[[:space:]:]*)
      echo "the pgBackRest passphrase contains an unsupported character" >&2
      return 1
      ;;
  esac

  printf '[global]\nrepo1-cipher-pass=%s\n' "$pass"
}

pgbackrest_render_postgres_config() {
  cat <<'EOF'
# pgBackRest WAL archiving (P4.1). This file is installed by deploy/backup/install.sh.
wal_level = replica
archive_mode = on
archive_command = '/usr/local/bin/pgbackrest-archive-push %p'
archive_timeout = 60
EOF
}
