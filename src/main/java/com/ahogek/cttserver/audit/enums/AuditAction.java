package com.ahogek.cttserver.audit.enums;

/**
 * Standardized audit actions following bipartite naming grammar.
 *
 * <p>Naming convention: [DOMAIN]_[LIFECYCLE_STATE]
 *
 * <p>Examples: LOGIN_FAILED, API_KEY_REVOKED, EMAIL_VERIFICATION_SENT
 *
 * <p>This structure enables:
 *
 * <ul>
 *   <li>Prefix-based filtering for domain-specific queries
 *   <li>Suffix-based aggregation for lifecycle state analysis
 *   <li>State machine reconstruction from audit logs
 * </ul>
 *
 * @author AhogeK [ahogek@gmail.com]
 * @since 2026-03-16
 */
public enum AuditAction {

    // ==========================================
    // Identity and Access Management (IAM)
    // ==========================================

    /** User registration requested. */
    REGISTER_REQUESTED("User registration requested"),

    /** User registration completed successfully. */
    REGISTER_SUCCESS("User registration completed"),

    /** Successful authentication. */
    LOGIN_SUCCESS("Successful login"),

    /** Failed authentication attempt (bad credentials, locked account, etc.). */
    LOGIN_FAILED("Failed login attempt"),

    /** User logged out successfully. */
    LOGOUT_SUCCESS("User logged out successfully"),

    /** User logged out from all devices successfully (Kill Switch). */
    LOGOUT_ALL_DEVICES("User logged out from all devices successfully"),

    /** One login session revoked from the account's session list. */
    SESSION_REVOKED("A login session was revoked"),

    /** Two-factor authentication enabled by the account owner. */
    TOTP_ENABLED("Two-factor authentication enabled"),

    /** Two-factor authentication disabled by the account owner. */
    TOTP_DISABLED("Two-factor authentication disabled"),

    /** Recovery codes regenerated for the account. */
    TOTP_RECOVERY_CODES_REGENERATED("Two-factor recovery codes regenerated"),

    /** A two-factor challenge failed. */
    TOTP_CHALLENGE_FAILED("Two-factor challenge failed"),

    /** A passkey was registered for the account. */
    PASSKEY_REGISTERED("Passkey registered"),

    /** A passkey was renamed by the account owner. */
    PASSKEY_RENAMED("Passkey renamed"),

    /** A passkey was deleted by the account owner. */
    PASSKEY_DELETED("Passkey deleted"),

    /** A login completed with a passkey. */
    PASSKEY_LOGIN_SUCCESS("Successful passkey login"),

    /** A passkey assertion was rejected. */
    PASSKEY_LOGIN_FAILED("Failed passkey login"),

    /** The account's data was exported. */
    DATA_EXPORTED("Account data exported"),

    /** Security alert triggered (e.g., unauthorized access attempt). */
    SECURITY_ALERT("Security alert triggered"),

    /** Account automatically locked due to security violations. */
    ACCOUNT_LOCKED("Account automatically locked due to violations"),

    /** Account automatically unlocked after lockout period expired. */
    ACCOUNT_UNLOCKED("Account automatically unlocked after lockout expired"),

    /** Account deleted by its owner, with identity anonymized and credentials revoked. */
    ACCOUNT_DELETED("Account deleted by its owner"),

    /** Display name changed by the account owner from the settings page. */
    PROFILE_UPDATED("User profile display name updated by its owner"),

    // ==========================================
    // OAuth Integration
    // ==========================================

    /** Successful OAuth provider authentication. */
    OAUTH_LOGIN_SUCCESS("Successful OAuth provider authentication"),

    /** Failed OAuth authentication attempt. */
    OAUTH_LOGIN_FAILED("Failed OAuth authentication attempt"),

    /** OAuth account linked to user. */
    OAUTH_ACCOUNT_LINKED("OAuth account linked to user"),

    /** OAuth account unlinked from user. */
    OAUTH_ACCOUNT_UNLINKED("OAuth account unlinked from user"),

    // ==========================================
    // Email Verification Mechanism
    // ==========================================

    /** Verification email dispatched to outbox. */
    EMAIL_VERIFICATION_SENT("Verification email dispatched to outbox"),

    /** Email address verified successfully. */
    EMAIL_VERIFICATION_SUCCESS("Email address verified successfully"),

    /** Email verification failed (invalid or expired token). */
    EMAIL_VERIFICATION_FAILED("Email verification failed"),

    // ==========================================
    // Email Change Workflow
    // ==========================================

    /** Email change requested, verification sent to new address. */
    EMAIL_CHANGE_REQUESTED("Email change requested, verification sent to new address"),

    /** Email address changed successfully. */
    EMAIL_CHANGE_COMPLETED("Email address changed successfully"),

    /** Email change request cancelled. */
    EMAIL_CHANGE_CANCELLED("Email change request cancelled"),

    /** Email change verification resent. */
    EMAIL_CHANGE_RESENT("Email change verification resent"),

    /** Email change failed. */
    EMAIL_CHANGE_FAILED("Email change failed"),

    // ==========================================
    // Credential Management
    // ==========================================

    /** Password reset requested for non-existent or inactive email (anti-enumeration). */
    PASSWORD_RESET_EMAIL_NOT_FOUND("Password reset requested for non-existent or inactive email"),

    /** Password reset token generated and dispatched. */
    PASSWORD_RESET_REQUESTED("Password reset token generated and requested"),

    /** Password successfully reset via valid token. */
    PASSWORD_RESET_SUCCESS("Password successfully reset via token"),

    /** Password reset completed successfully. */
    PASSWORD_RESET_COMPLETED("Password reset completed successfully"),

    /** Password updated via user profile settings. */
    PASSWORD_CHANGED("Password updated via user profile"),

    /** OAuth user set password for the first time. */
    PASSWORD_SET("OAuth user set password for the first time"),

    /** Terms of service accepted by user. */
    TERMS_ACCEPTED("Terms of service accepted by user"),

    /** Implicit OAuth registration consent withdrawn because the user never accepted. */
    TERMS_CONSENT_REVOKED("Implicit terms acceptance revoked; user consent was never recorded"),

    /** New API key generated for device or service. */
    API_KEY_CREATED("New API key generated"),

    /** API key revoked and invalidated. */
    API_KEY_REVOKED("API key revoked"),

    /** API key permanently deleted by its owner. */
    API_KEY_DELETED("API key permanently deleted"),

    /** API key authenticated successfully. */
    API_KEY_USED("API key authenticated successfully"),

    /** API key authentication failed. */
    API_KEY_AUTH_FAILED("API key authentication failed"),

    /** API key denied access due to insufficient scope. */
    API_KEY_SCOPE_DENIED("API key denied access due to insufficient scope"),

    // ==========================================
    // Device and Endpoint Management
    // ==========================================

    /** New client device linked to user account. */
    DEVICE_LINKED("New client device linked to account"),

    /** Device forcefully unlinked from account. */
    DEVICE_UNLINKED("Device forcefully unlinked"),

    /** Refresh token rotated during refresh flow. */
    REFRESH_TOKEN_ROTATED("Refresh token rotated during refresh flow"),

    /** Refresh token reuse detected - potential token theft attack. */
    REFRESH_TOKEN_REUSE_DETECTED("Refresh token reuse detected - potential token theft attack"),

    // ==========================================
    // Security and Defense
    // ==========================================

    /** Rate limit quota exceeded. */
    RATE_LIMIT_EXCEEDED("Rate limit quota exceeded"),

    /** Mail operation skipped due to idempotency protection. */
    MAIL_IDEMPOTENT_SKIP("Mail operation skipped due to idempotency"),

    /** Unauthorized access attempt (401 - missing or invalid token). */
    UNAUTHORIZED_ACCESS("Unauthorized access attempt"),

    /** Forbidden resource access (403 - insufficient permissions). */
    FORBIDDEN_ACCESS("Forbidden resource access attempt"),

    /** Potential malicious payload intercepted. */
    MALICIOUS_PAYLOAD_DETECTED("Potential malicious payload intercepted"),

    // ==========================================
    // Sync Engine
    // ==========================================

    /** Client pulled changes from the server successfully. */
    SYNC_PULL("Sync pull completed"),

    /** Client pushed changes to the server successfully. */
    SYNC_PUSH("Sync push completed"),

    // ==========================================
    // Achievements
    // ==========================================

    /** Achievement badge unlocked. */
    ACHIEVEMENT_UNLOCKED("Achievement badge unlocked"),

    // ==========================================
    // Mail Delivery
    // ==========================================

    /** Email queued to outbox for delivery. */
    MAIL_ENQUEUED("Email queued to outbox for delivery"),

    /** Email delivered successfully. */
    MAIL_SENT("Email delivered successfully"),

    /** Email delivery failed, scheduled for retry. */
    MAIL_DELIVERY_FAILED("Email delivery failed, scheduled for retry"),

    /** Email delivery exhausted max retries. */
    MAIL_DELIVERY_EXHAUSTED("Email delivery exhausted max retries");

    private final String description;

    AuditAction(String description) {
        this.description = description;
    }

    public String description() {
        return description;
    }
}
