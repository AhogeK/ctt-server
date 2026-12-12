#!/usr/bin/env bash
# Offline cases for the pull request contract checker and the wiring around it.
#
# A bad title, an unchecked box, an N/A item with no reason and a missing
# heading each have a case here; so does the bot exemption. The static half
# pins the workflow to the safe design: the base branch is checked out, never
# the pull request's head, and the job has no secret and read-only permissions.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
checker="$root/scripts/check-pr-contract.sh"
workflow="$root/.github/workflows/pr-contract.yml"
template="$root/.github/pull_request_template.md"

checks=0
failures=0
pass() { checks=$((checks + 1)); }
fail_case() {
  printf 'FAIL: %s — %s\n' "$1" "$2" >&2
  checks=$((checks + 1))
  failures=$((failures + 1))
}

fixture=$(mktemp -d "${TMPDIR:-/tmp}/pr-contract-test.XXXXXX")
trap 'rm -rf "$fixture"' EXIT

body_ok=$(cat <<'BODY'
## Summary

Add a machine-checked pull request contract.

Closes #140

## Verification

```text
./scripts/tests/check-pr-contract-test.sh
```

## Residual risk

None.

## Checklist

- [x] My code follows the project's style guidelines (`./gradlew spotlessCheck` passes)
- [x] I have performed a self-review of my code
- [x] I have made corresponding changes to the documentation
- [x] My changes generate no new warnings
- [x] I have added tests that prove the change works
- [x] New and existing unit tests pass locally (`./gradlew test`)
- [x] Test coverage is maintained or improved (`./gradlew jacocoTestReport`)
BODY
)

body_unchecked=$(printf '%s\n' "$body_ok" |
  sed 's/^- \[x\] New and existing unit tests/- [ ] New and existing unit tests/')
body_na=$(printf '%s\n' "$body_ok" |
  sed 's|^- \[x\] New and existing unit tests.*|- [x] New and existing unit tests — N/A — scripts-only change, no Java code touched|')
body_na_no_reason=$(printf '%s\n' "$body_ok" |
  sed 's|^- \[x\] New and existing unit tests.*|- [x] New and existing unit tests — N/A|')
body_missing=$(cat <<'BODY'
## Summary

Only a summary.

## Checklist

- [x] Self-reviewed
BODY
)
body_checked_outside_checklist=$(cat <<'BODY'
## Summary

- [x] A checked item outside the checklist does not count.

## Verification

x

## Residual risk

None.

## Checklist

No items yet.
BODY
)
body_checked_in_checklist=$(cat <<'BODY'
## Summary

- [x] A checked item outside the checklist does not count.

## Verification

x

## Residual risk

None.

## Checklist

- [x] Self-reviewed
BODY
)
body_no_items=$(cat <<'BODY'
## Summary

A summary.

## Verification

```text
none
```

## Residual risk

None.

## Checklist

No items yet.
BODY
)
body_fenced_quote=$(cat <<'BODY'
## Summary

The checker ignores a fenced example:

```text
- [ ] quoted template item
## Verification
```

## Verification

```text
./scripts/tests/check-pr-contract-test.sh
```

## Residual risk

None.

## Checklist

- [x] Self-reviewed
BODY
)
body_all_fenced=$(cat <<'BODY'
## Summary

A summary.

## Verification

```text
none
```

## Residual risk

None.

## Checklist

```text
- [x] hidden inside a code block
```
BODY
)
body_fence_length=$(cat <<'BODY'
## Summary

A four-backtick fence contains a three-backtick run:

````text
```
- [ ] inside the outer fence
```
````

## Verification

x

## Residual risk

None.

## Checklist

- [x] Self-reviewed
BODY
)
body_fence_char=$(cat <<'BODY'
## Summary

A tilde fence contains a backtick run:

~~~text
```
- [ ] inside the tilde fence
```
~~~

## Verification

x

## Residual risk

None.

## Checklist

- [x] Self-reviewed
BODY
)
body_commented_check=$(cat <<'BODY'
## Summary

x

## Verification

x

## Residual risk

None.

## Checklist

- [x] Self-reviewed

<!--
- [ ] commented-out template item
-->
BODY
)
body_commented_heading=$(cat <<'BODY'
<!--
## Summary
-->

## Verification

x

## Residual risk

None.

## Checklist

- [x] Self-reviewed
BODY
)
body_plus_bullet=$(cat <<'BODY'
## Summary

x

## Verification

x

## Residual risk

None.

## Checklist

+ [x] Self-reviewed
+ [x] Tests added
BODY
)
body_star_bullet=$(cat <<'BODY'
## Summary

x

## Verification

x

## Residual risk

None.

## Checklist

* [x] Self-reviewed
BODY
)
body_ordered_bullet=$(cat <<'BODY'
## Summary

x

## Verification

x

## Residual risk

None.

## Checklist

1. [x] Self-reviewed
2) [x] Tests added
BODY
)
body_ordered_unchecked=$(cat <<'BODY'
## Summary

x

## Verification

x

## Residual risk

None.

## Checklist

- [x] Self-reviewed
2. [ ] Ordered item not done
BODY
)
body_plus_unchecked=$(cat <<'BODY'
## Summary

x

## Verification

x

## Residual risk

None.

## Checklist

- [x] Self-reviewed
+ [ ] Plus item not done
BODY
)

case_no=0
last_output=
run_case() {
  local label=$1 expected=$2 title=$3 body=$4 head_ref=$5
  local author_type=${6:-} author_login=${7:-}
  local head_repo=${8:-AhogeK/ctt-server} base_repo=${9:-AhogeK/ctt-server}
  local body_file output status
  case_no=$((case_no + 1))
  body_file="$fixture/body-$case_no.md"
  printf '%s\n' "$body" >"$body_file"
  if output=$("$checker" \
    --title "$title" \
    --body-file "$body_file" \
    --head-ref "$head_ref" \
    --head-repo "$head_repo" \
    --base-repo "$base_repo" \
    --author-type "$author_type" \
    --author-login "$author_login" 2>&1); then
    status=0
  else
    status=$?
  fi
  last_output=$output
  if [ "$status" -ne "$expected" ]; then
    fail_case "$label" "exit $status, expected $expected: $output"
    return
  fi
  pass
}

expect_output() {
  local label=$1 needle=$2
  if printf '%s' "$last_output" | grep -Fq -- "$needle"; then
    pass
  else
    fail_case "$label" "output does not contain [$needle]: $last_output"
  fi
}

# --- title contract -------------------------------------------------------

run_case 'descriptive title' 0 \
  'Add a machine-checked pull request contract' "$body_ok" feature/pr-contract-gates
run_case 'Conventional title' 1 \
  'feat(scope): add a machine-checked pull request contract' "$body_ok" feature/pr-contract-gates
expect_output 'Conventional title names the prefix' "Conventional prefix 'feat(scope):'"
run_case 'bare Conventional type' 1 \
  'docs: update the pull request policy' "$body_ok" docs/pr-policy
expect_output 'bare Conventional type is named' "Conventional prefix 'docs:'"
run_case 'single-word title' 1 'Add' "$body_ok" feature/pr-contract-gates
expect_output 'single-word title is named' 'must be a sentence'
run_case 'lower-case title' 1 \
  'add a machine-checked pull request contract' "$body_ok" feature/pr-contract-gates
expect_output 'lower-case title is named' 'capital letter or a digit'
run_case 'empty title' 1 '' "$body_ok" feature/pr-contract-gates
expect_output 'empty title is named' 'the title is empty'

# `release:` and `hotfix:` belong to the branch they name, in this repository.
run_case 'release prefix on a feature branch' 1 \
  'release: 0.126.0' "$body_ok" feature/pr-contract-gates
expect_output 'release prefix on a feature branch is named' "not 'release/…'"
run_case 'release prefix on a release branch' 0 \
  'release: 0.126.0' "$body_ok" release/0.126.0
run_case 'release prefix from a fork' 1 \
  'release: 0.126.0' "$body_ok" release/0.126.0 '' '' someone/ctt-server
expect_output 'release prefix from a fork is named' 'a fork is not a release'
run_case 'hotfix prefix on a hotfix branch' 0 \
  'hotfix: keep the refresh token out of the success fragment' "$body_ok" hotfix/0.125.3-token
run_case 'hotfix prefix on a feature branch' 1 \
  'hotfix: keep the refresh token out of the success fragment' "$body_ok" feature/token
run_case 'release prefix with nothing after it' 1 \
  'release:' "$body_ok" release/0.126.0
run_case 'descriptive release title' 0 \
  'Release 0.126.0 and close the P7 plan ledger' "$body_ok" release/0.126.0

# --- body contract --------------------------------------------------------

run_case 'unchecked item' 1 \
  'Add a machine-checked pull request contract' "$body_unchecked" feature/pr-contract-gates
expect_output 'unchecked item is named' 'unchecked checklist item'
run_case 'N/A with a reason' 0 \
  'Add a machine-checked pull request contract' "$body_na" feature/pr-contract-gates
run_case 'N/A without a reason' 1 \
  'Add a machine-checked pull request contract' "$body_na_no_reason" feature/pr-contract-gates
expect_output 'N/A without a reason is named' 'gives no reason'
run_case 'missing headings' 1 \
  'Add a machine-checked pull request contract' "$body_missing" feature/pr-contract-gates
expect_output 'missing Verification is named' "missing the '## Verification' section"
expect_output 'missing Residual risk is named' "missing the '## Residual risk' section"
run_case 'checklist with no items' 1 \
  'Add a machine-checked pull request contract' "$body_no_items" feature/pr-contract-gates
expect_output 'empty checklist is named' 'no checked items'
run_case 'checked item outside the checklist' 1 \
  'Add a machine-checked pull request contract' "$body_checked_outside_checklist" feature/pr-contract-gates
expect_output 'checked item outside the checklist is named' 'no checked items'
run_case 'checked item inside the checklist' 0 \
  'Add a machine-checked pull request contract' "$body_checked_in_checklist" feature/pr-contract-gates
run_case 'fenced quotation is ignored' 0 \
  'Add a machine-checked pull request contract' "$body_fenced_quote" feature/pr-contract-gates
run_case 'checklist inside a fence is not a checklist' 1 \
  'Add a machine-checked pull request contract' "$body_all_fenced" feature/pr-contract-gates
expect_output 'fenced checklist is not counted' 'no checked items'
run_case 'fence run length is respected' 0 \
  'Add a machine-checked pull request contract' "$body_fence_length" feature/pr-contract-gates
run_case 'fence character is respected' 0 \
  'Add a machine-checked pull request contract' "$body_fence_char" feature/pr-contract-gates
run_case 'HTML comments are stripped' 0 \
  'Add a machine-checked pull request contract' "$body_commented_check" feature/pr-contract-gates
run_case 'a commented heading is not a section' 1 \
  'Add a machine-checked pull request contract' "$body_commented_heading" feature/pr-contract-gates
expect_output 'commented heading is named' "missing the '## Summary' section"
run_case 'plus-bullet checklist' 0 \
  'Add a machine-checked pull request contract' "$body_plus_bullet" feature/pr-contract-gates
run_case 'star-bullet checklist' 0 \
  'Add a machine-checked pull request contract' "$body_star_bullet" feature/pr-contract-gates
run_case 'ordered checklist' 0 \
  'Add a machine-checked pull request contract' "$body_ordered_bullet" feature/pr-contract-gates
run_case 'ordered unchecked item' 1 \
  'Add a machine-checked pull request contract' "$body_ordered_unchecked" feature/pr-contract-gates
expect_output 'ordered unchecked item is named' 'unchecked checklist item'
run_case 'plus unchecked item' 1 \
  'Add a machine-checked pull request contract' "$body_plus_unchecked" feature/pr-contract-gates
expect_output 'plus unchecked item is named' 'unchecked checklist item'

# --- bot exemption --------------------------------------------------------

run_case 'bot exemption' 0 \
  'chore(deps): update the Gradle and Spring group' 'Generated by Renovate; no human template.' \
  renovate/gradle-and-spring Bot 'renovate[bot]'
expect_output 'bot exemption is explicit' 'SKIP'
run_case 'second allowlisted bot is exempt' 0 \
  'chore(deps): update the Gradle and Spring group' '' \
  dependabot/gradle Bot 'dependabot[bot]'
expect_output 'second allowlisted bot is explicit' 'SKIP'
run_case 'bot outside the allowlist is not exempt' 1 \
  'chore(deps): update the Gradle and Spring group' "$body_ok" feature/deps Bot 'custom[bot]'
run_case 'human with a bad title is not exempt' 1 \
  'chore(deps): update the Gradle and Spring group' "$body_ok" feature/deps '' 'ahogek'

# --- event payload --------------------------------------------------------

if command -v jq >/dev/null 2>&1; then
  event="$fixture/event.json"
  jq -n --arg body "$body_ok" '{
    pull_request: {
      number: 141,
      title: "Add a machine-checked pull request contract",
      body: $body,
      head: {ref: "feature/pr-contract-gates", repo: {full_name: "AhogeK/ctt-server"}},
      base: {ref: "develop", repo: {full_name: "AhogeK/ctt-server"}},
      user: {type: "User", login: "AhogeK"}
    }
  }' >"$event"
  if output=$("$checker" --event "$event" 2>&1); then status=0; else status=$?; fi
  last_output=$output
  if [ "$status" -eq 0 ]; then pass; else fail_case 'event payload' "exit $status: $output"; fi

  jq '.pull_request.user = {type: "Bot", login: "renovate[bot]"}
      | .pull_request.title = "chore(deps): update the Gradle and Spring group"
      | .pull_request.body = ""' "$event" >"$fixture/event-bot.json"
  if output=$("$checker" --event "$fixture/event-bot.json" 2>&1); then status=0; else status=$?; fi
  last_output=$output
  if [ "$status" -eq 0 ]; then pass; else fail_case 'bot event payload' "exit $status: $output"; fi
  expect_output 'bot event payload is explicit' 'SKIP'
else
  fail_case 'event payload' 'jq is required for --event and is not installed'
fi

# --- static wiring --------------------------------------------------------

for heading in '## Summary' '## Verification' '## Residual risk' '## Checklist'; do
  if grep -Fxq -- "$heading" "$template"; then pass; else fail_case 'template headings' "missing [$heading]"; fi
done
if grep -Fq -- 'N/A — <reason>' "$template"; then
  pass
else
  fail_case 'template N/A guidance' 'the template does not require a reason for N/A'
fi

if grep -Fq 'pull_request_target:' "$workflow"; then pass; else fail_case 'workflow trigger' 'not pull_request_target'; fi
if grep -Fq 'types: [opened, edited, reopened, synchronize]' "$workflow"; then
  pass
else
  fail_case 'workflow actions' 'the trigger does not cover opened, edited, reopened and synchronize'
fi
if grep -Fq 'contents: read' "$workflow"; then pass; else fail_case 'workflow permissions' 'contents: read is missing'; fi
if grep -Fq 'ref: ${{ github.event.pull_request.base.sha }}' "$workflow"; then
  pass
else
  fail_case 'workflow checkout' 'the base commit is not checked out explicitly'
fi
if grep -Fq 'persist-credentials: false' "$workflow"; then
  pass
else
  fail_case 'workflow checkout' 'persist-credentials is not disabled'
fi
if grep -Fq -- '--event "$GITHUB_EVENT_PATH"' "$workflow"; then
  pass
else
  fail_case 'workflow invocation' 'the checker does not read the event payload'
fi
if grep -Fq 'head.sha' "$workflow"; then
  fail_case 'workflow safety' 'the pull request head commit is referenced'
else
  pass
fi
if grep -Eq '^[[:space:]]*pull_request:' "$workflow"; then
  fail_case 'workflow safety' 'a pull_request trigger is present beside pull_request_target'
else
  pass
fi
if grep -Fq '${{ secrets.' "$workflow"; then
  fail_case 'workflow safety' 'the workflow references a secret'
else
  pass
fi

if [ "$failures" -gt 0 ]; then
  printf 'pr-contract-test: FAILED (%d of %d checks)\n' "$failures" "$checks" >&2
  exit 1
fi
printf 'pr-contract-test: PASS (%d checks)\n' "$checks"
