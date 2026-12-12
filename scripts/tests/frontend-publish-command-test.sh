#!/usr/bin/env bash
# Check the documented frontend publish command: the remote half of rsync must
# run under sudo so it can write the root-owned destination. The command is read
# from the runbook and executed with a stub rsync; no files move and no host is
# contacted.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

runbook=docs/ops-runbook.md
fail() {
    printf 'frontend-publish-command: FAIL %s\n' "$1" >&2
    exit 1
}

command=$(
    awk '
        /^## Publishing the web frontend$/ { chapter=1; next }
        /^## / { chapter=0 }
        chapter && /^rsync / { print; exit }
    ' "$runbook"
)
[ -n "$command" ] || fail "no rsync command in the publishing chapter"
command=${command//<access-host>/access.example}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
cat >"$work/bin/rsync" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$RSYNC_ARGV_LOG"
EOF
chmod +x "$work/bin/rsync"

# This shell exposes rsync as a builtin that shadows PATH; call the stub by
# path while leaving every documented argument, including its quoting, intact.
stub_command=${command/#rsync/$work/bin/rsync}
RSYNC_ARGV_LOG="$work/argv" bash -c "$stub_command"

argv=()
while IFS= read -r arg; do argv+=("$arg"); done <"$work/argv"
expected=(-az --delete '--rsync-path=sudo rsync' dist/ access.example:/var/www/ctt.ahogek.com/)
[ "${#argv[@]}" -eq "${#expected[@]}" ] ||
    fail "expected ${#expected[@]} rsync arguments, got ${#argv[@]}"
for ((i = 0; i < ${#expected[@]}; i++)); do
    [ "${argv[i]}" = "${expected[i]}" ] ||
        fail "argument $i was '${argv[i]}', expected '${expected[i]}'"
done

printf 'frontend-publish-command: PASS\n'
