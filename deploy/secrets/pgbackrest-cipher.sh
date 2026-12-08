#!/usr/bin/env bash
# Render the pgBackRest cipher passphrase from the SOPS production payload.
#
#   ./deploy/secrets/pgbackrest-cipher.sh [--remote HOST] [TARGET]
#
# TARGET defaults to /etc/pgbackrest/conf.d/90-cipher.conf. Unlike render.sh,
# this writes only one persistent plaintext copy: the pgBackRest include file.
# Decryption happens on this machine; the passphrase is never exported or put
# in an argument. Where sudo -n is unavailable the host receives a 600 staging
# file and the exact install command is printed for the operator.
set -euo pipefail

cd "$(dirname "$0")/../.."

enc="deploy/secrets/secrets.prod.enc.yaml"
remote=""
target=""

usage() {
  cat <<'EOF'
usage: deploy/secrets/pgbackrest-cipher.sh [--remote HOST] [TARGET]

TARGET defaults to /etc/pgbackrest/conf.d/90-cipher.conf and is written
with mode 0440 for root:postgres. Decryption happens on this machine.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --remote)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo "--remote needs a host" >&2
        exit 1
      fi
      remote=$2
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "unknown argument: $1" >&2; exit 1 ;;
    *) target=$1; shift ;;
  esac
done

target="${target:-/etc/pgbackrest/conf.d/90-cipher.conf}"
case "$target" in
  *[!A-Za-z0-9/._-]*) echo "unsupported characters in target: $target" >&2; exit 1 ;;
esac
dir="$(dirname "$target")"

# shellcheck source=scripts/lib/pgbackrest.sh
. ./scripts/lib/pgbackrest.sh

if [ ! -f "$enc" ]; then
  echo "missing $enc" >&2
  exit 1
fi
export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"
if [ ! -f "$SOPS_AGE_KEY_FILE" ]; then
  echo "missing age identity at $SOPS_AGE_KEY_FILE" >&2
  exit 1
fi

if ! pass="$(sops --decrypt --extract '["PGBACKREST_REPO1_CIPHER_PASS"]' "$enc")"; then
  echo "could not read PGBACKREST_REPO1_CIPHER_PASS from $enc" >&2
  exit 1
fi
if [ -z "$pass" ]; then
  echo "PGBACKREST_REPO1_CIPHER_PASS is empty in $enc" >&2
  exit 1
fi
config="$(printf '%s\n' "$pass" | pgbackrest_render_cipher_config)" || exit 1
unset pass

size="$(printf '%s\n' "$config" | wc -c | tr -d ' ')"

assert_mode() {
  case "$1" in
    440|600) ;;
    *) echo "unexpected permissions on $2: ${1:-none}" >&2; exit 1 ;;
  esac
}

if [ -n "$remote" ]; then
  observed="$(printf '%s\n' "$config" | ssh -o BatchMode=yes -- "$remote" "
    set -eu
    umask 077
    tmp=\$(mktemp /tmp/pgbackrest-cipher.XXXXXX)
    trap 'rm -f \"\$tmp\"' EXIT
    cat > \"\$tmp\"
    chmod 600 \"\$tmp\"
    if sudo -n install -o root -g postgres -m 0440 \"\$tmp\" '$target' 2>/dev/null; then
      rm -f \"\$tmp\"
      stat -c '%a %s' '$target'
    else
      staging=\$(mktemp /tmp/pgbackrest-cipher-staging.XXXXXX)
      mv -f \"\$tmp\" \"\$staging\"
      echo \"STAGED \$staging \$(stat -c '%s' \"\$staging\")\"
    fi
    trap - EXIT
  ")" || { echo "could not write $remote:$target" >&2; exit 1; }

  case "$observed" in
    "440 $size") echo "wrote $remote:$target (mode 0440)" ;;
    "STAGED "*)
      staged_path=${observed#STAGED }
      staged_path=${staged_path% *}
      staged_size=${observed##* }
      if [ "$staged_size" != "$size" ]; then
        echo "unexpected staged size on $remote: $staged_size" >&2
        exit 1
      fi
      echo "staged on $remote at $staged_path (mode 600); install it with:"
      echo "sudo install -o root -g postgres -m 0440 $staged_path $target && rm -f $staged_path"
      ;;
    *) echo "unexpected result from $remote: $observed" >&2; exit 1 ;;
  esac
  exit 0
fi

if [ "$(id -u)" -eq 0 ]; then
  umask 077
  mkdir -p -- "$dir"
  tmp="$(mktemp "$dir/.90-cipher.conf.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT
  printf '%s\n' "$config" >"$tmp"
  chown root:postgres "$tmp"
  chmod 0440 "$tmp"
  mv -f "$tmp" "$target"
  trap - EXIT
  assert_mode "$(stat -c '%a' "$target" 2>/dev/null || stat -f '%Lp' "$target")" "$target"
  echo "wrote $target (mode 0440)"
else
  staging="$(mktemp "${TMPDIR:-/tmp}/pgbackrest-cipher.conf.XXXXXX")"
  printf '%s\n' "$config" >"$staging"
  chmod 600 "$staging"
  mode=$(stat -c '%a' "$staging" 2>/dev/null || stat -f '%Lp' "$staging")
  assert_mode "$mode" "$staging"
  echo "staged at $staging (mode 600); install it with:"
  echo "sudo install -o root -g postgres -m 0440 $staging $target && rm -f $staging"
fi
