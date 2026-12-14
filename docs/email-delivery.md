# Email delivery with Resend

This service queues mail in `mail_outbox` and delivers it over Resend SMTP. Local and test
profiles use Mailpit and GreenMail; only the production profile uses Resend. No provider API key
is stored in this repository.

## Domain and sender checklist

1. Add the sending domain (a dedicated subdomain is preferred) in the Resend dashboard.
2. Add the DKIM record Resend displays for that domain. Do not alter existing DKIM records for
   other services.
3. Add the SPF mechanism Resend displays. When the domain uses Resend Forge, SPF is delegated
   through `CNAME` records on the Return-Path subdomain and its `r`-prefixed sibling (for example
   `send.<sending-domain>` and `rsend.<sending-domain>`). Publish those records exactly as shown;
   do not add an SPF `TXT` record at the sending-domain apex when Resend delegates SPF this way.
   For domains that display a `TXT` SPF record, merge the mechanism into the existing record; two
   SPF `TXT` records for one domain are invalid. Resend documents the Forge SPF record as a
   `CNAME` in <https://resend.com/docs/api-reference/domains/get-domain> and the sibling
   requirement in <https://resend.com/docs/dashboard/domains/custom-return-path>.
4. Add the return-path/bounce `MX` record Resend displays, if the dashboard asks for one.
5. Publish a DMARC `TXT` record at `_dmarc.<sending-domain>`. Start with `p=none` and a reporting
   mailbox you control; move to stricter policy only after the 20-message test passes.
6. Confirm the records from a public resolver (`dig +short <name> <type>`), then wait until the
   Resend domain page reports **Verified**. Do not send from an unverified domain.
7. Set `MAIL_FROM_ADDRESS` to an address in the verified domain and `MAIL_FROM_NAME` to the
   display name. Production SMTP settings are fixed in `application-prod.yaml`; the password is
   read from `RESEND_API_KEY`, which must come from the deployment secret store.

## Daily send budget

Every mail-triggering path (registration verification, password reset, email change, passkey
security notice) passes through the same budget check when its message is enqueued, before any
SMTP work happens; retries of an already-enqueued row do not consume budget again. Three counters
guard each UTC day, reset at the next UTC midnight and are consulted in this order:

- installation-wide ceiling (`ctt.mail.budget.global-daily`, `MAIL_BUDGET_GLOBAL_DAILY`, default
  `80`): leaves 20% headroom under an assumed Resend free plan of 100 emails/day, and paid plans
  raise it through the environment variable;
- per-recipient ceiling (`ctt.mail.budget.per-recipient-daily`, `MAIL_BUDGET_PER_RECIPIENT_DAILY`,
  default `8`): keyed by the hashed, normalized recipient address **and** the business type, so a
  passkey-notice flood cannot exhaust the password-reset or verification allowance for the same
  address — the owner can still recover their account;
- per-client-IP ceiling (`ctt.mail.budget.per-client-ip-daily`,
  `MAIL_BUDGET_PER_CLIENT_IP_DAILY`, default `20`): keyed by the hashed trusted client address
  resolved by the request-context filter, which only honours forwarded headers from a configured
  trusted proxy. An IPv6 caller is counted at its /64 prefix — the block one subscriber is normally
  delegated — so rotating the low 64 bits buys no extra allowance; IPv4 callers are counted per
  address. It bounds one caller cycling through many recipient addresses, which the first two
  counters cannot see. A send outside a request context — a scheduler, a test or an internal
  service call — has no client IP and is checked against the other two counters only.

Exhausting any counter rejects the request with HTTP `429` and error code `RATE_LIMIT_002`
(`Daily quota exceeded`); the `Retry-After` header carries delta-seconds to the next UTC midnight
and the body carries the same instant as `retryAfter`. The rejection increments
`cttserver.business.mail.budget.rejections` with a `type` tag of `GLOBAL`, `RECIPIENT` or
`CLIENT_IP`, while the response stays identical for every counter so a caller cannot learn which one
tripped. All applicable counters are checked before any is incremented in one atomic Redis script,
so concurrent enqueues cannot overshoot a limit and a rejected call never consumes budget, and Redis
expires every key at the next UTC midnight without a scheduled reset job. Recipient addresses and
client IPs are pseudonymised with SHA-256 before they enter a key, and no metric label carries
either value. That is pseudonymisation, not a confidentiality boundary: anyone who can read the
Redis keyspace or a `MONITOR` trace can hash candidate addresses and match them, so the hashes must
not be treated as a secret store.

The password-reset request endpoints are an intentional exception: `RATE_LIMIT_002` from any
budget, `MAIL_004` from the recipient anti-abuse window, and an idempotent mail skip are all
absorbed and answered with the same generic `200` success body every other reset outcome returns.
A `429` (or an `idempotentSkip=true` flag) would confirm to an unauthenticated caller that the
address belongs to an active account and was rate-limited rather than unknown. Registration
verification, email change and passkey notices keep the `429 RATE_LIMIT_002` contract.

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

For the direct SMTP block, record only provider and mailbox evidence:

- All 20 `curl` invocations exit `0`; the Resend emails table lists 20 accepted messages with the
  matching subjects.
- All 20 messages reach the recipient mailbox. Inspect one message's original headers and record
  `SPF=PASS`, `DKIM=PASS`, and `DMARC=PASS` with aligned identifiers.
- This direct SMTP test never creates `mail_outbox` rows because `curl` bypasses the application.
  Any outbox claim based only on this block is vacuous; use the app-enqueued cases below.

App-enqueued successful case:

1. Record the UTC start time, then trigger one real application email (registration verification or
   password reset) to `$MAIL_TEST_RECIPIENT`. Record the exact subject from the received message.
2. With a read-only database client, select the row by recipient, subject, and start time:

```sql
SELECT id, subject, status, retry_count, next_retry_at, last_error
FROM mail_outbox
WHERE recipient = '<recipient>' AND subject = '<recorded subject>'
  AND created_at >= '<UTC start time>'
ORDER BY created_at DESC
LIMIT 5;
```

3. Expect one row with `status = SENT` and `retry_count = 0`, and no row for that subject/time
   window left in `SENDING` or `FAILED`. `next_retry_at` may retain the enqueue-time scheduling
   value on a `SENT` row; the success transition does not clear it, so it is not a success
   criterion.

App-enqueued invalid-recipient case:

1. Use a direct SMTP probe to identify a recipient that Resend rejects with a 5xx; do not assume a
   made-up address will be rejected. Use that exact address in a staging app enqueue through the
   normal `MailOutboxService` path, not by inserting a row directly.
2. Record the resulting outbox id. After one poll interval, expect `status = CANCELLED`,
   `retry_count = 1`, `next_retry_at IS NULL`, and `last_error` starting with the 5xx code.
3. Count structured failure events for that `outbox_id` with `smtp_status_code` in the 5xx range;
   expect exactly one dispatch attempt and no retry event.

If an app-enqueued message hits a `4xx`, let the bounded backoff run and confirm the retry carries
the same idempotency key. If it hits a `5xx`, confirm the row becomes `CANCELLED` without another
attempt.

SMTP server logs are not available from Resend, so the application's structured logs and the
Resend emails table are the evidence sources.
