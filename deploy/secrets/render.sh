#!/usr/bin/env bash
# Render the SOPS-encrypted secrets into the files Compose mounts (P0.5).
#
#   ./deploy/secrets/render.sh [--env dev|prod] [--out DIR] [--mode 0440]
#
# The encrypted payloads are the only copies in the repository; this script writes
# one file per container secret under deploy/secrets/run/ (gitignored). Compose
# reads those files as secrets, so no secret value appears in `docker inspect`.
# Keys rendered by their own script (`FRP_TOKEN`) are skipped.
#
# Decryption happens in a temporary directory first: a wrong age identity or a
# corrupt payload must never destroy the last good rendered set.
set -euo pipefail

cd "$(dirname "$0")/../.."

env="dev"
out="deploy/secrets/run"
mode="440"
while [ $# -gt 0 ]; do
  case "$1" in
    --out) out="${2:?--out needs a directory}"; shift 2 ;;
    --mode) mode="${2:?--mode needs an octal mode}"; shift 2 ;;
    --env) env="${2:?--env needs dev or prod}"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 1 ;;
  esac
done

case "$env" in
  dev) enc="deploy/secrets/secrets.enc.yaml" ;;
  prod) enc="deploy/secrets/secrets.prod.enc.yaml" ;;
  *) echo "unknown environment: $env (expected dev or prod)" >&2; exit 1 ;;
esac
group="${SECRET_GID:-1000}"
case "$out" in
  deploy/secrets/*) ;;
  *) echo "refusing to render outside deploy/secrets/: $out" >&2; exit 1 ;;
esac
# A temporary render (for example the production payload next to the development
# one) must land in a directory the ignore rule covers: `.gitignore` drops
# `deploy/secrets/run*`, so any other name here would show up in `git status`.
case "$(basename "$out")" in
  run | run-*) ;;
  *) echo "refusing to render into $out: name the directory run or run-<reason>" >&2; exit 1 ;;
esac

if [ ! -f "$enc" ]; then
  echo "missing $enc; run this script from a checkout that has the encrypted payload" >&2
  exit 1
fi

export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"
if [ ! -f "$SOPS_AGE_KEY_FILE" ]; then
  echo "missing age identity at $SOPS_AGE_KEY_FILE" >&2
  exit 1
fi

umask 077
tmp="$(mktemp -d "${TMPDIR:-/tmp}/ctt-secrets.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# Decrypt to a file first: a failed decryption keeps its own error message
# instead of a parser traceback, and exits before touching the live set.
sops --decrypt --output-type json "$enc" > "$tmp/secrets.json"
mkdir -p "$tmp/rendered"
# FRP_TOKEN and PGBACKREST_REPO1_CIPHER_PASS are not container secrets: their
# dedicated scripts write one host file each, so rendering them here would only
# create a second readable copy. The two lists below are named, not positional:
# one names those keys, the other the files a container mounts and therefore
# must exist even before the payload has a value.
RENDER_ELSEWHERE="FRP_TOKEN,PGBACKREST_REPO1_CIPHER_PASS" \
ALWAYS_RENDER="TELEGRAM_BOT_TOKEN,TELEGRAM_CHAT_ID,JWT_PREVIOUS_SECRET_KEY,TOTP_PREVIOUS_ENCRYPTION_KEY" \
python3 -c '
import json, os, pathlib, sys

plaintext = pathlib.Path(sys.argv[1])
out = pathlib.Path(sys.argv[2])
mode = int(sys.argv[3], 8)
data = json.loads(plaintext.read_text())
skip = {key for key in os.environ.get("RENDER_ELSEWHERE", "").split(",") if key}
ensure = [key for key in os.environ.get("ALWAYS_RENDER", "").split(",") if key]
written = 0
for key, value in data.items():
    if key in skip:
        print(f"skipped {key}: rendered by its own script", file=sys.stderr)
        continue
    if value is None or str(value) == "":
        print(f"skipped empty secret: {key}", file=sys.stderr)
        continue
    path = out / key
    path.write_text(str(value))
    os.chmod(path, mode)
    written += 1

# A file a container mounts must exist even before its value does: a bind mount of
# a missing path is created as a directory, and the container reports "is a
# directory" instead of a clear "no credential configured".
for key in ensure:
    path = out / key
    if not path.exists():
        path.write_text("")
        os.chmod(path, mode)
        print(f"rendered empty placeholder: {key}", file=sys.stderr)

print(f"decrypted {written} secret files", file=sys.stderr)
' "$tmp/secrets.json" "$tmp/rendered" "$mode"

# Assign the group before replacing the live set: a failed chgrp must leave
# the previous set intact (the same rule as decryption failures).
find "$tmp/rendered" -maxdepth 1 -type f -exec chgrp "$group" {} +
mkdir -p "$out"
# Only now that decryption and group assignment succeeded: replace the
# previous set so a secret removed from the payload cannot keep working.
find "$out" -maxdepth 1 -type f -delete
cp -a "$tmp/rendered"/. "$out"/
echo "secrets ready in $out with mode $mode and group $group"
