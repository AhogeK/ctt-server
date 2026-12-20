# Developer Handbook: Five Standard Operations

This handbook provides step-by-step instructions for five common development tasks in the CTT Server codebase.

## Table of Contents

1. [Adding Error Codes](#adding-error-codes)
2. [Adding Audit Events](#adding-audit-events)
3. [Adding Public Exceptions](#adding-public-exceptions)
4. [Adding Protected Interfaces](#adding-protected-interfaces)
5. [Using Mail Template Renderer](#using-mail-template-renderer)
6. [Implementing Email Verification](#implementing-email-verification)
7. [Account Lockout Configuration](#account-lockout-configuration)
8. [Password Reset Flow](#password-reset-flow)
9. [Logout Behavior](#logout-behavior)

---

## Adding Error Codes

### Design Principles

Error codes follow the format `{GROUP}_{NNN}` where:
- `GROUP`: Domain group (COMMON, AUTH, USER, MAIL, RATE_LIMIT, SECURITY, SYSTEM)
- `NNN`: Sequential three-digit number within the group

HTTP status codes are decoupled from error codes - multiple business error codes can share the same HTTP status.

### Standard Steps

**Step 1**: Add to `ErrorCode.java`

```java
// src/main/java/com/ahogek/cttserver/common/exception/ErrorCode.java
public enum ErrorCode {
    // ... existing codes ...

    // =========================================================================
    // AUTH - Add new authentication error
    // =========================================================================
    AUTH_013("OAuth state validation failed", HttpStatus.FORBIDDEN),
}
```

**Step 2**: Update `CONVENTIONS.md` Error Code Registry

```markdown
| Error Code | HTTP Status | Description                  | Added In |
|------------|-------------|------------------------------|----------|
| AUTH_013   | 403         | OAuth state validation failed | Week 3   |
| USER_014   | 401         | Current password incorrect    | v0.44.0  |
| USER_015   | 409         | Password already set          | v0.32.0  |
| AUTH_026   | 401         | Two-factor challenge or setup invalid/expired | v0.89.0 |
| AUTH_027   | 401         | Invalid TOTP or recovery code (including replay) | v0.89.0 |
| AUTH_028   | 409         | Two-factor already enabled                  | v0.89.0 |
| AUTH_029   | 409         | Two-factor not enabled                      | v0.89.0 |
| AUTH_030   | 403         | Action requires a 2FA re-check              | v0.89.0 |
| AUTH_031   | 403         | Recent authentication required              | v0.89.0 |
| AUTH_032   | 401         | Passkey challenge invalid or expired        | v0.90.0 |
| AUTH_033   | 401         | Passkey verification failed                 | v0.90.0 |
| AUTH_034   | 409         | Passkey already registered                  | v0.90.0 |
| AUTH_035   | 404         | Passkey not found or not owned              | v0.90.0 |
```

**Important**: Do NOT use HTTP status codes as error codes. Frontend needs precise error handling (e.g., distinguish "password wrong" vs "account locked" - both return 403).

---

## Adding Audit Events

**Details boundary.** Details carry security facts (reason, error code, state, counts, IDs), never
request or response bodies, display names, email addresses, credentials, passkey labels or
free-text provider errors. `resource_id` follows the same rule: use a stable non-personal
identifier, never an email or a key containing one. [ADR-0001](decisions/ADR-0001-audit-payload-boundary.md)
explains the decision; the current writers follow this boundary.

**Retention.** `ctt.audit.retention.days` defaults to 0 in the base profile, which keeps every row:
deletion is an operations/compliance decision, not something a local run does. The production
profile carries the approved **180-day** policy with whole-row deletion
([ADR-0002](decisions/ADR-0002-audit-retention-policy.md)); `AUDIT_RETENTION_DAYS` overrides it per
environment and `0` is the rollback switch. When a period is set, `AuditRetentionJob` deletes older
**whole rows** in bounded batches (not just IP/UA). `AUDIT_RETENTION_BATCH_SIZE` (1000) bounds each
delete, and the sweep uses `AUDIT_RETENTION_SWEEP_INTERVAL_MS` / `AUDIT_RETENTION_INITIAL_DELAY_MS`
(both one hour); a non-positive sweep interval or negative initial delay stops startup. The job logs
the effective policy at startup and every sweep's cutoff, deleted rows and duration; a failing sweep
logs its cutoff and the rows deleted before the exception, then rethrows so the scheduler still
records the failure. Changes to the period or deletion semantics require a new ADR.

### Audit Event Categories

| Category | Description                    | Examples                                                                                    |
|----------|--------------------------------|---------------------------------------------------------------------------------------------|
| IAM      | Identity and Access Management | LOGIN_SUCCESS, ACCOUNT_LOCKED, ACCOUNT_UNLOCKED                                             |
| EMAIL    | Email Verification             | EMAIL_VERIFICATION_SENT                                                                     |
| CRED     | Credential Management          | PASSWORD_CHANGED, API_KEY_REVOKED, PASSWORD_RESET_REQUESTED, PASSWORD_RESET_EMAIL_NOT_FOUND |
| DEVICE   | Device Management              | DEVICE_LINKED, DEVICE_UNLINKED                                                              |
| SECURITY | Security and Defense           | RATE_LIMIT_EXCEEDED, UNAUTHORIZED_ACCESS                                                    |

### Password Reset Audit Events

- `PASSWORD_RESET_REQUESTED` - Password reset token generated and requested
- `PASSWORD_RESET_EMAIL_NOT_FOUND` - Password reset requested for non-existent or inactive email (anti-enumeration)

### Login Session Audit Events

| Audit Action      | Description                                                              | Trigger Point                      |
|-------------------|--------------------------------------------------------------------------|------------------------------------|
| `SESSION_REVOKED` | One login session revoked from the account's session list (resource id = session id, details carry `kind`) | `LoginSessionService.revokeSession` |

### Data Export Audit Events

| Audit Action    | Description                                                                 | Trigger Point           |
|-----------------|-----------------------------------------------------------------------------|-------------------------|
| `DATA_EXPORTED` | The account's data was exported (details carry the session count and the requested offset) | `UserExportService.writeExport` |

### API Key Audit Events

| Audit Action        | Description                                                | Trigger Point                  |
|---------------------|------------------------------------------------------------|--------------------------------|
| `API_KEY_CREATED`   | New API key generated                                      | `ApiKeyServiceImpl.createApiKey` |
| `API_KEY_REVOKED`   | API key revoked                                            | `ApiKeyServiceImpl.revokeApiKey` |
| `API_KEY_DELETED`   | API key permanently deleted                                | `ApiKeyServiceImpl.deleteApiKey` |
| `API_KEY_USED`      | Successful API key authentication, **sampled to one row per key per hour** | `ApiKeyAuthenticationFilter.auditApiKeyUse` |
| `API_KEY_AUTH_FAILED` | Failed API key authentication (revoked/expired/malformed) | (Phase O: authentication filter) |
| `API_KEY_SCOPE_DENIED` | API key denied access due to insufficient scope | `ApiKeyScopeAspect` |

**Resource Type**: `ResourceType.API_KEY`

**Details**: `API_KEY_CREATED` includes `keyId` and `keyPrefix` (never raw key or hash). `API_KEY_REVOKED` includes `keyId`. `API_KEY_DELETED` includes `keyId`. `API_KEY_AUTH_FAILED` includes failure reason (revoked/expired/malformed/insufficient_scope).

### Two-Factor Audit Events

| Audit Action | Description | Trigger Point |
|---|---|---|
| `TOTP_ENABLED` | Two-factor authentication enabled | `TwoFactorService.confirm` |
| `TOTP_DISABLED` | Two-factor authentication disabled | `TwoFactorService.disable` |
| `TOTP_RECOVERY_CODES_REGENERATED` | Recovery codes replaced | `TwoFactorService.regenerate` |
| `TOTP_CHALLENGE_FAILED` | A second-factor login code was rejected | `LoginTwoFactorService.complete` |

**Resource Type**: `ResourceType.USER`

**Details**: reason only. Never include the TOTP secret, a submitted code, a recovery code, or a
recovery-code hash.

`TOTP_CHALLENGE_FAILED` is emitted from a method that holds no transaction of its own. That is
deliberate: audit events are published with `@TransactionalEventListener(AFTER_COMMIT)`, so an
enclosing transaction that rolls back would discard the failure record — precisely when the record
matters most. A rejected code must still consume the credential, and that write must survive the
rejection.

### Passkey Audit Events

| Audit Action | Description | Trigger Point |
|---|---|---|
| `PASSKEY_REGISTERED` | A passkey was registered | `PasskeyRegistrationService.finishRegistration` |
| `PASSKEY_RENAMED` | A passkey label changed | `PasskeyManagementService.rename` |
| `PASSKEY_DELETED` | A passkey was removed | `PasskeyManagementService.delete` |
| `PASSKEY_LOGIN_SUCCESS` | A passkey assertion completed login | `PasskeyAuthenticationService.finishAssertion` / `finishSecondFactor` |
| `PASSKEY_LOGIN_FAILED` | A passkey assertion was rejected | `PasskeyAuthenticationService.fail` |

**Resource Type**: `ResourceType.USER`

**Details**: a generic reason only. Never include the credential label, credential ID, public key,
challenge, signature, or user handle.

### API Key Authentication Rate Limiting

API key authentication failures are rate-limited per IP address to prevent brute-force attacks.

**Configuration** (in `application.yaml`):
```yaml
ctt:
  security:
    api-key:
      auth-failure-rate-limit: 10        # Max failures per window
      auth-failure-rate-limit-window-seconds: 60  # Window duration
```

**Behavior**:
- Failed API key authentication attempts are tracked per client IP in Redis
- When failures exceed the limit within the window, subsequent requests receive HTTP 429
- Rate-limited responses include a `Retry-After` header with the remaining seconds until the window resets (exact Redis TTL, falling back to the full window when TTL is unavailable), plus a `retryAfter` ISO-8601 timestamp in the response body
- Successful authentications are not rate-limited
- Rate limit counters auto-expire via Redis TTL

**Implementation**: `ApiKeyAuthenticationFilter` uses `RedisRateLimiter` for atomic rate limiting via Lua script.

### API Key Scope Enforcement

API key scope-based authorization uses `@RequiresApiKeyScope` annotation on controller methods.

**Behavior**:
- API key with required scope → allowed
- API key with `ADMIN` scope → allowed (supersedes all scopes)
- API key without required scope → 403 `AUTH_020` + `API_KEY_SCOPE_DENIED` audit event
- JWT-authenticated users → bypass scope check (already authenticated via web session)

**Usage**:
```java
@RequiresApiKeyScope(ApiKeyScope.WRITE)
@DeleteMapping("/{id}")
public ResponseEntity<Void> revokeApiKey(@PathVariable UUID id) {
    // Only API keys with WRITE scope, or JWT users, can access this endpoint
}
```

**Available Scopes**:
| Scope | Authority | Description |
|-------|-----------|-------------|
| `READ` | `ROLE_API_KEY_READ` | Read-only access (profile, statistics queries) |
| `WRITE` | `ROLE_API_KEY_WRITE` | Mutating access on user-owned resources |
| `SYNC` | `ROLE_API_KEY_SYNC` | Authorization to call sync engine endpoints |
| `ADMIN` | `ROLE_API_KEY_ADMIN` | Full administrative access (supersedes all) |

**Implementation**: `ApiKeyScopeAspect` (AOP) intercepts `@RequiresApiKeyScope` annotations.

### Sync Engine Endpoints

The sync engine provides bidirectional data synchronization with scope-based access control.

| Endpoint | Method | Description | Required Scope |
|----------|--------|-------------|----------------|
| `/api/v1/sync/pull` | POST | Pull latest changes from server | SYNC |
| `/api/v1/sync/push` | POST | Push local changes to server | SYNC |

**Behavior**:
- API key with SYNC scope → allowed
- API key with ADMIN scope → allowed (supersedes all scopes)
- API key without SYNC scope → 403 `AUTH_020` + `API_KEY_SCOPE_DENIED` audit event
- JWT-authenticated users → bypass scope check

**Protocol (implemented)**:
- `pull` — request `{ deviceId: UUID, lastPulledChangeId: long, replayFromChangeId?: long }`; response `{ changes: [{ changeId, sessionId, sessionUuid, op, serverVersion, happenedAt, projectName, language, startTime, endTime, clientModifiedAt, clientVersion, deleted }], nextCursor: long, hasMore: boolean }`. Two read paths: a plain pull queries from `max(persistedWatermark, clientCursor)` (a stale client cannot rewind the watermark), while a pull carrying `replayFromChangeId` queries from that value, capped by the watermark. `nextCursor` is always the end of the page actually delivered; the persisted watermark has its own monotonic guard in the upsert (`GREATEST`). No new changes → empty list + current cursor (idempotent). Device ownership is validated first (404 `COMMON_002`).
- `push` — request `{ deviceId: UUID, sessions: [{ sessionUuid, projectName, language, startTime, endTime, clientModifiedAt, clientVersion, deleted }] }`; response `{ nextCursor: long }`. Each session is looked up **including soft-deleted rows** and routed through `ConflictResolver`: `APPLY_INCOMING` → fields applied + `bumpServerVersion` + `UPSERT` change; `APPLY_DELETE` → soft delete + `DELETE` change; `KEEP_EXISTING` → no-op. New sessions start at server version 1; a client-deleted session the server never had is an idempotent no-op. The whole batch is one transaction (no partial application); the returned cursor is the user's max change id.
- Both endpoints: `@RequiresApiKeyScope(SYNC)` (JWT bypasses) and a **per-account** `@RateLimit(USER)` — `pull` 600 req / 60 s, `push` 120 req / 60 s, the account being the API-key owner — plus the installation-wide ceiling (`ctt.security.rate-limit.global-max-requests-per-second`, default 200) applied ahead of the bucket. Exceeding either → 429 `RATE_LIMIT_001` with `retryAfter`, audit `SYNC_PULL` / `SYNC_PUSH` against `CODING_SESSION` resource. The former shared `API` bucket was removed on 2026-11-05: it was keyed `rate_limit:api:{ClassName.methodName}` with no user component, so it capped the installation at roughly 320–430 devices and let one account draining its history starve every other account.
- Replay: the plugin sends `replayFromChangeId` equal to its own persisted cursor on **every** pull, so a page it failed to apply — or one generated just before the process died — is re-read on the next round instead of being skipped. It persists the cursor after each applied page, which is what makes the replay point exact. A server without the field answers `400`, and the plugin falls back to a plain pull for that server URL (re-probing hourly), so mixed-version deployments degrade instead of failing.

### Sync Audit Events

| Audit Action | Description | Trigger Point |
|--------------|-------------|---------------|
| `SYNC_PULL`  | Sync pull **failed** | `SyncPullService.pull` catch block |
| `SYNC_PUSH`  | Sync push **failed** | `SyncPushService.push` catch block |

**Resource Type**: `ResourceType.CODING_SESSION`

**Details**: Failed syncs log via `logFailure` carrying the error code name. Successful syncs are
**not** audited — they go to the application log instead (`"User {} pulled {} changes…"` /
`"User {} pushed {} sessions…"`). A pull is the plugin's heartbeat at 406–540 requests/day/device
(measured 2026-11-05), and success rows were 90% of `audit_logs`; the audit table now answers
"what went wrong", not "is the plugin alive".

### Sync Data Model (Phase T)

| Table | Entity | Purpose |
|-------|--------|---------|
| `coding_sessions` | `CodingSession` | Tracked coding activity; soft-delete via `is_deleted`/`deleted_at`; LWW via `client_version`/`server_version`; per-user unique on `session_uuid` |
| `session_changes` | `SessionChange` | Incremental change log (BIGSERIAL `change_id` watermark); `op` ∈ `UPSERT`/`DELETE` (ChangeOp enum, aligns with `chk_session_change_op`); scalar UUID refs keep the module dependency-light |
| `sync_cursors` | `SyncCursor` | Per-device pull watermark (`last_pulled_change_id`), composite PK `(user_id, device_id)`; monotonic advance guarded at both entity and bulk-update level; a poll that advances nothing writes no row |

**Design decisions:**
- Soft-deleted sessions are excluded from every read path by default; never hard-deleted (change-log propagation)
- `change_id` is a database sequence → safe monotonic pull cursor; per-user isolation enforced in every incremental query
- `server_version` is the per-session LWW counter; the push path resolves sessions by `session_uuid` (unique constraint), not by a server-version watermark — the index that suggested otherwise was dropped in `V20261105120000`
- Scalar UUID references (no JPA associations) keep the sync module independent of entity graph loading

### Sync Conflict Resolution (Phase U)

`ConflictResolver` decides which of two session states wins under last-write-wins semantics. Pure domain component (no Spring/persistence deps), consumed by the future push service.

Rules in priority order:

1. **Delete wins** — a soft-deleted state beats a live one; deletion is the strongest terminal state. Both-deleted falls through to version rules (a more recent delete of an already-deleted session is still a delete).
2. **Server version** — when both sides carry a server-assigned version (> 0), higher wins (replay/merge scenarios).
3. **Client version** — when server versions are equal or either side has no server version yet (fresh client submission carries `serverVersion == 0`), higher client version wins.
4. **Client modified at** — when client versions are also equal, later `clientModifiedAt` wins.

Identical states resolve to keep-existing, so re-submitting unchanged state is an idempotent no-op. The decision enum routes callers: `APPLY_INCOMING` (apply + log UPSERT), `APPLY_DELETE` (soft-delete + log DELETE), `KEEP_EXISTING` (leave row untouched).

### Set Password Audit Events

| Audit Action | Description |
|--------------|-------------|
| PASSWORD_SET | OAuth user set password for the first time |

### Standard Steps

**Step 1**: Add to `AuditAction.java`

```java
// src/main/java/com/ahogek/cttserver/audit/enums/AuditAction.java
public enum AuditAction {
    // ... existing actions ...

    /** New client device linked to user account. */
    DEVICE_LINKED("New client device linked to account");
}
```

**Step 2**: Publish Event in Business Code

```java
// In DeviceService.registerDevice(...)
auditLogService.logSuccess(
        userId, AuditAction.DEVICE_LINKED, ResourceType.DEVICE, device.getId().toString());
```

**Step 3**: Add to `AuditFixtures.java`

```java
// src/test/java/com/ahogek/cttserver/fixtures/AuditFixtures.java
public static Builder deviceRegistered(UUID deviceId) {
    return builder()
            .action(AuditAction.DEVICE_LINKED)
            .resourceType(ResourceType.DEVICE)
            .resourceId(deviceId.toString())
            .severity(SecuritySeverity.INFO);
}
```

---

## Adding Public Exceptions

### Exception Hierarchy

```
RuntimeException
  └── BusinessException (sealed)
        ├── ValidationException      ← 400
        ├── UnauthorizedException    ← 401
        ├── ForbiddenException       ← 403
        ├── ConflictException        ← 409
        ├── TooManyRequestsException ← 429
        └── NotFoundException        ← 404
```

### BusinessException (Base Class)

```java
// src/main/java/com/ahogek/cttserver/common/exception/BusinessException.java
public abstract sealed class BusinessException extends RuntimeException
        permits ValidationException,
                UnauthorizedException,
                ForbiddenException,
                ConflictException,
                TooManyRequestsException,
                NotFoundException {

    private final ErrorCode errorCode;
    private final String customMessage;

    protected BusinessException(ErrorCode errorCode) {
        this(errorCode, null);
    }

    protected BusinessException(ErrorCode errorCode, String customMessage) {
        super(customMessage != null ? customMessage : errorCode.message());
        this.errorCode = errorCode;
        this.customMessage = customMessage;
    }

    public ErrorCode errorCode() {
        return errorCode;
    }

    public ErrorResponse toErrorResponse() {
        return customMessage != null
                ? ErrorResponse.of(errorCode, customMessage)
                : ErrorResponse.of(errorCode);
    }
}
```

### Adding a New Exception

**Step 1**: Check if ErrorCode Exists

Verify the error code exists in `ErrorCode.java`. If not, add it first.

**Step 2**: Create Exception Class

Option A - Generic Exception (for simple cases):

```java
// Reuse existing ConflictException
throw new ConflictException(ErrorCode.USER_001, "Email already registered: " + email);
```

Option B - Domain-Specific Exception (for complex cases):

```java
// src/main/java/com/ahogek/cttserver/user/exception/AccountLockedException.java
package com.ahogek.cttserver.user.exception;

import com.ahogek.cttserver.common.exception.ErrorCode;
import com.ahogek.cttserver.common.exception.ForbiddenException;

/**
 * Thrown when user account is locked due to security violations.
 */
public class AccountLockedException extends ForbiddenException {
    public AccountLockedException(String username) {
        super(ErrorCode.AUTH_004,
              String.format("Account [%s] is locked. Please try again in 30 minutes.", username));
    }
}
```

**Step 3**: Use in Service Layer

```java
// In UserService.java
public User authenticate(String email, String password) {
    User user = userRepository.findByEmail(email)
            .orElseThrow(() -> new NotFoundException(ErrorCode.USER_004, "User not found"));

    if (user.isLocked()) {
        throw new AccountLockedException(user.getEmail());
    }

    // ... authentication logic
}
```

**Step 4**: No Handler Registration Required

`GlobalExceptionHandler` already handles all `BusinessException` subtypes. New exceptions automatically get:
- Structured WARN level logging
- Proper HTTP status mapping
- Trace ID correlation
- Error response serialization

**Step 5**: Write Tests

```java
@Test
@DisplayName("authenticate when account locked throws AccountLockedException")
void authenticate_whenAccountLocked_throwsException() {
    // Given
    var lockedUser = PersistedFixtures.lockedUser(entityManager);

    // When & Then
    assertThatThrownBy(() -> authService.authenticate(lockedUser.getEmail(), "password"))
            .isInstanceOf(AccountLockedException.class)
            .hasMessageContaining("locked");
}
```

---

## Adding Protected Interfaces

### Security Level Classification

| Level         | Access Pattern          | Typical Usage           |
|---------------|-------------------------|-------------------------|
| Public        | `@PublicApi`            | Login, register, health |
| Authenticated | Default (no annotation) | User profile, sync      |
| Role-based    | `@PreAuthorize`         | Admin operations        |

### Standard Steps

**Step 1**: Use `@PublicApi` for Public Endpoints

```java
// src/main/java/com/ahogek/cttserver/auth/AuthController.java
@RestController
@RequestMapping("/api/v1/auth")
public class AuthController {

    @PublicApi(reason = "User login endpoint")
    @PostMapping("/login")
    public ResponseEntity<LoginResponse> login(@Valid @RequestBody LoginRequest request) {
        // ... implementation
    }
}
```

**Step 2**: No Annotation for Protected Endpoints

Protected endpoints require no annotation - Spring Security blocks them by default:

```java
// src/main/java/com/ahogek/cttserver/user/UserController.java
@RestController
@RequestMapping("/api/v1/users")
public class UserController {

    // This endpoint requires authentication (no @PublicApi = protected)
    @GetMapping("/me")
    public ResponseEntity<UserResponse> getMe(CurrentUser user) {
        return ResponseEntity.ok(userService.findById(user.id()));
    }
}
```

**Current Protected Endpoints**:

| Endpoint               | Auth | Description                                                                                                                                                         | Since  |
|------------------------|------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------|--------|
| `GET /api/v1/users/me` | JWT or API key | Current user profile (id, email, displayName, emailVerified, emailChangePending, hasPassword, createdAt, lastLoginAt, termsVersion). Excludes sensitive fields (passwordHash, lastLoginIp, version). | 0.34.0 |

**Step 3**: Add Security Tests

```java
// src/test/java/com/ahogek/cttserver/user/UserControllerTest.java
@BaseControllerSliceTest(UserController.class)
class UserControllerTest {

    @Autowired MockMvcTester mvc;

    @MockitoBean UserService userService;

    @Test
    @WithMockUser(username = "test@example.com")
    @DisplayName("GET /me - authenticated user returns profile")
    void getMe_whenAuthenticated_returnsProfile() {
        given(userService.findById(any())).willReturn(mockUserResponse());

        assertThat(mvc.get().uri("/api/v1/users/me")).hasStatusOk();
    }

    @Test
    @DisplayName("GET /me - unauthenticated returns 401")
    void getMe_whenUnauthenticated_returns401() {
        assertThat(mvc.get().uri("/api/v1/users/me")).hasStatus(HttpStatus.UNAUTHORIZED);
    }
}
```

---

## Using Mail Template Renderer

### Overview

The Mail Template Renderer provides type-safe email template rendering using Thymeleaf with strongly-typed DTOs (sealed interface + records).

### Architecture

```
MailTemplateData (sealed interface)
├── EmailVerificationTemplateData (record)
└── PasswordResetTemplateData (record)

MailTemplateRenderer (interface)
└── ThymeleafMailTemplateRenderer (implementation)
```

### Standard Steps

**Step 1**: Create Template Data

```java
import com.ahogek.cttserver.mail.template.EmailVerificationTemplateData;

var data = new EmailVerificationTemplateData(
    "username",
    "https://example.com/verify?token=abc123",
    Duration.ofMinutes(15)
);
```

**Step 2**: Inject and Use Renderer

```java
@Service
public class AuthService {
    private final MailTemplateRenderer templateRenderer;
    private final JavaMailSender mailSender;

    public void sendVerificationEmail(User user, String token) {
        var data = new EmailVerificationTemplateData(
            user.getEmail(),
            buildVerificationLink(token),
            Duration.ofMinutes(15)
        );

        String html = templateRenderer.renderHtml(data);
        String text = templateRenderer.renderText(data);

        MimeMessage message = mailSender.createMimeMessage();
        MimeMessageHelper helper = new MimeMessageHelper(message, true, StandardCharsets.UTF_8.name());
        helper.setTo(user.getEmail());
        helper.setSubject("Verify Your Email");
        helper.setText(html, text);

        mailSender.send(message);
    }
}
```

### Template Files

Templates are located in `src/main/resources/mail-templates/`:

```
mail-templates/
├── layout/base.html              # Shared layout (header, footer, brand colors)
├── email-verification.html       # Verification email HTML
├── email-verification.txt        # Verification email plain text
├── password-reset.html           # Password reset email HTML
└── password-reset.txt            # Password reset email plain text
```

### Adding New Template Types

**Step 1**: Create Template Data Record

```java
public record WelcomeEmailTemplateData(String username, String welcomeLink) implements MailTemplateData {
    public WelcomeEmailTemplateData {
        Objects.requireNonNull(username);
        Objects.requireNonNull(welcomeLink);
    }

    @Override
    public String getTemplateName() {
        return "welcome-email";
    }

    @Override
    public Map<String, Object> getVariables() {
        return Map.of("username", username, "welcomeLink", welcomeLink);
    }
}
```

**Step 2**: Create Template Files

Create `welcome-email.html` and `welcome-email.txt` in `src/main/resources/mail-templates/`.

**Step 3**: Use in Service

```java
var data = new WelcomeEmailTemplateData(user.getName(), welcomeLink);
String html = templateRenderer.renderHtml(data);
```

### Testing

```java
@SpringBootTest(classes = {MailTemplateConfig.class, ThymeleafMailTemplateRenderer.class})
class MailTemplateRendererTest {
    @Autowired private MailTemplateRenderer renderer;

    @Test
    void shouldRenderEmail() {
        var data = new EmailVerificationTemplateData("user", "https://example.com", Duration.ofMinutes(15));
        String html = renderer.renderHtml(data);

        assertThat(html).contains("user").contains("https://example.com");
    }
}
```

---

## Implementing Email Verification

### Overview

Email verification uses one-time tokens with 24h expiration and SHA-256 hashing for security.

### Architecture

```
User clicks email link
        ↓
GET /api/v1/auth/verify-email?token=abc123
        ↓
EmailVerificationController.verifyEmail(token)
        ↓
EmailVerificationService.verify(token)
        ↓
1. Hash token (SHA-256)
2. Find by hash
3. Validate status (not expired/consumed/revoked)
4. Load user
5. Consume token + verify user
6. Revoke other tokens
7. Log audit event
```

### Key Design Decisions

1. **Token Hashing**: Raw tokens never stored, only SHA-256 hashes (prevents DB breach token theft)
2. **Dynamic Status**: No status column - derived from `consumed_at`, `revoked_at`, `expires_at` timestamps
3. **One-Time Use**: Token consumed on first use, all other user tokens revoked
4. **Audit Trail**: Every verification logged with `SecuritySeverity.INFO`

### Token Status Priority

```java
// EmailVerificationToken.determineStatus()
if (revokedAt != null) return REVOKED;      // Admin action
if (consumedAt != null) return CONSUMED;    // Already used
if (Instant.now().isAfter(expiresAt)) return EXPIRED;
return VALID;
```

### Error Handling

| Scenario              | Error Code | HTTP Status |
|-----------------------|------------|-------------|
| Token not found       | `MAIL_006` | 401         |
| Token expired         | `MAIL_005` | 401         |
| Token already used    | `MAIL_006` | 401         |
| Token revoked         | `MAIL_006` | 401         |
| User already verified | `USER_001` | 400         |

### Testing

```java
@BaseRepositoryTest
class EmailVerificationTokenRepositoryTest {

    @Test
    @DisplayName("findByTokenHash returns token when exists")
    void findByTokenHash_returnsToken_whenExists() {
        var token = PersistedFixtures.emailVerificationToken(entityManager);
        entityManager.flush();

        var found = repository.findByTokenHash(token.getTokenHash());

        assertThat(found).isPresent();
    }
}
```

---

## Account Lockout Configuration

### Configuration Properties

| Property                                       | Default | Description                                             |
|------------------------------------------------|---------|---------------------------------------------------------|
| `ctt.security.password.max-failed-attempts`    | 5       | Maximum failed login attempts before lockout            |
| `ctt.security.password.lock-duration`          | 30m     | Lockout duration after max attempts reached             |
| `ctt.security.password.failure-window-seconds` | 900     | Sliding window for failed attempt counting (15 minutes) |
| `ctt.security.password.storage`                | DB      | Storage strategy (DB or REDIS)                          |

### Behavior

- Failed login attempts are tracked per user
- Attempts within the sliding window are accumulated
- Account is locked when max attempts reached
- Locked accounts are automatically unlocked after lockout period
- Successful login clears failed attempt counter

### Lockout Architecture

The lockout system uses a **Facade Pattern** to decouple failure counting from the main login flow:

```
AuthController → UserLoginService → LoginAttemptService → LockoutStrategyPort
                                            ↓
                                  LoginAttemptRepository
                                  UserRepository
```

**Entry Points:**

| Method                     | Purpose                            | Caller                                             |
|----------------------------|------------------------------------|----------------------------------------------------|
| `checkLockStatus(user)`    | Pre-login lock check + auto-unlock | `UserLoginService.validateUserStatus()`            |
| `recordFailure(email, ip)` | Record failed attempt              | `UserLoginService.handleFailedLogin()`             |
| `recordSuccess(email)`     | Clear failure state on success     | `UserLoginService.login()`, `PasswordResetService` |
| `isLocked(email)`          | Check lock status (predicate)      | Future use / admin tools                           |

**Storage Strategy:**
- `DbLockoutStrategy` uses `login_attempts` table (SHA-256 hashed email/IP) for sliding window counting
- `RedisLockoutStrategy` stub exists for future distributed deployment
- Switch via `ctt.security.password.lockout.storage` property

**Auto-Unlock (Hybrid Model):**
1. **Lazy unlock** (precise): `checkLockStatus()` checks if earliest attempt + lockDuration < now, then reactivates user
2. **Scheduled sweep** (safety-net): `LoginAttemptCleanupScheduler.unlockExpiredAccounts()` runs hourly, unlocks accounts with no recent attempts in the failure window

**Transaction Boundary:**
`LoginAttemptService` methods use `REQUIRES_NEW` propagation to ensure security records are not rolled back by outer transaction failures (e.g., bad password).

**Audit Events:**

| Operation              | Audit Action       | Trigger Point                                                  |
|------------------------|--------------------|----------------------------------------------------------------|
| Brute-force lock       | `ACCOUNT_LOCKED`   | `recordFailure()` when threshold reached                       |
| Lazy unlock            | `ACCOUNT_UNLOCKED` | `checkLockStatus()` when lockout expired                       |
| Password reset unlock  | `ACCOUNT_UNLOCKED` | `PasswordResetService.resetPassword()` when locked user resets |
| Scheduled sweep unlock | `ACCOUNT_UNLOCKED` | `unlockExpiredAccounts()` per unlocked user                    |

**Locked Response Format:**

When a locked user attempts login, the response includes:

| Component      | Value                                         |
|----------------|-----------------------------------------------|
| HTTP Status    | 403 Forbidden                                 |
| HTTP Header    | `Retry-After: <seconds>` (RFC 7231 compliant) |
| Error Code     | `AUTH_004`                                    |
| Response Field | `retryAfter` (ISO-8601 timestamp)             |

Example response:
```json
{
  "code": "AUTH_004",
  "message": "Account locked",
  "details": [],
  "traceId": "...",
  "httpStatus": 403,
  "timestamp": "2026-04-10T...",
  "retryAfter": "2026-04-10T06:30:00Z"
}
```

---

## Password Reset Flow

### Overview

Password reset uses one-time tokens with 1-hour expiration, SHA-256 hashing, and automatic session revocation (Kill Switch) on successful reset.

### Architecture

```
User requests reset
        ↓
POST /api/v1/auth/password-reset/request {"email": "..."}
        ↓
PasswordResetService.requestReset(email)
        ↓
1. Find user by email (anti-enumeration: always returns 200)
2. Generate 64-byte random token
3. Hash token (SHA-256)
4. Store in password_reset_tokens table
5. Queue email via mail_outbox
6. Return 200 (even if email not found)
        ↓
User clicks reset link
        ↓
POST /api/v1/auth/password-reset/confirm {"token": "...", "newPassword": "..."}
        ↓
PasswordResetService.resetPassword(token, newPassword)
        ↓
1. Hash token (SHA-256)
2. Find by hash
3. Validate status (not expired/consumed/revoked)
4. Validate new password ≠ old password
5. Update password (BCrypt)
6. Consume token (consumedAt = now)
7. Kill Switch: revokeAllUserTokens(userId, Instant.now())
8. Account unlock (if locked): loginAttemptService.recordSuccess(email)
9. Log audit event
10. Return 200
```

### Endpoints

| Endpoint                                   | Method | Description                                                                          |
|--------------------------------------------|--------|--------------------------------------------------------------------------------------|
| `POST /api/v1/auth/password-reset/request` | POST   | Request password reset — body: `{"email": "..."}` → 200 (always, anti-enumeration)   |
| `POST /api/v1/auth/password-reset/confirm` | POST   | Confirm password reset — body: `{"token": "...", "newPassword": "..."}` → 200 or 401 |
| `POST /api/v1/auth/forgot-password`        | POST   | Alias for `/password-reset/request`                                                  |

### Key Design Decisions

1. **Token Hashing**: Raw tokens never stored, only SHA-256 hashes (prevents DB breach token theft)
2. **Anti-Enumeration**: Request endpoint always returns 200 regardless of email existence
3. **One-Time Use**: Token consumed on first use (`consumedAt` set), optimistic locking prevents TOCTOU
4. **Session Revocation (Kill Switch)**: All `refresh_tokens` revoked on successful reset via `refreshTokenRepository.revokeAllUserTokens(userId, Instant.now())`
5. **Account Unlock Side-Effect**: Locked accounts auto-unlocked on password reset via `loginAttemptService.recordSuccess(email)`
6. **Rate Limiting**:
   - Request: 3 requests per 10min per EMAIL
   - Confirm: 15 requests per 10min per IP

### Token Lifecycle

```java
// PasswordResetToken.determineStatus()
if (revokedAt != null) return REVOKED;      // Admin action
if (consumedAt != null) return CONSUMED;    // Already used
if (Instant.now().isAfter(expiresAt)) return EXPIRED;
return VALID;
```

| Property       | Value                               |
|----------------|-------------------------------------|
| Token size     | 64 bytes random                     |
| Hash algorithm | SHA-256                             |
| TTL            | 1 hour                              |
| Storage        | `password_reset_tokens` table       |
| Consumption    | Optimistic locking (version column) |

### Error Handling

| Scenario                       | Error Code             | HTTP Status |
|--------------------------------|------------------------|-------------|
| Token expired                  | `AUTH_002`             | 401         |
| Token invalid/consumed/revoked | `AUTH_003`             | 401         |
| Same password as old           | `PASSWORD_SAME_AS_OLD` | 409         |

### Testing Approach

```java
@BaseIntegrationTest
class PasswordResetE2ETest {

    @Autowired JdbcClient jdbcClient;
    @Autowired MailOutboxRepository mailOutboxRepository;

    @Test
    @DisplayName("should extract token from mail_outbox and reset password")
    void shouldResetPassword_whenValidToken() {
        // Given: User requests reset
        var response = mvc.post().uri("/api/v1/auth/password-reset/request")
                // Tests run with a blank hCaptcha site key, so no captcha token is required
                .body(new PasswordResetRequest("user@example.com", null))
                .exchange();
        assertThat(response).hasStatusOk();

        // When: Extract token from mail_outbox
        var outbox = mailOutboxRepository.findLatestByRecipient("user@example.com");
        var token = extractTokenFromEmail(outbox.getContent());

        // Then: Confirm reset
        var confirmResponse = mvc.post().uri("/api/v1/auth/password-reset/confirm")
                .body(new PasswordResetConfirm(token, "newSecurePassword123!"))
                .exchange();
        assertThat(confirmResponse).hasStatusOk();
    }

    @Test
    @DisplayName("should expire token after 1 hour using JdbcClient time travel")
    void shouldFail_whenTokenExpired() {
        var token = createResetToken("user@example.com");

        // Time travel: set expires_at to 2 hours ago
        jdbcClient.sql("""
            UPDATE password_reset_tokens
            SET expires_at = NOW() - INTERVAL '2 hours'
            WHERE token_hash = :hash
            """)
            .param("hash", sha256(token))
            .update();

        var response = mvc.post().uri("/api/v1/auth/password-reset/confirm")
                .body(new PasswordResetConfirm(token, "newPassword123!"))
                .exchange();
        assertThat(response).hasStatus(HttpStatus.UNAUTHORIZED);
    }
}
```

### Audit Events

| Operation       | Audit Action                     | Trigger Point                                            |
|-----------------|----------------------------------|----------------------------------------------------------|
| Reset requested | `PASSWORD_RESET_REQUESTED`       | `requestReset()` when user found                         |
| Email not found | `PASSWORD_RESET_EMAIL_NOT_FOUND` | `requestReset()` when email not found (anti-enumeration) |
| Reset confirmed | `PASSWORD_CHANGED`               | `resetPassword()` on success                             |

---

## Password Management

Password management covers first-time password setup for OAuth-only users and password changes for users who already have a password.

### Endpoints

| Endpoint                                | Method | Description                                                                                     |
|-----------------------------------------|--------|-------------------------------------------------------------------------------------------------|
| `POST /api/v1/users/me/password/set`    | POST   | First-time password setup for users without a password — body: `{"newPassword": "..."}` → 200   |
| `POST /api/v1/users/me/password/change` | POST   | Change password — body: `{"currentPassword": "...", "newPassword": "..."}` → 200                |

### Authentication & Rate Limiting

- **Authentication**: Requires JWT Bearer token
- **Rate Limited**: 5 requests per minute per user (`@RateLimit(type = USER)`)
- **Request Encoding**: Passwords are base64-encoded by the frontend; the server stores and compares them as-is

### Error Handling

| Scenario                         | Error Code             | HTTP Status |
|----------------------------------|------------------------|-------------|
| User not found                   | `USER_004`             | 404         |
| Current password wrong           | `USER_014`             | 401         |
| New password same as old         | `PASSWORD_SAME_AS_OLD` | 409         |
| User has no password (defensive) | `USER_015`             | 409         |
| Weak new password                | `COMMON_003`           | 400         |

### Audit Events

| Operation        | Audit Action     | Trigger Point                    |
|------------------|------------------|----------------------------------|
| Password set     | `PASSWORD_SET`   | `setPassword()` on success       |
| Password changed | `PASSWORD_CHANGED` | `changePassword()` on success  |

---

## Logout Behavior

The application provides two logout endpoints with different scopes:

### Single Session Logout (`POST /api/v1/auth/logout`)

- **Authentication**: Requires JWT Bearer token + request body with `refreshToken`
- **Behavior**: Revokes the specified refresh token for the authenticated user
- **Idempotent**: Calling logout with an already-revoked token returns 200 (no-op)
- **BOLA Protection**: `LogoutService` verifies the refresh token belongs to the authenticated user. If a user attempts to revoke another user's token, the operation silently returns without revoking, and a security audit event is logged.
- **Response**: `RestApiResponse<Void>` with `success: true`
- **Error Codes**:
  - `400 COMMON_003` — Validation error (blank/null refreshToken)
  - `401 AUTH_001` — Unauthorized (missing or invalid JWT)

### Global Logout / Kill Switch (`POST /api/v1/auth/logout-all`)

- **Authentication**: Requires JWT Bearer token (no request body)
- **Behavior**: Revokes ALL active refresh tokens for the authenticated user
- **Rate Limited**: 5 requests per minute per user (`@RateLimit(type = USER)`)
- **Use Case**: User suspects account compromise, wants to terminate all sessions
- **Response**: `RestApiResponse<Void>` with `success: true`
- **Error Codes**:
  - `401 AUTH_001` — Unauthorized (missing or invalid JWT)
  - `429 COMMON_004` — Rate limit exceeded

### Implementation Notes

Both endpoints use `@AuthenticationPrincipal CurrentUser` for user identity extraction. The `JwtToCurrentUserConverter` transforms the JWT into a `CurrentUser` object during Spring Security filter processing. Controllers should NEVER use `@AuthenticationPrincipal Jwt` — the principal is always `CurrentUser`.

### E2E Test Coverage

`LogoutIntegrationTest` (11 tests, 3 @Nested groups) covers:

| Test Group                  | Scenarios                                                                             | Key Assertions                                                         |
|-----------------------------|---------------------------------------------------------------------------------------|------------------------------------------------------------------------|
| Single Session Logout       | Normal logout, idempotent, blank/null token, BOLA attack, non-existent, expired token | DB: `revoked_at IS NOT NULL`, active count, 400 COMMON_003, audit logs |
| Global Logout / Kill Switch | Multi-device revoke (3 devices), idempotent with no tokens                            | DB: 0 active tokens, all tokens rejected on /refresh, audit logs       |
| Unauthenticated Access      | No JWT on /logout, no JWT on /logout-all                                              | 401 Unauthorized                                                       |

**Test infrastructure**: `@BaseIntegrationTest` + `JdbcClient` for DB assertions + `TokenUtils.hashToken()` for token hash lookups + audit log verification.

---

## Terms Acceptance

### Overview

 Users must accept the current terms version before accessing protected endpoints. The accepted version is tracked in the JWT, and a filter validates it on each request. The current version is server-owned; version 1.1.0 covers both the JetBrains plugin and the VS Code extension under the shared "Editor Plugin" definition, with third-party terms kept provider-specific.

### Architecture

```
User accesses protected endpoint
        ↓
TermsCheckFilter reads termsVersion from the authenticated identity
        ↓
Claim present and equal to the current version?
        ├── Yes → Continue to endpoint
        └── No (missing, blank or outdated) → 403 AUTH_019
        ↓
POST /api/v1/auth/terms/accept (JWT, no body)
        ↓
UserService.acceptTermsAndIssueTokens(userId, sessionId)
        ↓
1. Update user.termsAcceptedAt and user.termsVersion
2. Issue new access and refresh tokens
3. Audit TERMS_ACCEPTED
```

### Endpoints

| Endpoint                         | Method | Description                                                        |
|----------------------------------|--------|--------------------------------------------------------------------|
| `POST /api/v1/auth/terms/accept` | POST   | Accept the current terms version (requires JWT, no request body) → 200 |

### Error Handling

| Scenario                                      | Error Code | HTTP Status |
|-----------------------------------------------|------------|-------------|
| Terms claim missing, blank or outdated        | `AUTH_019` | 403         |
| Registration supplies an unexpected version   | `USER_008` | 400         |

### API Key Authentication Flow (Phase O)

Plugin/device clients present API keys via `Authorization: Bearer cttak_<prefix>_<secret>`.
`ApiKeyAuthenticationFilter` (in `auth/apikey/client/`) runs **before** Spring Security's
JWT resource server filter:

1. Extract `Authorization` header; if missing or not `Bearer`, fall through to JWT chain.
2. Validate prefix marker `cttak_`; if not an API key, fall through to JWT chain.
3. Hash raw key (SHA-256, `ApiKeyHasher`) and lookup via `ApiKeyRepository.findByKeyHash`.
   - Unknown hash → `AUTH_010` (401).
4. Reject if `revokedAt != null` → `AUTH_012` (403); if `expiresAt <= now` → `AUTH_011` (401).
5. Resolve holder `User`; reject if status != ACTIVE → `AUTH_004`/`AUTH_005`/`AUTH_006`/`AUTH_022` (403, per status).
6. Synchronous `apiKey.touchLastUsed(now)` then set `SecurityContext` with `ApiKeyPrincipal`.
7. Audit: `API_KEY_USED` (success, **sampled to one row per key per hour** — see `auditApiKeyUse`) or `API_KEY_AUTH_FAILED` with failure reason (never sampled).

See `ApiKeyAuthenticationFilter.java` and `ApiKeyServiceImpl.java#validateAndTouch`.

### API Key Filter Order and Token Resolution

The security filter chain splits the `Authorization: Bearer …` header between API keys and JWTs
without ever feeding an API key value to the JWT decoder:

| Position | Filter                                      | Responsibility                                                                 |
|----------|---------------------------------------------|---------------------------------------------------------------------------------|
| 1 (early) | `ApiKeyAuthenticationFilter`                | Validates `Authorization: Bearer cttak_*`. On success populates `SecurityContext`.   |
| 2        | `BearerTokenAuthenticationFilter` (JWT)      | Uses `ApiKeyAwareBearerTokenResolver` to extract the Bearer token.                  |

`ApiKeyAwareBearerTokenResolver` is registered as a Spring `@Bean` in `SecurityConfig` and is built
from the shared `SecurityProperties.apiKey().headerPrefix()` and the public `ApiKeyHasher.KEY_PREFIX_MARKER`.
It returns `null` whenever the token looks like an API key (e.g. `cttak_…`), so the JWT filter skips
without throwing `AUTH_003`. Configuration changes to either prefix (via `ctt.security.api-key.*`) keep the
resolver in lockstep with `ApiKeyAuthenticationFilter` automatically.

After both filters run, `SpringSecurityCurrentUserProvider.getCurrentUser()` returns the embedded
`CurrentUser` from the `ApiKeyPrincipal`, so downstream code (`getCurrentUserRequired()`,
`getActiveUserRequired()`) works for both authentication types without an extra database lookup.

When an inactive user state is detected during `ApiKeyServiceImpl.validateAndTouch`, the request is
rejected with `AUTH_004` / `AUTH_005` / `AUTH_006` / `AUTH_022` before `last_used_at` is updated — see
`ApiKeyServiceImpl.createUserInactiveException` for the mapping.

### API Key Error Codes

| Scenario                          | Error Code | HTTP Status |
|-----------------------------------|------------|-------------|
| API key invalid / not found / BOLA| `AUTH_010` | 401         |
| API key expired                   | `AUTH_011` | 401         |
| API key revoked                   | `AUTH_012` | 403         |
| API key missing required scope    | `AUTH_020` | 403         |
| API key header malformed          | `AUTH_021` | 401         |
| Per-user key limit exceeded       | `AUTH_024` | 409         |
| Active keys must be revoked before deletion | `AUTH_023` | 409         |
| Device not found / not owned        | `COMMON_002` | 404         |
| Device already registered to another user | `DEVICE_001` | 409         |

**API Key holder's user status rejections (Phase O):**

| User Status              | Error Code | HTTP Status |
|--------------------------|------------|-------------|
| Account locked           | `AUTH_004` | 403         |
| Account suspended        | `AUTH_005` | 403         |
| Email not verified       | `AUTH_006` | 403         |
| Account deactivated      | `AUTH_022` | 403         |

### Error Response Examples

**AUTH_019 — Terms version missing, blank or outdated**:
```json
{
  "code": "AUTH_019",
  "message": "Terms version expired, please re-accept",
  "details": [],
  "traceId": "...",
  "httpStatus": 403,
  "timestamp": "2026-05-08T..."
}
```

### Key Design Decisions

1. **JWT-Based Tracking**: Terms version is carried by the JWT claim into the authenticated
   identity, then validated by the filter on each web-session request
2. **Version Comparison**: Filter compares JWT `termsVersion` against current config value
3. **Graceful Enforcement**: Only protected endpoints blocked; public endpoints (login, register) remain accessible
4. **Audit Trail**: Terms acceptance logged with `TERMS_ACCEPTED`; the one-time backfill that
   withdraws consent recorded without a user action logs `TERMS_CONSENT_REVOKED`
5. **No implicit OAuth consent**: OAuth-only registration never writes
   `termsAcceptedAt`/`termsVersion`. Password registration records the explicit version carried by
   the registration request, and `POST /api/v1/auth/terms/accept` records acceptance for an existing
   session. A null web-token version is treated as not accepted, not as a pre-terms compatibility
   exemption. API keys are exempt while valid; the historical backfill revokes keys whose owner's
   consent was implicit.

---

## Idempotent Skip Behavior

### Overview

`MailOutboxService` implements a business-layer idempotent window to prevent duplicate email requests when users repeatedly click send buttons (e.g., resend verification, password reset).

### Mechanism

| Component       | Value                                                                                                                |
|-----------------|----------------------------------------------------------------------------------------------------------------------|
| Window Duration | 10 minutes (`IDEMPOTENT_WINDOW = Duration.ofMinutes(10)`)                                                            |
| Check Condition | Same user + same business type + same recipient + active status (PENDING/SENDING/SENT) + record exists within window |
| Response        | `EmptyResponse.ok(true)` with `idempotentSkip=true`                                                                  |
| HTTP Status     | 200 (user-friendly, no error thrown)                                                                                 |
| Audit Event     | `MAIL_IDEMPOTENT_SKIP` logged when skip occurs                                                                       |

### Affected APIs

| Endpoint                                   | Business Type        |
|--------------------------------------------|----------------------|
| `POST /api/v1/auth/resend-verification`    | `EMAIL_VERIFICATION` |
| `POST /api/v1/auth/password-reset/request` | `PASSWORD_RESET`     |

### Implementation Flow

```
User requests resend
        ↓
MailOutboxService.queueEmail()
        ↓
1. Check isIdempotentSkip(userId, businessType, recipient)
2. Query: SELECT FROM mail_outbox WHERE user_id=? AND business_type=? AND recipient=? AND status IN (PENDING,SENDING,SENT) AND created_at > NOW() - 10min
3. If found → return EmptyResponse.ok(true) with idempotentSkip=true + log MAIL_IDEMPOTENT_SKIP
4. If not found → queue new email → return EmptyResponse.ok(true) with idempotentSkip=false
```

### Purpose

- Prevents email bombing from repeated user clicks
- Returns 200 instead of 409 (better UX, no error message)
- Audit trail tracks skipped requests for monitoring
- Complements `@Idempotent` annotation (different layer, different response strategy)

---

## Login Metadata Implementation Checklist

When implementing a new login/registration flow, verify that User entity timestamp fields are updated:

| Field | Type | When to Set | Where to Set |
|---|---|---|---|
| `lastLoginAt` | `Instant` | Every successful login/registration | Service layer after authentication |
| `lastLoginIp` | `String` (IPv4/IPv6) | Email/password login only | Service layer using `RequestContext.current().map(RequestInfo::clientIp)` |
| `emailVerifiedAt` | `Instant` | Email verification completed | `User.verifyEmail()` entity method |
| `termsAcceptedAt` | `Instant` | Terms accepted | Service layer after terms validation |

**Common mistake**: Implementing authentication + token generation + audit logging but forgetting to update `lastLoginAt`. Always check `User.java` getters/setters after implementing a new login flow.

---

## Quick Reference

### Operation Entry Points

| Operation       | Entry Point                | Checklist                                                                                         |
|-----------------|----------------------------|---------------------------------------------------------------------------------------------------|
| Add Error Code  | `ErrorCode.java`           | 1. Add to enum 2. Update CONVENTIONS.md                                                           |
| Add Audit Event | `AuditAction.java`         | 1. Add to enum 2. Publish in Service 3. Add to Fixtures                                           |
| Add Exception   | Module package             | 1. Verify ErrorCode 2. Extend BusinessException 3. Write tests                                    |
| Add Interface   | Controller class           | 1. Use @PublicApi for public 2. No annotation for protected 3. Write tests                        |
| Email Verify    | `EmailVerificationService` | 1. Token hash lookup 2. Status validation 3. User activation                                      |
| Lockout Check   | `LoginAttemptService`      | 1. checkLockStatus() pre-login 2. recordFailure() on auth fail 3. recordSuccess() on auth success |

### File Locations

```
src/main/java/com/ahogek/cttserver/
├── common/exception/ErrorCode.java           # Error codes
├── common/exception/BusinessException.java   # Base exception
├── common/utils/TokenUtils.java              # Token generation & hashing
├── audit/enums/AuditAction.java              # Audit events
├── auth/EmailVerificationController.java     # Email verification endpoints
├── auth/service/EmailVerificationService.java # Verification business logic
├── auth/infrastructure/security/PublicApi.java # Public API annotation
└── common/config/SecurityConfig.java         # Security rules

src/test/java/com/ahogek/cttserver/
└── fixtures/AuditFixtures.java               # Test fixtures
```

---

Built with consistency in mind. Follow these patterns to maintain code quality and predictability.
