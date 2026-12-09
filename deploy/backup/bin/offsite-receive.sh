#!/usr/bin/env bash
# Receive one encrypted offsite dump over the dedicated SSH key.
#
#   ctt-offsite-receive --root DIR put NAME SHA256
#   ctt-offsite-receive --root DIR list
#
# In production the forced command supplies only `--root`; the requested
# action arrives as SSH_ORIGINAL_COMMAND. Direct argv is used by the tests and
# by local recovery checks; both paths go through the same validation below.
set -euo pipefail

root=""
while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      [ $# -ge 2 ] || { echo "--root needs a path" >&2; exit 2; }
      root=$2
      shift 2
      ;;
    -h|--help)
      sed -n '2,9p' "$0"
      exit 0
      ;;
    *) break ;;
  esac
done
[ -n "$root" ] || { echo "--root is required" >&2; exit 2; }
case "$root" in
  /*) ;;
  *) echo "--root must be absolute" >&2; exit 2 ;;
esac
case "$root" in
  *[!A-Za-z0-9/._-]*) echo "--root contains unsupported characters" >&2; exit 2 ;;
esac

action=${1-}
if [ -z "$action" ] && [ -n "${SSH_ORIGINAL_COMMAND:-}" ]; then
  read -r -a forwarded <<<"$SSH_ORIGINAL_COMMAND"
  set -- "${forwarded[@]}"
  action=${1-}
fi
case "$action" in
  put)
    [ $# -eq 3 ] || { echo "put needs NAME and SHA256" >&2; exit 2; }
    name=$2
    expected=$3
    ;;
  list)
    [ $# -eq 1 ] || { echo "list takes no arguments" >&2; exit 2; }
    ;;
  *)
    echo "unsupported action: ${action:-none}" >&2
    exit 2
    ;;
esac

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/lib/pg-dump-offsite.sh
helper="$HOME/.local/lib/ctt-backup/pg-dump-offsite.sh"
if [ ! -f "$helper" ]; then helper="$script_dir/../../../scripts/lib/pg-dump-offsite.sh"; fi
. "$helper"

case "$action" in
  put)
    pg_dump_offsite_validate_name "$name" || exit 2
    pg_dump_offsite_validate_digest "$expected" || exit 2
    [ -d "$root" ] || { echo "backup root is missing" >&2; exit 1; }
    [ -w "$root" ] || { echo "backup root is not writable" >&2; exit 1; }
    umask 077
    staged=$(mktemp "$root/.ctt-offsite.XXXXXX")
    cleanup() { [ -f "$staged" ] && rm -f -- "$staged"; }
    trap cleanup EXIT
    cat >"$staged"
    [ -s "$staged" ] || { echo "empty ciphertext" >&2; exit 1; }
    actual=$(sha256sum "$staged" | awk '{print $1}')
    if [ "$actual" != "$expected" ]; then
      echo "digest mismatch: expected $expected, got $actual" >&2
      exit 1
    fi
    sidecar=$(mktemp "$root/.ctt-offsite-sha.XXXXXX")
    sidecar_cleanup() { [ -f "$sidecar" ] && rm -f -- "$sidecar"; }
    trap 'cleanup; sidecar_cleanup' EXIT
    printf '%s  %s\n' "$actual" "$name" >"$sidecar"
    mv -f -- "$staged" "$root/$name"
    mv -f -- "$sidecar" "$root/$name.sha256"
    trap - EXIT
    # Only digest-verified regular files are retention units. A staged file
    # with a failed sidecar move, a hand-copied ciphertext, or a stale sidecar
    # must never make a verified older backup look expendable.
    files=()
    while IFS= read -r -d '' file; do
      base=$(basename -- "$file")
      pg_dump_offsite_validate_name "$base" 2>/dev/null || continue
      sidecar="$file.sha256"
      [ -f "$sidecar" ] || continue
      recorded=$(awk '{print $1}' "$sidecar")
      actual_file=$(sha256sum "$file" | awk '{print $1}')
      [ "$recorded" = "$actual_file" ] || continue
      files+=("$file")
    done < <(find "$root" -maxdepth 1 -type f -name 'ctt-prod-*.dump.age' -print0)
    if [ "${#files[@]}" -gt 4 ]; then
      count=${#files[@]}
      keep=$((count - 4))
      printf '%s\n' "${files[@]}" | sort -r | tail -n "$keep" | while IFS= read -r old; do
        rm -f -- "$old" "${old}.sha256"
      done
    fi
    printf 'verified %s %s\n' "$name" "$actual"
    ;;
  list)
    [ -d "$root" ] || { echo "backup root is missing" >&2; exit 1; }
    found=0
    while IFS= read -r -d '' file; do
      name=$(basename -- "$file")
      sidecar="$file.sha256"
      verified=no
      digest='-'
      if [ -f "$sidecar" ]; then
        recorded=$(awk '{print $1}' "$sidecar")
        actual=$(sha256sum "$file" | awk '{print $1}')
        if [ "$recorded" = "$actual" ]; then
          verified=yes
          digest=$actual
        fi
      fi
      size=$(stat -c '%s' "$file" 2>/dev/null || stat -f '%z' "$file")
      printf '%s %s %s %s\n' "$name" "$size" "$digest" "$verified"
      found=$((found + 1))
    done < <(find "$root" -maxdepth 1 -type f -name 'ctt-prod-*.dump.age' -print0)
    [ "$found" -gt 0 ] || echo 'no verified offsite dumps'
    ;;
esac
