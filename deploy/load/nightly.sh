#!/usr/bin/env bash
#
# Nightly entry point for the P5.1 load harness.
#
# The non-secret configuration lives in /etc/ctt-load/load.env (see
# deploy/load/load.env.example); API keys stay in files referenced by
# CTT_LOAD_API_KEY_FILE / CTT_LOAD_API_KEYS_FILE. Any extra arguments are
# forwarded to scripts/load/run.sh, so `--k6 PATH` and `--out-dir DIR` work
# here too.
#
# Usage: deploy/load/nightly.sh [--env FILE] [--scenario ...] [--k6 PATH]
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd -- "$script_dir/../.." && pwd)
env_file=/etc/ctt-load/load.env
forwarded=()

usage() {
  sed -n '3,11p' "$0" | sed -e 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --env)
      [ $# -ge 2 ] || { printf 'nightly: --env needs a value\n' >&2; exit 2; }
      env_file=$2
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      forwarded+=("$1")
      shift
      ;;
  esac
done

if [ ! -r "$env_file" ]; then
  printf 'nightly: configuration file is not readable: %s\n' "$env_file" >&2
  exit 2
fi

set -a
# shellcheck disable=SC1090
. "$env_file"
set +a

exec "$repo_root/scripts/load/run.sh" --scenario "${CTT_LOAD_SCENARIO:-all}" \
  ${forwarded[@]+"${forwarded[@]}"}
