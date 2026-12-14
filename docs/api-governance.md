# API Governance & Security Classification

## Overview

This document categorizes the API endpoints in the CTT Server into security tiers.
This taxonomy dictates the required authentication, rate limiting, and idempotency
strategies for any new or existing endpoint.

## Classification Tiers

### Tier 1: Public / Anonymous
Endpoints accessible without any authentication. High risk of abuse.

*   **Examples**:
    *   `POST /api/v1/auth/register`
    *   `POST /api/v1/auth/login`
    *   `POST /api/v1/auth/refresh`
    *   `GET  /api/v1/config/public`
    *   `GET  /actuator/health/liveness` (Spring Boot Actuator)
    *   `GET  /actuator/health/readiness` (Spring Boot Actuator)
    *   `GET  /actuator/prometheus` (Spring Boot Actuator, Prometheus scrape payload)
*   **Actuator checks**: the actuator endpoints are unauthenticated and are not covered by the
    application rate limiter, so they are served by a dedicated management server bound to
    `127.0.0.1` (`management.server.port`, default `8081`) and are **not** reachable on the
    application port. A scraper or probe runs on the same host. See
    [Observability](observability.md).
*   **Authentication**: None.
*   **Rate Limiting**: Strictly enforced by **IP Address** for the API endpoints in this tier.
    *   Low capacity (e.g., 5 requests / minute for login).
    *   The actuator endpoints are outside the limiter; the loopback binding and the dedicated port
        are what protect them.
*   **Idempotency**: Recommended for mutating endpoints (e.g., register) using
    client-provided correlation IDs or strict database constraints.

### Tier 2: Authenticated User (Web)
Endpoints accessed via browser using JWT. Standard user operations.

*   **Examples**:
    *   `GET  /api/v1/users/me`
    *   `GET  /api/v1/stats/summary`
    *   `POST /api/v1/auth/terms/accept`
    *   `POST /api/v1/auth/api-keys` (Create API key)
    *   `GET  /api/v1/auth/api-keys` (List API keys)
    *   `GET  /api/v1/auth/api-keys/{id}` (Get API key)
    *   `DELETE /api/v1/auth/api-keys/{id}` (Revoke API key)
    *   `DELETE /api/v1/auth/api-keys/{id}/delete` (Permanently delete a revoked API key)
*   **Authentication**: Required (`CurrentUserProvider.getCurrentUserRequired()`).
    Token must be `WEB_SESSION`.
*   **Rate Limiting**: Enforced by **User ID**.
    *   Medium capacity (e.g., 60 requests / minute).
*   **Idempotency**: Strongly recommended for state-changing operations
    (e.g., creating an API key, changing password).

### Tier 3: High-Privilege User (Web)
Endpoints that change credentials, identity, or the account itself: they require the account to be
**active at the moment the token was issued**, so a token carrying a non-active status (issued or
refreshed during a lockout, suspension, or deletion) cannot use them.

*   **Examples**:
    *   `PATCH /api/v1/users/me` (Display-name change — a WRITE-scoped API key may call it; JWT users
        pass the scope check by definition)
    *   `DELETE /api/v1/users/me` (Account deletion — additionally requires a web session, `AUTH_025`)
    *   `POST /api/v1/users/me/password/set`, `POST /api/v1/users/me/password/change`
    *   `POST /api/v1/users/me/email/change-request`, `POST /api/v1/users/me/email/resend-verification`
    *   `POST /api/v1/auth/api-keys` (minting a credential)
    *   `DELETE /api/v1/auth/oauth/accounts/{provider}` (removing a login method)
*   **Authentication**: Required (`CurrentUserProvider.getActiveUserRequired()`), which rejects
    `PENDING_VERIFICATION` (`AUTH_006`), `LOCKED` (`AUTH_004`), `SUSPENDED` (`AUTH_005`) and
    `DELETED` (`AUTH_022`) with the status the token carries. Credential/identity operations also
    require `WebSessionGuard`; an API key receives `AUTH_025` even when the account is active.
*   **Deliberately not in this tier**: operations that *protect* an account stay reachable while it
    is locked or suspended — logout, logout-all, cancelling a pending email change, reading one's own
    profile, and revoking or purging API keys. Gating those would remove the only self-service way
    out of a compromise.
*   **Rate Limiting**: Enforced by **User ID**.
    *   Strict capacity (e.g., 5 requests / hour).
*   **Idempotency**: Mandatory.
*   **Additional**: May require Re-authentication (password confirmation) or
    MFA step-up (Future).

### Tier 4: Device / Machine (Plugin)
Endpoints accessed by JetBrains IDE plugins or automated scripts.

*   **Examples**:
    *   `POST /api/v1/devices` (device registration, SYNC scope)
    *   `GET  /api/v1/devices` (device status query, SYNC scope)
    *   `POST /api/v1/sync/push`
    *   `POST /api/v1/sync/pull`
*   **Authentication**: Required. Token must be `API_KEY`.
*   **Rate Limiting**: Enforced per **account** (`RateLimitType.USER`), plus an installation-wide
    ceiling applied in front of the per-dimension buckets.
    *   `POST /api/v1/sync/pull` uses a per-account bucket of **600 / 60 s** and
        `POST /api/v1/sync/push` a per-account bucket of **120 / 60 s**. One account draining a
        full history (about 106 pages at the 1000-change page size) touches only its own bucket,
        so no other account is starved.
    *   The former `API` dimension — one bucket shared by every caller of an endpoint, keyed
        `rate_limit:api:{ClassName.methodName}` — was removed on 2026-11-05. It turned an
        endpoint-level ceiling into a fleet-wide one: at the measured plugin polling rate
        (0.28–0.375 pulls per minute per device, measured against the production database on
        2026-11-05) it capped the whole installation at roughly 320–430 devices, and one new
        device draining its history consumed the bucket for a minute.
    *   The ceiling it left behind is `ctt.security.rate-limit.global-max-requests-per-second`
        (default 200), enforced by `GlobalRequestGuard` **before** any dimension bucket: an
        in-process, per-instance cap on rate-limited requests per second. It protects one
        instance; an N-instance deployment has an effective ceiling of N times that value. A
        true fleet-wide ceiling belongs at the edge proxy, the only layer that sees traffic
        this application never receives.
    *   `USER` requires a valid JWT or an API-key principal; the sync endpoints resolve the
        caller from the API-key owner, so a plugin account cannot be rate-limited by another
        account's traffic.
*   **Idempotency**: Mandatory for Push syncs (`server_version` or `change_id` as SpEL key).

## Rate Limiting Dimensions

The `@RateLimit` annotation supports three isolation dimensions via `RateLimitType`:

| Type      | Description                                                                 | Use Case                                    |
|:----------|:----------------------------------------------------------------------------|:--------------------------------------------|
| `IP`      | Limits by client IP address. No authentication required.                    | Public endpoints (login, registration)      |
| `USER`    | Limits by authenticated account (JWT or API-key owner).                     | Business APIs (sync, stats, profile update) |
| `EMAIL`   | Limits by email extracted via SpEL `keyExpression`.                         | Email verification bombing prevention       |

**Note**: `EMAIL` type requires `keyExpression` parameter to extract email from request (e.g., `#request.email`).
**Removed**: `API` — the endpoint-wide bucket shared by every caller. See Tier 4 above for the
reason; the replacement is per-account buckets plus the installation-wide ceiling.

### Two-Factor Re-verification

The `/api/v1/users/me/2fa/*` endpoints are browser-session operations: an API key receives
`403 AUTH_025`. Creating an API key also requires a browser session; when the account has 2FA
enabled it additionally requires a TOTP code or an unused recovery code (`403 AUTH_030` when
missing, `401 AUTH_027` when invalid or replayed).

The login challenge returned by `POST /auth/login` is a `202` success response, not an error:
`data = {twoFactorRequired, challengeToken, expiresIn}` and no cookies or `Authorization` header
are set. The challenge is single-use and expires after five minutes.

| Endpoint | Dimension | Limit | Window |
|---|---|---|---|
| `POST /auth/login/2fa` | IP | 10 | 5 minutes |
| `POST /users/me/2fa/totp/start` | USER | 5 | 1 hour |
| `POST /users/me/2fa/totp/confirm` | USER | 5 | 5 minutes |
| `POST /users/me/2fa/disable` | USER | 5 | 1 hour |
| `POST /users/me/2fa/recovery-codes/regenerate` | USER | 3 | 1 hour |

Five failed codes end the challenge with `429 RATE_LIMIT_001`; failures are independent of the
password lockout counter.

### Passkey ceremonies

`POST /auth/passkey/options` and `/assert` are anonymous and IP-limited. Registration and
management endpoints require a browser session; registration/confirmation and delete additionally
require recent authentication (`AUTH_031`). API-key callers receive `AUTH_025`.

| Endpoint | Dimension | Limit | Window |
|---|---|---|---|
| `POST /auth/passkey/options` | IP | 30 | 5 minutes |
| `POST /auth/passkey/assert` | IP | 20 | 5 minutes |
| `POST /users/me/passkey/options` | USER | 10 | 1 hour |
| `POST /users/me/passkey` | USER | 10 | 1 hour |
| `PATCH /users/me/passkey/{id}` | USER | 20 | 1 hour |
| `DELETE /users/me/passkey/{id}` | USER | 10 | 1 hour |
| `POST /auth/2fa/passkey/options` | IP | 20 | 5 minutes |
| `POST /auth/2fa/passkey/assert` | IP | 10 | 5 minutes |

Assertion failures are counted with the existing login-attempt mechanism when the credential maps to
a known account; unknown credentials receive the same generic error. Challenges are single-use and
expire after five minutes.

### Rate Limit Response Contract

All endpoints protected by `@RateLimit` return HTTP 429 with the following retry information when the limit is exceeded:

| Component      | Value                                                             |
|----------------|-------------------------------------------------------------------|
| HTTP Status    | 429 Too Many Requests                                             |
| HTTP Header    | `Retry-After: <seconds>` — remaining seconds until window reset (RFC 7231) |
| Error Code     | `RATE_LIMIT_001` for a dimension bucket or the global ceiling; `MAIL_004` for a recipient inside the mail anti-abuse window; `RATE_LIMIT_002` for an exhausted daily mail budget |
| Response Field | `retryAfter` — ISO-8601 absolute timestamp of the window reset    |
| Daily budget   | `RATE_LIMIT_002` (`Daily quota exceeded`) when the installation-wide, per-recipient-per-business-type or per-client-IP UTC-day mail budget is spent; `Retry-After` counts to the next UTC midnight |

`RATE_LIMIT_001` is also what `GlobalRequestGuard` raises when the installation-wide requests-per-second
ceiling is hit, so the same code can arrive from the dimension bucket or from that ceiling.

**Password reset is a deliberate exception to this contract.** `POST /auth/password-reset/request`
and `POST /auth/forgot-password` absorb an exhausted daily budget (`RATE_LIMIT_002`), a recipient
inside the mail anti-abuse window (`MAIL_004`) and an idempotent mail skip, and always answer `200`
with the same generic body (`success=true`, `idempotentSkip=false`, a fixed
"if your email address exists…" message). Surfacing `429` or `idempotentSkip=true` there would tell
an unauthenticated caller that the address belongs to an active account and that its mail was
suppressed. Every other mail-triggering endpoint returns `429` with `RATE_LIMIT_002` when the budget
is exhausted.

Counting is **per endpoint**: the Redis key combines the identity facet (`user:<id>`, `ip:<addr>`,
…) with the endpoint (`ControllerName.methodName`). Two endpoints with the same numeric limit never
share an allowance — single-session revocation and batch revocation are both 10/hour for a user but
drain separate buckets, and one batch call (up to 100 ids) counts once.

The remaining seconds are read atomically from the Redis counter TTL by the Lua script, so no extra round-trip is needed. When the TTL is unavailable (Redis inconsistency) the header and field are omitted — clients must treat a missing value as "retry later".

Example response:
```json
{
  "code": "RATE_LIMIT_001",
  "message": "Too many requests, please try again later.",
  "traceId": "...",
  "httpStatus": 429,
  "timestamp": "2026-08-21T06:27:00Z",
  "retryAfter": "2026-08-21T07:24:01Z"
}
```

The same contract applies to the API-key authentication failure limiter (`ApiKeyAuthenticationFilter`), which falls back to the full window when the TTL is unavailable.

## Multi-Dimensional Rate Limiting

The `@RateLimit` annotation is repeatable (`@Repeatable(RateLimits.class)`), allowing multiple rate limits on the same endpoint for defense in depth.

### Why Multi-Dimensional Limiting?

Single-dimension rate limiting has inherent vulnerabilities:

- **IP-only**: NAT/proxy aggregation causes collateral throttling (multiple users share one IP)
- **User-only**: Attackers can create multiple accounts to bypass limits
- **Email-only**: Attackers can target multiple emails from one IP

Multi-dimensional limiting applies independent constraints on different axes, forcing attackers to overcome multiple barriers simultaneously.

### Example: Password Reset Endpoint

The `/forgot-password` endpoint uses both IP and EMAIL limits:

```java
@PostMapping("/forgot-password")
@RateLimit(
    type = RateLimitType.EMAIL,
    keyExpression = "#request.email",
    limit = 3,
    windowSeconds = 600)  // 3 requests per 10 minutes per email
@RateLimit(
    type = RateLimitType.IP,
    limit = 30,
    windowSeconds = 3600)  // 30 requests per hour per IP
public ResponseEntity<RestApiResponse<EmptyResponse>> forgotPassword(
    @Valid @RequestBody ForgotPasswordRequest request) {
    // ...
}
```

**Attack scenarios this prevents**:

1. **Single attacker, single email**: EMAIL limit (3/10min) stops repeated requests
2. **Single attacker, multiple emails**: IP limit (30/hour) caps total requests across all emails
3. **Distributed attack (multiple IPs)**: Each email still has its own 3/10min limit

### When to Use Multi-Dimensional Limiting

| Endpoint Type              | Recommended Limits                                    | Rationale                                    |
|:---------------------------|:------------------------------------------------------|:---------------------------------------------|
| Password reset             | EMAIL + IP                                            | Prevent bombing + distributed attacks        |
| Email verification resend  | EMAIL + IP                                            | Same as password reset                       |
| Login                      | IP only                                               | User ID not available before authentication  |
| API key creation           | USER only                                             | Authenticated context, no email involved     |

## Implementation Matrix

When adding a new controller method, consult this matrix to apply the correct annotations:

| Tier               | Auth Required?             | `@RateLimit` Type      | `@Idempotent` Required? |
|:-------------------|:---------------------------|:-----------------------|:------------------------|
| Tier 1 (Public)    | No                         | `RateLimitType.IP`     | Yes (if POST/PUT)       |
| Tier 2 (Web Auth)  | `getCurrentUserRequired()` | `RateLimitType.USER`   | Optional                |
| Tier 3 (High Priv) | `getActiveUserRequired()`  | `RateLimitType.USER`   | Yes                     |
| Tier 4 (Device)    | `getCurrentUserRequired()` | `RateLimitType.USER`   | Yes (for data sync)     |

**Note**: For Tier 1 endpoints involving email operations (password reset, verification resend), consider adding EMAIL-based limits alongside IP limits for multi-dimensional protection.

## Idempotency Strategies Comparison

The project uses two complementary idempotency mechanisms at different layers:

### `@Idempotent` Annotation (Controller Layer)

| Aspect            | Description                                                                  |
|-------------------|------------------------------------------------------------------------------|
| Layer             | Controller (Redis-based distributed lock)                                    |
| Mechanism         | Redis key with SpEL expression + user ID                                     |
| Duplicate Request | Throws `ConflictException` → HTTP 409                                        |
| Response Body     | `ErrorResponse` with error code `COMMON_005`                                 |
| Use Case          | Prevent concurrent duplicate submissions (e.g., sync push, API key creation) |
| Key Scope         | Request-level (correlation ID, operation ID)                                 |

### Business-Layer Idempotent Window (Service Layer)

| Aspect            | Description                                                            |
|-------------------|------------------------------------------------------------------------|
| Layer             | Service (DB query-based)                                               |
| Mechanism         | `MailOutboxService.isIdempotentSkip()` checks DB for recent records    |
| Duplicate Request | Returns `EmptyResponse.ok(true)` with `idempotentSkip=true` → HTTP 200, except the password-reset request endpoints, which return the generic reset body with `idempotentSkip=false` |
| Response Body     | `RestApiResponse<EmptyResponse>` (success response)                    |
| Use Case          | Prevent email bombing from repeated user clicks                        |
| Key Scope         | Business-level (user + business type + recipient)                      |
| Window            | 10 minutes sliding window                                              |
| Audit             | `MAIL_IDEMPOTENT_SKIP` logged on skip                                  |

### Response Difference

| Scenario                    | `@Idempotent` Response          | Business-Layer Idempotent Skip Response |
|-----------------------------|---------------------------------|-----------------------------------------|
| Duplicate within window     | 409 Conflict + error message    | 200 OK + `idempotentSkip=true` (password reset always reports `false`) |
| User Experience             | Error shown to user             | Silent success, no error                |
| Frontend Handling           | Error toast/alert               | Normal success flow                     |

### When to Use Each

| Endpoint Type                | Recommended Strategy      | Rationale                                 |
|------------------------------|---------------------------|-------------------------------------------|
| Sync push, API key creation  | `@Idempotent` annotation  | Prevent concurrent race conditions        |
| Email resend                 | Business-layer idempotent | Better UX, prevent email bombing silently |
| Password reset               | Business-layer idempotent | Silently deduplicated, but the response must stay generic to preserve anti-enumeration |
| Payment, order creation      | `@Idempotent` annotation  | Explicit error for duplicate transactions |

## Example: Applying Governance

### Single-Dimension Rate Limiting (Tier 4)

```java
@RestController
@RequestMapping("/api/v1/sync")
public class SyncController {

    // Tier 4: Device API - USER-based limiting
    @PostMapping("/push")
    @RateLimit(type = RateLimitType.USER, limit = 100, windowSeconds = 60)
    @Idempotent(
        prefix = "SYNC_PUSH",
        keyExpression = "#request.syncCursor",
        includeUserId = true,
        expireSeconds = 30,
        message = "Sync request is being processed")
    public ApiResponse<Void> pushData(@RequestBody SyncPayload request) {
        CurrentUser user = currentUserProvider.getActiveUserRequired();
        // business logic...
    }
}
```

### Multi-Dimensional Rate Limiting (Tier 1 - Email Operations)

```java
@RestController
@RequestMapping("/api/v1/auth")
public class AuthController {

    // Tier 1: Public API - Multi-dimensional limiting
    @PostMapping("/forgot-password")
    @RateLimit(
        type = RateLimitType.EMAIL,
        keyExpression = "#request.email",
        limit = 3,
        windowSeconds = 600)  // Prevent email bombing
    @RateLimit(
        type = RateLimitType.IP,
        limit = 30,
        windowSeconds = 3600)  // Prevent distributed attacks
    public ResponseEntity<RestApiResponse<EmptyResponse>> forgotPassword(
        @Valid @RequestBody ForgotPasswordRequest request) {
        // business logic...
    }
}
```
