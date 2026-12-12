#!/usr/bin/env bash
# Check a pull request's title, body headings and checklist before review.
#
# The contract is the one in .github/pull_request_template.md:
#   - the title is a descriptive sentence, not a Conventional `type(scope):`
#     prefix; `release:` and `hotfix:` are accepted only when the pull request
#     itself is one, from a `release/*` or `hotfix/*` branch of this repository;
#   - the body carries Summary, Verification, Residual risk and Checklist;
#   - every checklist item is checked, and an item marked N/A says why.
#
# The exemption is a short allowlist, not every `[bot]` login: Renovate and
# Dependabot write their own title and body and cannot fill the human template.
# A bot outside the list, and every user account, is judged against the human
# contract; add a login here only after confirming its body cannot use the
# template.
#
# Reads a pull_request event payload (--event) so the workflow can judge the
# request without checking out the pull request, or explicit values for local
# use. Exit 0 when the contract holds or the author is a bot, 1 when it does
# not, 2 on a usage or input error.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/check-pr-contract.sh --event <payload.json>
       scripts/check-pr-contract.sh --title <title> --body-file <path> [options]

Judge a pull request title, body headings and checklist.

Options:
  --event <path>          GitHub pull_request event payload (read with jq)
  --title <title>         pull request title
  --body <text>           pull request body
  --body-file <path>      pull request body from a file
  --head-ref <ref>        head branch, used to allow release:/hotfix:
  --head-repo <owner/repo> head repository
  --base-repo <owner/repo> base repository
  --author-type <type>    User or Bot
  --author-login <login>  author login, for the bot skip message
  --number <n>            pull request number, for messages
  -h, --help              show this help

The event payload's fields are used unless an explicit option overrides them.
EOF
}

die() {
  printf 'pr-contract: ERROR — %s\n' "$1" >&2
  exit 2
}

event_path=
title_opt= title_given=0
body_opt= body_given=0
body_file= body_file_given=0
head_ref_opt= head_ref_given=0
head_repo_opt= head_repo_given=0
base_repo_opt= base_repo_given=0
author_type_opt= author_type_given=0
author_login_opt= author_login_given=0
number_opt= number_given=0

while [ $# -gt 0 ]; do
  case "$1" in
    --event)
      [ $# -ge 2 ] || die '--event needs a path'
      event_path=$2; shift 2 ;;
    --title)
      [ $# -ge 2 ] || die '--title needs a value'
      title_opt=$2; title_given=1; shift 2 ;;
    --body)
      [ $# -ge 2 ] || die '--body needs a value'
      body_opt=$2; body_given=1; shift 2 ;;
    --body-file)
      [ $# -ge 2 ] || die '--body-file needs a path'
      body_file=$2; body_file_given=1; shift 2 ;;
    --head-ref)
      [ $# -ge 2 ] || die '--head-ref needs a value'
      head_ref_opt=$2; head_ref_given=1; shift 2 ;;
    --head-repo)
      [ $# -ge 2 ] || die '--head-repo needs a value'
      head_repo_opt=$2; head_repo_given=1; shift 2 ;;
    --base-repo)
      [ $# -ge 2 ] || die '--base-repo needs a value'
      base_repo_opt=$2; base_repo_given=1; shift 2 ;;
    --author-type)
      [ $# -ge 2 ] || die '--author-type needs a value'
      author_type_opt=$2; author_type_given=1; shift 2 ;;
    --author-login)
      [ $# -ge 2 ] || die '--author-login needs a value'
      author_login_opt=$2; author_login_given=1; shift 2 ;;
    --number)
      [ $# -ge 2 ] || die '--number needs a value'
      number_opt=$2; number_given=1; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

if [ "$body_given" -eq 1 ] && [ "$body_file_given" -eq 1 ]; then
  die 'use --body or --body-file, not both'
fi

title= body= head_ref= head_repo= base_repo=
author_type= author_login= pr_number=

if [ -n "$event_path" ]; then
  [ -r "$event_path" ] || die "cannot read event payload: $event_path"
  command -v jq >/dev/null 2>&1 || die 'jq is required to read --event'
  jq -e '.pull_request' "$event_path" >/dev/null 2>&1 ||
    die "not a pull_request event payload: $event_path"
  title=$(jq -r '.pull_request.title // ""' "$event_path")
  body=$(jq -r '.pull_request.body // ""' "$event_path")
  head_ref=$(jq -r '.pull_request.head.ref // ""' "$event_path")
  head_repo=$(jq -r '.pull_request.head.repo.full_name // ""' "$event_path")
  base_repo=$(jq -r '.pull_request.base.repo.full_name // ""' "$event_path")
  author_type=$(jq -r '.pull_request.user.type // ""' "$event_path")
  author_login=$(jq -r '.pull_request.user.login // ""' "$event_path")
  pr_number=$(jq -r '.pull_request.number // ""' "$event_path")
fi

if [ "$title_given" -eq 1 ]; then title=$title_opt; fi
if [ "$body_file_given" -eq 1 ]; then
  [ -r "$body_file" ] || die "cannot read body file: $body_file"
  body=$(cat "$body_file")
elif [ "$body_given" -eq 1 ]; then
  body=$body_opt
fi
if [ "$head_ref_given" -eq 1 ]; then head_ref=$head_ref_opt; fi
if [ "$head_repo_given" -eq 1 ]; then head_repo=$head_repo_opt; fi
if [ "$base_repo_given" -eq 1 ]; then base_repo=$base_repo_opt; fi
if [ "$author_type_given" -eq 1 ]; then author_type=$author_type_opt; fi
if [ "$author_login_given" -eq 1 ]; then author_login=$author_login_opt; fi
if [ "$number_given" -eq 1 ]; then pr_number=$number_opt; fi

author_type_lc=$(printf '%s' "$author_type" | tr '[:upper:]' '[:lower:]')
is_bot=0
if [ "$author_type_lc" = "bot" ]; then
  case "$author_login" in
    'renovate[bot]' | 'dependabot[bot]') is_bot=1 ;;
  esac
fi
if [ "$is_bot" -eq 1 ]; then
  if [ -n "$pr_number" ]; then
    printf 'pr-contract: SKIP — #%s is bot-authored (%s); the human title and checklist contract does not apply\n' \
      "$pr_number" "${author_login:-unknown bot}"
  else
    printf 'pr-contract: SKIP — bot-authored pull request (%s); the human title and checklist contract does not apply\n' \
      "${author_login:-unknown bot}"
  fi
  exit 0
fi

failures=0
fail() {
  printf 'pr-contract: FAIL — %s\n' "$1" >&2
  failures=$((failures + 1))
}

title=$(printf '%s' "$title" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
if [ -z "$title" ]; then
  fail 'the title is empty'
else
  # A Conventional prefix is a word or word(scope) followed by `:` and a space
  # (or the end of the title). `https://…` is not a prefix: a slash follows the
  # colon, and a title that starts with a URL fails the sentence checks below.
  prefix_re='^[A-Za-z][A-Za-z0-9._-]*(\([^)]*\))?!?:([[:space:]]|$)'
  if [[ $title =~ $prefix_re ]]; then
    prefix=${BASH_REMATCH[0]}
    prefix=${prefix%%:*}
    case "$prefix" in
      release | hotfix)
        rest=${title#*:}
        rest=$(printf '%s' "$rest" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        if [[ $head_ref != "$prefix/"* ]]; then
          fail "the title uses '$prefix:' but the head branch is '${head_ref:-unknown}', not '$prefix/…'"
        fi
        if [ -n "$base_repo" ] && [ "$head_repo" != "$base_repo" ]; then
          fail "the title uses '$prefix:' but the head repository is '${head_repo:-unknown}', not this repository; a fork is not a $prefix"
        fi
        if [ -z "$rest" ]; then
          fail "the title uses '$prefix:' with nothing after it"
        elif ! [[ $rest =~ [[:alnum:]] ]]; then
          fail "the title uses '$prefix:' but the remainder is not descriptive"
        fi
        ;;
      *)
        fail "the title starts with the Conventional prefix '$prefix:'; pull request titles are descriptive sentences"
        ;;
    esac
  else
    first=${title:0:1}
    if ! [[ $first =~ [A-Z0-9] ]]; then
      fail 'the title must start with a capital letter or a digit'
    fi
    if ! [[ $title =~ [[:space:]] ]]; then
      fail 'the title must be a sentence, not a single word'
    fi
  fi
fi

# Normalise CRLF so headings written on Windows match the template, then drop
# fenced code and HTML comments: a body may quote the template or a command
# without its quoted text counting as a heading or a checklist item. A fence
# closes only with the same character and at least the opening run length, so a
# shorter run (or the other fence character) inside it is content, not a close.
body=${body//$'\r'/}
body_normalised=$(printf '%s\n' "$body" | sed 's/[[:space:]]*$//')
body_contract=$(printf '%s\n' "$body_normalised" | awk '
  function opening_fence(s,   indent, rest) {
    indent = match(s, /^[ ]*/) ? RLENGTH : 0
    if (indent > 3) return ""
    rest = substr(s, indent + 1)
    if (match(rest, /^(```+|~~~+)/)) return substr(rest, RSTART, RLENGTH)
    return ""
  }
  function closing_fence(s,   indent, rest, run) {
    indent = match(s, /^[ ]*/) ? RLENGTH : 0
    if (indent > 3) return ""
    rest = substr(s, indent + 1)
    if (match(rest, /^(```+|~~~+)[[:space:]]*$/)) {
      run = substr(rest, RSTART, RLENGTH)
      sub(/[[:space:]]+$/, "", run)
      return run
    }
    return ""
  }
  function strip_comments(line,   out, start, rest, end) {
    out = ""
    while (1) {
      start = index(line, "<!--")
      if (start == 0) { out = out line; break }
      out = out substr(line, 1, start - 1)
      rest = substr(line, start + 4)
      end = index(rest, "-->")
      if (end == 0) { in_comment = 1; break }
      line = substr(rest, end + 3)
    }
    return out
  }
  {
    if (fence_char != "") {
      run = closing_fence($0)
      if (run != "" && substr(run, 1, 1) == fence_char && length(run) >= fence_len) {
        fence_char = ""; fence_len = 0
      }
      next
    }
    line = $0
    if (in_comment) {
      pos = index(line, "-->")
      if (pos == 0) next
      line = substr(line, pos + 3)
      in_comment = 0
    }
    out = strip_comments(line)
    sub(/[[:space:]]+$/, "", out)
    run = opening_fence(out)
    if (run != "") {
      fence_char = substr(run, 1, 1)
      fence_len = length(run)
      next
    }
    print out
  }
')

for heading in 'Summary' 'Verification' 'Residual risk' 'Checklist'; do
  if ! printf '%s\n' "$body_contract" | grep -Fxq -- "## $heading"; then
    fail "the body is missing the '## $heading' section"
  fi
done

# GitHub task lists use `-`, `*` or `+`, and an ordered `1.` or `1)` marker.
task_item='^[ ]{0,3}([-*+]|[0-9]+[.)])[[:space:]]+'
unchecked_re="${task_item}\[[[:space:]]*\]([[:space:]]|$)"
while IFS= read -r entry; do
  fail "unchecked checklist item: $entry"
done < <(printf '%s\n' "$body_contract" | grep -E -- "$unchecked_re" || true)

# Only the Checklist section counts: a checked item under another heading does
# not satisfy the contract. The section starts at `## Checklist` and ends at the
# next `## ` heading.
checklist_section=$(printf '%s\n' "$body_contract" | awk '
  $0 == "## Checklist" { in_section = 1; next }
  in_section && /^## / { in_section = 0 }
  in_section { print }
')
checked_re="${task_item}\[[xX]\]"
checked_count=$(printf '%s\n' "$checklist_section" | grep -cE -- "$checked_re" || true)
if [ "$checked_count" -eq 0 ]; then
  fail 'the checklist has no checked items'
fi

# An N/A item is still a checked item; the reason is what keeps it from hiding
# a gate that was skipped. Accept `N/A — reason`, `N/A - reason`, `N/A: reason`
# and `N/A (reason)`, in any case.
while IFS= read -r line; do
  if printf '%s' "$line" | grep -Eqi -- 'n/a'; then
    if ! printf '%s' "$line" | grep -Eqi -- 'n/a[[:space:]]*(—|–|-|:)[[:space:]]*[^[:space:]]' &&
      ! printf '%s' "$line" | grep -Eqi -- 'n/a[[:space:]]*\([^)]*[^[:space:])][^)]*\)'; then
      fail "the checked N/A item gives no reason: $line"
    fi
  fi
done < <(printf '%s\n' "$body_contract" | grep -E -- "$checked_re" || true)

if [ "$failures" -gt 0 ]; then
  suffix=s
  if [ "$failures" -eq 1 ]; then suffix=; fi
  printf 'pr-contract: FAILED (%d problem%s)\n' "$failures" "$suffix" >&2
  exit 1
fi

printf 'pr-contract: OK — %s\n' "$title"
