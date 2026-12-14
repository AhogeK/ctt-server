# Production Configuration

`SPRING_PROFILES_ACTIVE=prod` turns the application into its deployment posture: API documentation is
off, CORS comes from an explicit origin list, GitHub OAuth and hCaptcha credentials are mandatory,
and `ProductionConfigurationGuard` refuses to start while a development value is still in place. The
guard collects every violation into one message, so one restart lists everything to fix.

## Required configuration

| Setting | Channel | Notes |
| --- | --- | --- |
| `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USERNAME` | environment | production database `ctt_server_prod`, role `ctt_app` |
| `DB_PASSWORD` | secret file | rendered from `secrets.prod.enc.yaml`; configtree exposes it as `DB_PASSWORD` |
| `REDIS_HOST`, `REDIS_PORT` | environment | database `2` is selected by the profile |
| `REDIS_PASSWORD` | secret file | the instance credential (shared; see below) |
| `JWT_SECRET_KEY`, `OAUTH_TOKEN_ENCRYPTION_KEY` | secret file | at least 32 characters; rotation rules below |
| `TOTP_ENCRYPTION_KEY` | secret file | no fallback in production; the public development value is rejected |
| `GITHUB_CLIENT_ID` | environment | the production OAuth App |
| `GITHUB_CLIENT_SECRET` | secret file | must join the production payload before activation |
| `HCAPTCHA_SITE_KEY` | environment | the site key for the deployed domain; placeholders and the public test keys are rejected |
| `HCAPTCHA_SECRET_KEY` | secret file | server-side verification secret; must join the production payload before activation |
| `PASSKEY_RP_ID`, `PASSKEY_ALLOWED_ORIGINS` | environment | the RP ID is a long-lived commitment |
| `FRONTEND_BASE_URL` | environment | the deployed site; email links, OAuth return and the CORS fallback use it |
| `CORS_ALLOWED_ORIGINS` | environment | optional, comma-separated; defaults to `FRONTEND_BASE_URL` |
| `RESEND_API_KEY` | secret file | SMTP password for `smtp.resend.com` |
| `MAIL_FROM_ADDRESS` | environment | sender address on a verified Resend domain |
| `MAIL_FROM_NAME` | environment, optional | display name on outgoing mail; defaults to `Code Time Tracker` |
| `MAIL_BUDGET_GLOBAL_DAILY` | environment, optional | installation-wide ceiling of transactional emails per UTC day; defaults to `80`, which leaves 20% headroom under the assumed 100/day Resend free plan |
| `MAIL_BUDGET_PER_RECIPIENT_DAILY` | environment, optional | per-recipient ceiling per UTC day, applied per business mail type; defaults to `8` |
| `MAIL_BUDGET_PER_CLIENT_IP_DAILY` | environment, optional | per-client-IP ceiling per UTC day, keyed by the trusted client address from the request context (an IPv6 caller is counted at its /64 prefix); defaults to `20`. Sends outside a request carry no IP and skip this counter |
| `AUDIT_RETENTION_DAYS` | environment, optional | the production profile defaults to `180` ([ADR-0002](decisions/ADR-0002-audit-retention-policy.md)); `0` stops deletion |
| `MANAGEMENT_PORT` | environment, optional | loopback management server for probes and metrics; defaults to `8081` and must differ from `SERVER_PORT` |
| `MANAGEMENT_ADDRESS` | environment, optional | defaults to `127.0.0.1` and must stay loopback in production — the guard rejects any other value, so the scraper shares the host network namespace |
| `TRACING_SAMPLING_PROBABILITY` | environment, optional | production profile defaults to `0.1`; a sampled trace is exported whole, an unsampled one is dropped |
| `TRACING_EXPORT_ENABLED` | environment, optional | production profile defaults to `true`; the guard refuses a production instance that disables it |
| `OTLP_TRACING_ENDPOINT` | environment, optional | OTLP/HTTP receiver address, defaults to `http://127.0.0.1:4318/v1/traces` (Tempo in the deployment stack); belongs to the deployment contract |

The mail values are optional because the application carries working defaults. Setting any of them
in the environment (or in the production overlay) overrides `ctt.mail.from.name` or
`ctt.mail.budget.global-daily` / `per-recipient-daily` / `per-client-ip-daily` respectively; every
budget ceiling must be at least `1`, and exhausting any of them rejects the enqueue with `429`
(`RATE_LIMIT_002`) until the next UTC midnight, with one deliberate exception: password-reset
requests absorb the rejection (and the `MAIL_004` recipient window and idempotent skips) into their
generic `200` success body, so an unauthenticated caller cannot learn that the address is known and
active — see [Email delivery](email-delivery.md#daily-send-budget). The per-recipient ceiling is
applied per business type, and the client-IP ceiling only applies when the enqueue runs inside a
request; a smaller `MAIL_BUDGET_PER_CLIENT_IP_DAILY` buys tighter protection against scripted
registration and reset floods at the cost of rejecting shared NAT addresses sooner.

`SPRING_CONFIG_IMPORT=optional:configtree:/run/secrets/` maps every mounted file to a property of
the same name, so secret files are read without exporting anything. Compose already mounts
`DB_PASSWORD`, `REDIS_PASSWORD`, `JWT_SECRET_KEY`, `OAUTH_TOKEN_ENCRYPTION_KEY` and
`RESEND_API_KEY` into the application; `TOTP_ENCRYPTION_KEY`, `GITHUB_CLIENT_SECRET` and
`HCAPTCHA_SECRET_KEY` join the payloads before a production instance can pass the guard.

Render the payload on the production host with `./deploy/secrets/render.sh --env prod`; see
[Deployment Secrets](deployment-secrets.md).

## What the profile changes

- `springdoc.api-docs.enabled` and `springdoc.swagger-ui.enabled` are `false`: `/ctt-server/v3/api-docs`
  and `/ctt-server/swagger-ui.html` return **404**. The paths stay in the public allowlist because they
  no longer exist.
- CORS reads `CORS_ALLOWED_ORIGINS` (and `CORS_ALLOWED_ORIGIN_PATTERNS`), falling back to
  `FRONTEND_BASE_URL`. The value must be the exact deployed origin (`https://ctt.ahogek.com`):
  a trailing slash, path, subdomain, different scheme or wildcard is a different origin. The
  guard rejects localhost, wildcards and the `ctt.example.com` placeholder.
- `ctt.security.cookie.refresh-token-path` is derived from `server.servlet.context-path`
  (`/ctt-server/api/v1/auth/refresh`), so the browser sends the refresh cookie to the refresh
  endpoint. `REFRESH_TOKEN_PATH` is a base-profile override, not a production knob: a stale value
  cannot scope the cookie to a path the browser never calls.
- `ctt.security.oauth.frontend-url` and `ctt.mail.frontend.base-url` require `FRONTEND_BASE_URL`: a
  production instance cannot silently keep pointing at `localhost:5173`.
- `ctt.security.hcaptcha.site-key` and `secret-key` keep empty defaults in the base profile, so
  development, local and test runs skip verification. The guard refuses a blank, placeholder or
  published test key pair in production, so registration, login and password reset always verify a
  token there.
- `ctt.audit.retention.days` defaults to `180`; `AUDIT_RETENTION_DAYS` overrides it and `0` stops
  deletion (in a Compose deployment the variable reaches the container through the production
  overlay described under Compose wiring). The base profile keeps every row.
  `AuditRetentionJob` logs the effective policy at startup and logs every sweep (cutoff, deleted
  rows, duration), including sweeps that delete nothing, so activation and each run can be verified
  from the log. A sweep that fails logs its cutoff and the rows already deleted before the exception,
  so a failing run is as visible as a successful one.
  A disabled period is logged at info level, and as a warning in the production profile.

## Compose wiring

The base `app` service forwards only `SPRING_PROFILES_ACTIVE`, `SPRING_DATASOURCE_URL`,
`SPRING_DATASOURCE_USERNAME`, `SPRING_DATA_REDIS_HOST`, `SPRING_DATA_REDIS_PORT`, `SPRING_MAIL_HOST`,
`SPRING_MAIL_PORT`, `MANAGEMENT_PORT` and `MANAGEMENT_ADDRESS` from `.env`. The remaining environment
values in the table above, and the deployment-only secret files, come from the production overlay
`deploy/prod/docker-compose.prod.yaml`: it runs the two colours host-networked with the loopback
default, mounts the rendered `deploy/secrets/run` payload — one directory per host, which the
observation stack reads too, and reads the values that name one deployment (origins, OAuth client id, WebAuthn relying party) from `deploy/prod/prod.env` on the host, which is
git-ignored. Its `app` service keeps the base file's development companions out with profiles and
resets their `depends_on`, so a release starts one colour and nothing else. The overlay starts
neither PostgreSQL nor Redis: both are processes on the deployment host
([Data isolation](production-data-isolation.md)).

## Client addresses behind the edge

Two hops sit in front of the application in the deployed topology: nginx on the
access host terminates TLS, and the Caddy edge accepts the tunnel connection. Both
may append `X-Forwarded-For` and both state `X-Forwarded-Proto: https`, but the
application only reads them from peers it is told to trust.

```text
client → nginx (access host, 443) → frps → frpc → Caddy edge (127.0.0.1:18080) → the serving colour (127.0.0.1:8090 or :8093)
```

`ctt.security.trusted-proxy-addresses` (`TRUSTED_PROXY_ADDRESSES`) must list the
address the application sees as its peer — the edge hop, normally `127.0.0.1`.
With it set, `IpUtils.getRealIp` walks `X-Forwarded-For` right to left and skips
those peers, so the entry our own hop appended becomes the client address; it
also accepts `X-Forwarded-Proto: https` as proof of a secure request, which is
what makes session cookies `Secure` behind a termination point.

With it empty — the default — both headers are ignored. The consequences are
quiet rather than loud:

- every request looks like `127.0.0.1`, so the per-IP rate limit applies to the
  whole internet as one client, and `Http429RatioHigh` fires for everyone at once;
- audit rows and the `clientIp` log field record the tunnel address instead of
  the caller, which removes the address from incident response;
- `isSecureRequest` stays false, so anything keyed on it behaves as if the
  request arrived over plain HTTP.

The variable is not read from `.env` in the container path: set it in the compose
overlay or the deploy job that starts the application, next to `MANAGEMENT_ADDRESS`.
`docker-compose.local.yaml` already sets it to `127.0.0.1` because its edge shares
the host network with the application.

Verification is in `docs/ops-runbook.md` under "Edge headers and limits": send one
request through the edge and read `clientIp` in the application log, then repeat
after any change to the edge, the tunnel or the firewall.

The access-host vhost states HSTS on the responses it generates itself (the 301 redirects, the
frontend's static responses and 404s, the maintenance 503, and the 413/429 from its body and rate
limits), passes an upstream 503 through with its header, and leaves other proxied API responses to
the application, so the browser sees exactly one header per response. The placement is described in
`deploy/edge/README.md` and exercised by `scripts/tests/edge-nginx-hsts-test.sh`.


## Guard rules

| Check | Rejected when |
| --- | --- |
| API documentation | either `springdoc` flag is `true` |
| CORS | list is empty, or an entry is not an explicit `https://` host — `localhost`, `127.0.0.1`, `0.0.0.0`, `example.com`, `*` and placeholder words are refused |
| Frontend URLs | not a public `https://` URL (same placeholder rules) |
| GitHub OAuth | client id or secret is blank or a development literal |
| hCaptcha | site key or secret key is blank, a placeholder, or published hCaptcha test credentials; `ctt.security.hcaptcha.verify-url` is not `https://api.hcaptcha.com/siteverify` |
| JWT key | blank, shorter than 32 characters, or carrying a development word |
| OAuth encryption key | same as the JWT key |
| Database password | blank, shorter than 16 characters, or carrying a development word |
| Redis password / Resend key / TOTP key | blank, a known development literal, or carrying a development word; Redis has no length rule because the instance credential is shared |
| Management surface | `management.server.port` missing, zero, or equal to `server.port`; `management.server.address` not a loopback address |
| Tracing surface | `management.tracing.enabled=false`; export disabled; a sampling ratio of zero or less; `management.tracing.propagation.produce` without `W3C` |

"Development word" means `dev`, `test`, `local`, `dummy`, `sample` or `change` delimited by
non-alphanumeric characters, plus the literals published in this repository (`ctt_local_pass`,
`ctt_redis_pass`, `admin`, `password`, `postgres`, `redis`, `secret`, and the TOTP fallback). A
base64 secret only matches when `/`, `+` or `=` happen to surround one of those words; regenerating
the value resolves it.

## Verifying a deployment

```bash
curl -s -o /dev/null -w '%{http_code}\n' https://<host>/ctt-server/v3/api-docs      # 404
curl -s -o /dev/null -w '%{http_code}\n' https://<host>/ctt-server/swagger-ui.html  # 404
journalctl -u <service> | grep 'Production configuration accepted'
journalctl -u <service> | grep 'Audit retention'                                   # policy and every sweep
```

The retention lines must show `enabled: deleting rows older than 180 days` at startup, then one
`sweep finished: cutoff=…, deleted=…` line per hour — an empty run prints `deleted=0`.

`curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8081/actuator/prometheus` must answer
`200`, and the same path under the application port must answer `404`. See
[Observability](observability.md).

Removing `GITHUB_CLIENT_SECRET` or `HCAPTCHA_SECRET_KEY`, pointing `CORS_ALLOWED_ORIGINS` at
`https://ctt.example.com`, or setting the JWT key to a development literal must stop the application
with `Production configuration rejected:` and the offending property. A registration, login or
password-reset request without `captchaToken` must answer `SECURITY_006` (`403`): that proves the
challenge runs instead of being skipped.

## Shared Redis instance

Production uses database `2` of the same Redis server as development and another service (database
`1`). Redis has one `requirepass` and only the `default` user, so the password is an **instance**
credential, not a production-only one: rotating it changes every client. Do not rotate it without
coordinating the owner of database `1`; a per-environment password needs ACL users or a separate
instance, which is a separate change. Consequently the production payload carries the same Redis
password as development.

## Related

- [Deployment Secrets](deployment-secrets.md) — payloads, rendering and rotation
- [Production Data Isolation](production-data-isolation.md) — database, role and network boundaries
- [Security Architecture](security-architecture.md) — authentication and token rotation
- [Observability](observability.md) — management server, exposed endpoints and the scrape shape
