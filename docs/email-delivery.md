# Email delivery with Resend

This service queues mail in `mail_outbox` and delivers it over Resend SMTP. Local and test
profiles use Mailpit and GreenMail; only the production profile uses Resend. No provider API key
is stored in this repository.

## Domain and sender checklist

1. Add the sending domain (a dedicated subdomain is preferred) in the Resend dashboard.
2. Add the DKIM record Resend displays for that domain. Do not alter existing DKIM records for
   other services.
3. Add the SPF record Resend displays. If the domain already has a `TXT` SPF record, merge the
   Resend mechanism into that record; two SPF `TXT` records for one domain are invalid.
4. Add the return-path/bounce `MX` record Resend displays, if the dashboard asks for one.
5. Publish a DMARC `TXT` record at `_dmarc.<sending-domain>`. Start with `p=none` and a reporting
   mailbox you control; move to stricter policy only after the 20-message test passes.
6. Confirm the records from a public resolver (`dig +short <name> <type>`), then wait until the
   Resend domain page reports **Verified**. Do not send from an unverified domain.
7. Set `MAIL_FROM_ADDRESS` to an address in the verified domain and `MAIL_FROM_NAME` to the
   display name. Production SMTP settings are fixed in `application-prod.yaml`; the password is
   read from `RESEND_API_KEY`, which must come from the deployment secret store.

## Failure taxonomy

| Provider result | Outbox outcome | Retry | Structured log fields |
| --- | --- | --- | --- |
| SMTP `2xx` | `SENT` | No | `smtp_status_code` is not recorded for success; outbox id and masked recipient are logged |
| SMTP `4xx` | `FAILED` with `next_retry_at` | Yes, exponential backoff bounded by `MAIL_RETRY_MAX_ATTEMPTS` | `smtp_status_code=<reply>`, `failure_class=temporary` |
| SMTP `5xx` | `CANCELLED` after one attempt | No | `smtp_status_code=<reply>`, `failure_class=permanent` |
| SMTP authentication failure | `CANCELLED` after one attempt | No | `smtp_status_code=AUTH`, `failure_class=permanent` |
| Connection/TLS failure without a reply code | `FAILED` with `next_retry_at` | Yes, same bounded backoff | `smtp_status_code=NONE`, `failure_class=temporary` |
| Local message-construction failure | `CANCELLED` | No | `smtp_status_code=LOCAL`, `failure_class=permanent` |

Only the status code and a small classifier label are logged and stored in `last_error`. Raw SMTP
responses are never logged or stored because they can contain recipient addresses or credentials.
Every SMTP message carries `Resend-Idempotency-Key` set to the immutable outbox row id; Resend
keeps that key for 24 hours, so a retry after a lost response cannot send or charge for a second
email. Source: <https://resend.com/docs/dashboard/emails/idempotency-keys>.

The HTTP API uses different status semantics: Resend documents `4xx` as user-related failures and
`5xx` as infrastructure issues. A future HTTP provider must use its own classifier (in particular
`429` and `5xx` are temporary); the SMTP classifier in this service must not be reused for it.
Source: <https://resend.com/docs/api-reference/introduction>.

## 20-message live self-test

This sends real mail and consumes quota. Use a staging deployment, a recipient mailbox you own,
and a key restricted to the verified sending domain. The recipient and key are supplied through
the environment; do not put either value in a file that is committed.

```sh
set -euo pipefail
: "${RESEND_API_KEY:?required}"
: "${MAIL_FROM_ADDRESS:?required}"
: "${MAIL_TEST_RECIPIENT:?required}"

run_id="$(date -u +%Y%m%dT%H%M%SZ)-$$"
for n in $(seq 1 20); do
  message="$(mktemp)"
  cat > "$message" <<EOF
From: Code Time Tracker <${MAIL_FROM_ADDRESS}>
To: ${MAIL_TEST_RECIPIENT}
Subject: CTT Resend self-test ${n}/20 ${run_id}
Resend-Idempotency-Key: ctt-selftest-${run_id}-${n}

Self-test ${n} of 20.
EOF
  curl --silent --show-error --fail \
    --url 'smtps://smtp.resend.com:465' \
    --mail-from "$MAIL_FROM_ADDRESS" \
    --mail-rcpt "$MAIL_TEST_RECIPIENT" \
    --user "resend:${RESEND_API_KEY}" \
    --upload-file "$message"
  rm -f "$message"
done
```

Record the following evidence:

- All 20 `curl` invocations exit `0`; the Resend emails table lists 20 accepted messages with the
  matching subjects.
- All 20 messages reach the recipient mailbox. Inspect one message's original headers and record
  `SPF=PASS`, `DKIM=PASS`, and `DMARC=PASS` with aligned identifiers.
- The outbox has no stuck `SENDING` rows and no `FAILED` rows for these messages.
- Send one additional message to a deliberately invalid recipient (without a retry loop) and
  confirm a single SMTP rejection, no accepted email in the Resend table, and no retry scheduled.
  The deterministic Java tests cover the equivalent outbox transition and log fields.
- If a `4xx` occurs, let the bounded backoff run and confirm the retry carries the same
  idempotency key. If a `5xx` occurs, confirm the row becomes `CANCELLED` without another attempt.

SMTP server logs are not available from Resend, so the application's structured logs and the
Resend emails table are the evidence sources.
