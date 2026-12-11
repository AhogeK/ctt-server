#!/usr/bin/env bash
# Sends one collaboration event to Telegram, from the event payload alone.
#
# The workflow passes the fields as environment variables. Nothing here calls the
# GitHub API, so a missing field is a gap in GitHub's payload rather than a
# failed lookup, and no value is evaluated as shell code — `printf` and
# `--data-urlencode` carry the text unchanged.
#
# The bot token goes to curl through its stdin config, never as an argument: a
# URL on the command line is visible in `ps` and in any log that records one.
set -euo pipefail

EVENT_NAME=${EVENT_NAME:-}
EVENT_ACTION=${EVENT_ACTION:-}
REPOSITORY=${REPOSITORY:-}
ACTOR=${ACTOR:-}
SUBJECT_NUMBER=${SUBJECT_NUMBER:-}
SUBJECT_TITLE=${SUBJECT_TITLE:-}
SUBJECT_URL=${SUBJECT_URL:-}
REVIEW_STATE=${REVIEW_STATE:-}
TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN:-}
TELEGRAM_CHAT_ID=${TELEGRAM_CHAT_ID:-}

# Automation comments ("this reached the release in …") are a tool's own
# bookkeeping, not collaboration, and they are the noisiest event a repository
# produces. Only comments are filtered: a pull request opened by a bot is still
# worth seeing.
if [ "$EVENT_NAME" = "issue_comment" ]; then
  case "$ACTOR" in
    "github-actions[bot]" | "renovate[bot]" | "dependabot[bot]")
      printf 'Skipping issue comment from %s.\n' "$ACTOR"
      exit 0
      ;;
  esac
fi

# A `pull_request` or review run from a fork inherits neither secret: there is
# no operator to page in that checkout, and failing would red every fork event
# forever, so the gap is reported and the run succeeds. Issue and comment events
# run in the base repository and keep their secrets.
if [ -z "$TELEGRAM_BOT_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; then
  echo "Telegram credentials are not configured; no message sent."
  exit 0
fi

case "$EVENT_NAME" in
  pull_request) label="pull request" ;;
  issues) label="issue" ;;
  issue_comment) label="issue comment" ;;
  pull_request_review) label="review" ;;
  *) label=${EVENT_NAME:-event} ;;
esac

# The title may contain spaces, newlines or an ampersand. It stays one shell
# argument, and curl encodes it as part of `text=`; never build this with `eval`.
text=$(printf '%s\n\n%s #%s %s\nsubject: %s\nactor: %s' \
  "$REPOSITORY" "$label" "$SUBJECT_NUMBER" "$EVENT_ACTION" "$SUBJECT_TITLE" "$ACTOR")

if [ -n "$REVIEW_STATE" ]; then
  text+=$(printf '\nreview: %s' "$REVIEW_STATE")
fi

text+=$(printf '\n\n%s' "$SUBJECT_URL")

curl --fail --silent --show-error --config - \
  --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
  --data-urlencode "text=${text}" \
  --data-urlencode "disable_web_page_preview=true" \
  > /dev/null <<EOF
url = "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage"
EOF

printf 'Notified about %s #%s (%s).\n' "$label" "$SUBJECT_NUMBER" "$EVENT_ACTION"
