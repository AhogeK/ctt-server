#!/usr/bin/env bash
# Scan text for deployment-fact classes without printing the matched values.
# Output is "class<TAB>file:line"; exit 1 when any class is found.
set -uo pipefail

cd "$(git rev-parse --show-toplevel 2>/dev/null || pwd)"

mode="files"
base=""
files=()

usage() {
  cat <<'EOF'
Usage: scripts/check-deployment-facts.sh [--staged] [--base REF] [FILE ...]

Classes: credential-token, chat-id, home-path, public-ip.
The script never prints matched values, only class and file:line.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --staged) mode="staged"; shift ;;
    --base)
      [ $# -ge 2 ] || { echo "--base needs a ref" >&2; exit 2; }
      base=$2; mode="base"; shift 2 ;;
    --base=*)
      base=${1#*=}; mode="base"; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; mode="files"; files+=("$@"); break ;;
    *) mode="files"; files+=("$@"); break ;;
  esac
done

diff_lines() {
  git diff "$@" -U0 -- . | awk '
    /^\+\+\+ b\// { file=substr($0,7); sub(/\t.*$/, "", file); next }
    /^@@ / {
      if (match($0, /\+[0-9]+/)) {
        token=substr($0, RSTART, RLENGTH)
        lineno=substr(token, 2)+0
      }
      next
    }
    /^\+/ && !/^\+\+\+/ {
      printf "%s\t%d\t%s\n", file, lineno, substr($0,2)
      lineno++
    }
  '
}

emit_files() {
  local file
  for file in "$@"; do
    [ -f "$file" ] || continue
    grep -Iq . "$file" || continue
    awk -v f="$file" '{ printf "%s\t%d\t%s\n", f, NR, $0 }' "$file"
  done
}

emit() {
  if [ "$mode" = "staged" ]; then
    diff_lines --cached
  elif [ "$mode" = "base" ]; then
    git rev-parse --verify --quiet "${base}^{commit}" >/dev/null || {
      echo "unknown base ref: $base" >&2
      exit 2
    }
    diff_lines "$base...HEAD"
    diff_lines
    diff_lines --cached
    untracked=()
    while IFS= read -r file; do untracked+=("$file"); done < <(git ls-files --others --exclude-standard)
    emit_files ${untracked[@]+"${untracked[@]}"}
  else
    if [ ${#files[@]} -eq 0 ]; then
      while IFS= read -r file; do files+=("$file"); done < <(git ls-files)
    fi
    emit_files ${files[@]+"${files[@]}"}
  fi
}

scan() {
  awk '
    function report(kind, file, line) {
      printf "%s\t%s:%d\n", kind, file, line
      count++
    }
    function ip_special(a,b,c,d) {
      if (a == 10 || a == 127 || a == 0 || a == 255) return 1
      if (a == 169 && b == 254) return 1
      if (a == 172 && b >= 16 && b <= 31) return 1
      if (a == 192 && b == 168) return 1
      if (a == 100 && b >= 64 && b <= 127) return 1
      if (a == 192 && b == 0 && (c == 0 || c == 2)) return 1
      if (a == 198 && b == 51 && c == 100) return 1
      if (a == 203 && b == 0 && c == 113) return 1
      if (a == 1 && b == 1 && c == 1 && d == 1) return 1
      if (a == 8 && b == 8 && c == 8 && d == 8) return 1
      if (a == 9 && b == 9 && c == 9 && d == 9) return 1
      return 0
    }
    {
      sep1=index($0, "\t")
      sep2=index(substr($0, sep1+1), "\t")+sep1
      file=substr($0, 1, sep1-1)
      line=substr($0, sep1+1, sep2-sep1-1)+0
      text=substr($0, sep2+1)
      lower=tolower(text)

      if (text ~ /AGE-SECRET-KEY-[A-Za-z0-9_-]+/ ||
          text ~ /ghp_[A-Za-z0-9]{20,}/ ||
          text ~ /github_pat_[A-Za-z0-9_]{20,}/ ||
          text ~ /xox[baprs]-[A-Za-z0-9-]{10,}/ ||
          text ~ /[0-9]{8,12}:AA[A-Za-z0-9_-]{30,}/)
        report("credential-token", file, line)

      if (lower ~ /chat[ _-]?id[^[:alnum:]_]*-?[0-9]{7,}/)
        report("chat-id", file, line)

      probe=text
      while (match(probe, /(^|[^\/A-Za-z0-9_.-])\/(Users|home)\/[A-Za-z0-9._-]+/)) {
        path=substr(probe, RSTART, RLENGTH)
        sub(/^[^\/]*/, "", path)
        n=split(path, parts, "/")
        name=parts[n]
        if (name != "cttbackup" && name != "runner" && name != "node" &&
            name != "postgres" && name != "root" && name != "ubuntu" &&
            name != "example" && name != "user")
          report("home-path", file, line)
        probe=substr(probe, RSTART+RLENGTH)
      }

      probe=text
      while (match(probe, /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+([^0-9A-Za-z._-]|$)/)) {
        prefix=substr(probe, 1, RSTART-1)
        ip=substr(probe, RSTART, RLENGTH)
        sub(/[^0-9.].*$/, "", ip)
        java_update=(ip ~ /^[0-9]+\.0\.[0-9]+\.[0-9]+$/)
        if (tolower(prefix) !~ /version[=: "]*$/ &&
            tolower(prefix) !~ /(jdk|adoptium|temurin|java)[^0-9]*$/ &&
            !(java_update && tolower(prefix) ~ /(jdk|adoptium|temurin|java|version)/)) {
          split(ip, octet, ".")
          if (!ip_special(octet[1]+0, octet[2]+0, octet[3]+0, octet[4]+0))
            report("public-ip", file, line)
        }
        probe=substr(probe, RSTART+RLENGTH)
      }
    }
    END { printf "__COUNT__\t%d\n", count }
  '
}

result=$(emit | scan) || exit 2
count=$(printf '%s\n' "$result" | awk -F '\t' '$1 == "__COUNT__" { print $2; exit }')
printf '%s\n' "$result" | awk -F '\t' '$1 != "__COUNT__" { print }'
[ "${count:-0}" -eq 0 ]
