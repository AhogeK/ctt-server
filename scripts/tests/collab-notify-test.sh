#!/usr/bin/env bash
# Proves the collaboration notifier stays event-driven and sends safe messages.
#
# Offline: curl is replaced by a fake that records the request and applies the
# same form encoding the real `--data-urlencode` performs, so the test can show
# that a title with spaces, a newline and an ampersand arrives as one encoded
# field instead of being split by the shell.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
workflow="$root/.github/workflows/collab-notify.yml"
notifier="$root/scripts/ci/notify-collaboration.sh"
docs="$root/docs/ci.md"

checks=0
failures=0
pass() { checks=$((checks + 1)); }
fail_case() {
  printf 'FAIL: %s — %s\n' "$1" "$2" >&2
  checks=$((checks + 1))
  failures=$((failures + 1))
}

assert_contains() {
  if printf '%s' "$2" | grep -Fq -- "$3"; then pass; else fail_case "$1" "missing [$3]"; fi
}
assert_not_contains() {
  if printf '%s' "$2" | grep -Fq -- "$3"; then fail_case "$1" "unexpected [$3]"; else pass; fi
}
assert_file_lacks() {
  local label=$1 file=$2 pattern=$3
  if grep -Eq -- "$pattern" "$file"; then fail_case "$label" "matched [$pattern]"; else pass; fi
}

fixture=$(mktemp -d "${TMPDIR:-/tmp}/collab-notify-test.XXXXXX")
trap 'rm -rf "$fixture"' EXIT
fake_bin="$fixture/bin"
fake_args="$fixture/curl-args"
fake_payload="$fixture/curl-payload"
fake_stdin="$fixture/curl-stdin"
mkdir -p "$fake_bin"

cat > "$fake_bin/curl" <<'FAKE_CURL'
#!/usr/bin/env bash
# Records the request instead of sending it, encoding data the way curl does.
set -euo pipefail
: "${FAKE_CURL_ARGS:?}" "${FAKE_CURL_PAYLOAD:?}" "${FAKE_CURL_STDIN:?}"

urlencode() {
  local text=$1 encoded= char i
  local LC_ALL=C
  for ((i = 0; i < ${#text}; i++)); do
    char=${text:i:1}
    case "$char" in
      [A-Za-z0-9.~_-]) encoded+=$char ;;
      ' ') encoded+=+ ;;
      *) encoded+=$(printf '%%%02X' "'$char") ;;
    esac
  done
  printf '%s' "$encoded"
}

: > "$FAKE_CURL_PAYLOAD"
separator=
want_value=0
for argument in "$@"; do
  if [ "$want_value" = 1 ]; then
    name=${argument%%=*}
    value=${argument#*=}
    printf '%s%s=%s' "$separator" "$name" "$(urlencode "$value")" >> "$FAKE_CURL_PAYLOAD"
    separator='&'
    want_value=0
    continue
  fi
  printf '%s\n' "$argument" >> "$FAKE_CURL_ARGS"
  if [ "$argument" = "--data-urlencode" ]; then
    want_value=1
  fi
done
cat > "$FAKE_CURL_STDIN"
FAKE_CURL
chmod +x "$fake_bin/curl"

reset_fake() {
  rm -f "$fake_args" "$fake_payload" "$fake_stdin"
}

LAST_OUTPUT=
LAST_STATUS=
run_notifier() {
  local output status
  if output=$(env -i \
      PATH="$fake_bin:$PATH" \
      FAKE_CURL_ARGS="$fake_args" \
      FAKE_CURL_PAYLOAD="$fake_payload" \
      FAKE_CURL_STDIN="$fake_stdin" \
      "$@" "$notifier" 2>&1); then
    status=0
  else
    status=$?
  fi
  LAST_OUTPUT=$output
  LAST_STATUS=$status
}

fake_ran() {
  if [ -e "$fake_payload" ] || [ -e "$fake_args" ]; then pass; else fail_case "$1" 'curl was not called'; fi
}
fake_skipped() {
  if [ -e "$fake_payload" ] || [ -e "$fake_args" ]; then fail_case "$1" 'curl was called'; else pass; fi
}

collab_token=test-token
assert_no_token_leak() {
  local label=$1
  assert_not_contains "$label: token printed" "$LAST_OUTPUT" "$collab_token"
  if [ -e "$fake_payload" ]; then
    assert_not_contains "$label: token in payload" "$(cat "$fake_payload")" "$collab_token"
  else
    pass
  fi
  if [ -e "$fake_args" ]; then
    assert_not_contains "$label: token in arguments" "$(cat "$fake_args")" "$collab_token"
  else
    pass
  fi
}

if bash -n "$notifier"; then pass; else fail_case 'notifier parses' "$notifier"; fi

if ruby -ryaml -e '
  cfg = YAML.load_file(ARGV.fetch(0))
  on = cfg["on"] || cfg[true]
  abort "missing on block" unless on.is_a?(Hash)

  expected = {
    "pull_request" => %w[opened reopened ready_for_review review_requested closed],
    "issues" => %w[opened reopened closed labeled],
    "issue_comment" => %w[created],
    "pull_request_review" => %w[submitted]
  }
  extra = on.keys - expected.keys
  missing = expected.keys - on.keys
  abort "unexpected triggers #{extra.inspect}" unless extra.empty?
  abort "missing triggers #{missing.inspect}" unless missing.empty?
  expected.each do |event, types|
    actual = on.dig(event, "types")
    abort "#{event} types=#{actual.inspect}" unless actual.is_a?(Array) && actual.sort == types.sort
  end

  concurrency = cfg["concurrency"] || {}
  group = concurrency["group"].to_s
  %w[github.repository github.event.pull_request.number github.event.issue.number github.event_name].each do |part|
    abort "concurrency group lacks #{part}" unless group.include?(part)
  end
  abort "cancel-in-progress must be true" unless concurrency["cancel-in-progress"] == true
  abort "permissions must be contents: read" unless cfg["permissions"] == { "contents" => "read" }

  steps = cfg.dig("jobs", "notify", "steps")
  abort "the notify job has no steps" unless steps.is_a?(Array)
  notify = steps.find { |step| step["name"] == "Send the event to Telegram" }
  abort "the Telegram step is missing" unless notify
  expected_env = {
    "TELEGRAM_BOT_TOKEN" => "${{ secrets.TELEGRAM_BOT_TOKEN }}",
    "TELEGRAM_CHAT_ID" => "${{ secrets.TELEGRAM_CHAT_ID }}",
    "EVENT_NAME" => "${{ github.event_name }}",
    "EVENT_ACTION" => "${{ github.event.action }}",
    "REPOSITORY" => "${{ github.repository }}",
    "ACTOR" => "${{ github.actor }}",
    "SUBJECT_NUMBER" => "${{ github.event.pull_request.number || github.event.issue.number }}",
    "SUBJECT_TITLE" => "${{ github.event.pull_request.title || github.event.issue.title }}",
    "SUBJECT_URL" => "${{ github.event.pull_request.html_url || github.event.issue.html_url }}",
    "REVIEW_STATE" => "${{ github.event.review.state }}"
  }
  actual_env = notify["env"] || {}
  missing_env = expected_env.keys - actual_env.keys
  extra_env = actual_env.keys - expected_env.keys
  abort "notify env is missing #{missing_env.inspect}" unless missing_env.empty?
  abort "notify env has unexpected keys #{extra_env.inspect}" unless extra_env.empty?
  expected_env.each do |key, value|
    abort "notify env #{key}=#{actual_env[key].inspect}" unless actual_env[key] == value
  end
  abort "the step does not run the notifier" unless notify["run"].to_s.strip == "./scripts/ci/notify-collaboration.sh"
' "$workflow"; then
  pass
else
  fail_case 'workflow structure' 'triggers, concurrency or permissions do not match the contract'
fi

assert_file_lacks 'workflow does not call gh api' "$workflow" '(^|[^[:alnum:]_])gh[[:space:]](api|pr|issue|run)'
assert_file_lacks 'workflow is not scheduled' "$workflow" '^[[:space:]]*schedule:'
assert_file_lacks 'workflow does not duplicate run-failure notifications' "$workflow" '^[[:space:]]*workflow_run:'
assert_file_lacks 'workflow has no Projects trigger' "$workflow" 'projects'
assert_file_lacks 'workflow does not trace commands' "$workflow" 'set -x'
assert_file_lacks 'workflow does not print credentials' "$workflow" '(echo|printf|cat)[^#]*TELEGRAM_(BOT_TOKEN|CHAT_ID)'

assert_file_lacks 'notifier does not use eval' "$notifier" '(^|[^[:alnum:]_])eval[[:space:]]'
assert_file_lacks 'notifier does not require jq' "$notifier" '(^|[^[:alnum:]_])jq([[:space:]]|$)'
assert_file_lacks 'notifier does not call gh' "$notifier" '(^|[^[:alnum:]_])gh[[:space:]]'

docs_text=$(tr '\n' ' ' <"$docs")
for term in collab-notify.yml pull_request_review review_requested ready_for_review \
  issue_comment 'Projects v2' 'merge conflict' 'queued or in flight' \
  'already completed' 'base repository'; do
  assert_contains 'docs cover the event boundary' "$docs_text" "$term"
done

# Missing credentials: say so once, send nothing, succeed. A fork PR runs this way.
reset_fake
run_notifier \
  EVENT_NAME=pull_request EVENT_ACTION=opened REPOSITORY=acme/repo ACTOR=octocat \
  SUBJECT_NUMBER=1 SUBJECT_TITLE=Title SUBJECT_URL=https://github.test/acme/repo/pull/1
if [ "$LAST_STATUS" -eq 0 ]; then pass; else fail_case 'missing secrets exits 0' "exit=$LAST_STATUS"; fi
assert_contains 'missing secrets reports the gap' "$LAST_OUTPUT" 'not configured'
fake_skipped 'missing secrets sends nothing'

# Automation comments are noise; they are dropped before curl runs.
reset_fake
run_notifier \
  TELEGRAM_BOT_TOKEN=test-token TELEGRAM_CHAT_ID=test-chat \
  EVENT_NAME=issue_comment EVENT_ACTION=created REPOSITORY=acme/repo \
  ACTOR='github-actions[bot]' SUBJECT_NUMBER=9 SUBJECT_TITLE='Released' \
  SUBJECT_URL=https://github.test/acme/repo/pull/9
if [ "$LAST_STATUS" -eq 0 ]; then pass; else fail_case 'bot comment exits 0' "exit=$LAST_STATUS"; fi
assert_contains 'bot comment is skipped' "$LAST_OUTPUT" 'Skipping issue comment from github-actions[bot]'
fake_skipped 'bot comment sends nothing'
assert_no_token_leak 'bot comment'

# A pull request opened by automation is still collaboration.
reset_fake
run_notifier \
  TELEGRAM_BOT_TOKEN=test-token TELEGRAM_CHAT_ID=test-chat \
  EVENT_NAME=pull_request EVENT_ACTION=opened REPOSITORY=acme/repo \
  ACTOR='renovate[bot]' SUBJECT_NUMBER=2 SUBJECT_TITLE='Bump' \
  SUBJECT_URL=https://github.test/acme/repo/pull/2
fake_ran 'bot pull request is announced'
assert_no_token_leak 'bot pull request'

# A title with spaces, a newline and an ampersand stays one encoded field.
title=$'Title with spaces\nand a second & line'
reset_fake
run_notifier \
  TELEGRAM_BOT_TOKEN=test-token TELEGRAM_CHAT_ID=test-chat \
  EVENT_NAME=pull_request EVENT_ACTION=opened REPOSITORY=acme/repo ACTOR=octocat \
  SUBJECT_NUMBER=42 SUBJECT_TITLE="$title" \
  SUBJECT_URL=https://github.test/acme/repo/pull/42
if [ "$LAST_STATUS" -eq 0 ]; then pass; else fail_case 'pull request notification exits 0' "exit=$LAST_STATUS"; fi
payload=$(cat "$fake_payload")
assert_contains 'chat id is sent' "$payload" 'chat_id=test-chat'
assert_contains 'previews are disabled' "$payload" 'disable_web_page_preview=true'
text_value=$(sed -n 's/.*text=\(.*\)&disable_web_page_preview=true$/\1/p' "$fake_payload")
if [ -n "$text_value" ]; then pass; else fail_case 'message text is present' "$payload"; fi
case "$text_value" in
  *[[:space:]]*) fail_case 'message text is encoded' 'raw whitespace survived' ;;
  *) pass ;;
esac
assert_contains 'spaces and newline are encoded' "$text_value" 'Title+with+spaces%0Aand+a+second+%26+line'
assert_contains 'event, number and action are encoded' "$text_value" 'pull+request+%2342+opened'
assert_contains 'actor is encoded' "$text_value" 'actor%3A+octocat'
assert_contains 'link is encoded' "$text_value" 'https%3A%2F%2Fgithub.test%2Facme%2Frepo%2Fpull%2F42'
assert_contains 'notifier uses form encoding' "$(cat "$fake_args")" '--data-urlencode'
assert_no_token_leak 'pull request notification'
assert_contains 'token reaches curl through stdin' "$(cat "$fake_stdin")" 'https://api.telegram.org/bottest-token/sendMessage'

# A submitted review carries its state, and that state is a message field.
reset_fake
run_notifier \
  TELEGRAM_BOT_TOKEN=test-token TELEGRAM_CHAT_ID=test-chat \
  EVENT_NAME=pull_request_review EVENT_ACTION=submitted REPOSITORY=acme/repo \
  ACTOR=reviewer SUBJECT_NUMBER=42 SUBJECT_TITLE='Fix the thing' \
  SUBJECT_URL=https://github.test/acme/repo/pull/42 REVIEW_STATE=approved
payload=$(cat "$fake_payload")
assert_contains 'review event is labelled' "$payload" 'review+%2342+submitted'
assert_contains 'review state is included' "$payload" 'review%3A+approved'
assert_no_token_leak 'review notification'

# A human comment on an issue is collaboration and is announced.
reset_fake
run_notifier \
  TELEGRAM_BOT_TOKEN=test-token TELEGRAM_CHAT_ID=test-chat \
  EVENT_NAME=issue_comment EVENT_ACTION=created REPOSITORY=acme/repo \
  ACTOR=alice SUBJECT_NUMBER=7 SUBJECT_TITLE='Crash on start' \
  SUBJECT_URL=https://github.test/acme/repo/issues/7
payload=$(cat "$fake_payload")
assert_contains 'human issue comment is announced' "$payload" 'issue+comment+%237+created'
assert_contains 'commenter is included' "$payload" 'actor%3A+alice'
assert_no_token_leak 'issue comment'

printf '%d checks, %d failure(s)\n' "$checks" "$failures"
if [ "$failures" -ne 0 ]; then
  exit 1
fi
printf 'collab-notify: PASS\n'
