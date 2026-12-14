package com.ahogek.cttserver.mail.service;

import com.ahogek.cttserver.audit.enums.AuditAction;
import com.ahogek.cttserver.audit.enums.ResourceType;
import com.ahogek.cttserver.audit.enums.SecuritySeverity;
import com.ahogek.cttserver.audit.model.AuditDetails;
import com.ahogek.cttserver.audit.service.AuditLogService;
import com.ahogek.cttserver.common.config.properties.CttMailProperties;
import com.ahogek.cttserver.common.context.MdcKey;
import com.ahogek.cttserver.common.context.RequestContext;
import com.ahogek.cttserver.common.context.RequestInfo;
import com.ahogek.cttserver.common.exception.ErrorCode;
import com.ahogek.cttserver.common.exception.TooManyRequestsException;
import com.ahogek.cttserver.common.response.EmptyResponse;
import com.ahogek.cttserver.common.utils.DesensitizeUtils;
import com.ahogek.cttserver.mail.entity.MailOutbox;
import com.ahogek.cttserver.mail.enums.MailOutboxStatus;
import com.ahogek.cttserver.mail.repository.MailOutboxRepository;
import com.ahogek.cttserver.mail.template.ChangeEmailTemplateData;
import com.ahogek.cttserver.mail.template.EmailVerificationTemplateData;
import com.ahogek.cttserver.mail.template.MailTemplateRenderer;
import com.ahogek.cttserver.mail.template.PasskeyAddedTemplateData;
import com.ahogek.cttserver.mail.template.PasswordResetTemplateData;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.slf4j.MDC;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.util.UriComponentsBuilder;

import java.time.Duration;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import java.util.UUID;

/**
 * Mail outbox write-side service.
 *
 * <p>Handles email enqueue operations with rate limiting and template pre-rendering. Does not
 * perform actual SMTP delivery — that's handled by the scheduler.
 *
 * @author AhogeK
 * @since 2026-03-20
 */
@Service
public class MailOutboxService {

    private static final Logger log = LoggerFactory.getLogger(MailOutboxService.class);

    private static final String BIZ_TYPE_VERIFICATION = "REGISTER_VERIFY";
    private static final String BIZ_TYPE_PASSWORD_RESET = "RESET_PASSWORD";
    private static final String BIZ_TYPE_CHANGE_EMAIL = "CHANGE_EMAIL";
    private static final String BIZ_TYPE_PASSKEY_ADDED = "PASSKEY_ADDED";

    private static final Duration VERIFICATION_TOKEN_TTL = Duration.ofHours(24);
    private static final Duration PASSWORD_RESET_TOKEN_TTL = Duration.ofMinutes(30);
    private static final Duration CHANGE_EMAIL_TOKEN_TTL = Duration.ofHours(1);

    private static final Duration VERIFICATION_RATE_WINDOW = Duration.ofMinutes(1);
    private static final Duration PASSWORD_RESET_RATE_WINDOW = Duration.ofMinutes(5);
    private static final Duration CHANGE_EMAIL_RATE_WINDOW = Duration.ofMinutes(10);
    private static final Duration PASSKEY_ADDED_RATE_WINDOW = Duration.ofMinutes(10);
    private static final int RATE_LIMIT_THRESHOLD = 3;

    private static final Duration IDEMPOTENT_WINDOW = Duration.ofMinutes(10);

    private static final List<MailOutboxStatus> ACTIVE_STATUSES =
            List.of(MailOutboxStatus.PENDING, MailOutboxStatus.SENDING, MailOutboxStatus.SENT);

    private final MailOutboxRepository repository;
    private final MailTemplateRenderer renderer;
    private final CttMailProperties properties;
    private final AuditLogService auditLog;
    private final MailBudgetService budgetService;

    public MailOutboxService(
            MailOutboxRepository repository,
            MailTemplateRenderer renderer,
            CttMailProperties properties,
            AuditLogService auditLog,
            MailBudgetService budgetService) {
        this.repository = repository;
        this.renderer = renderer;
        this.properties = properties;
        this.auditLog = auditLog;
        this.budgetService = budgetService;
    }

    /**
     * Enqueues a verification email for delivery.
     *
     * <p>Rate-limited to 3 requests per 1-minute window. Pre-renders HTML and text templates before
     * persistence.
     *
     * @param userId the user's unique identifier
     * @param username the user's display name for email personalization
     * @param email the recipient email address
     * @param token the verification token for the email link
     * @return {@link EmptyResponse} indicating success, with {@code idempotentSkip=true} if the
     *     request was deduplicated within the idempotent window
     * @throws TooManyRequestsException with {@code MAIL_004} when the recipient's anti-abuse window
     *     is full, or {@code RATE_LIMIT_002} when the daily sending budget is exhausted
     */
    @Transactional
    public EmptyResponse enqueueVerificationEmail(
            UUID userId, String username, String email, String token) {
        if (isIdempotentSkip(userId, email, BIZ_TYPE_VERIFICATION)) {
            return EmptyResponse.ok(true);
        }

        checkRateLimit(email, BIZ_TYPE_VERIFICATION, VERIFICATION_RATE_WINDOW);

        String link = buildVerificationLink(token);
        var data = new EmailVerificationTemplateData(username, link, VERIFICATION_TOKEN_TTL);

        MailOutbox outbox =
                buildOutboxEntity(
                        userId,
                        userId,
                        email,
                        BIZ_TYPE_VERIFICATION,
                        "Verify Your Email Address",
                        data.getTemplateName(),
                        renderer.renderHtml(data),
                        renderer.renderText(data),
                        data.getVariables());

        repository.save(outbox);
        logMailEnqueued(outbox);
        return EmptyResponse.ok("Email queued successfully");
    }

    /**
     * Enqueues a password reset email for delivery.
     *
     * <p>Rate-limited to 3 requests per 5 minutes window. Pre-renders HTML and text templates
     * before persistence.
     *
     * <p>Joined to the caller's transaction, with {@link TooManyRequestsException} excluded from
     * rollback. The two properties are deliberate and depend on each other:
     *
     * <ul>
     *   <li>Joining the transaction keeps the outbox row atomic with the reset token and audit
     *       entry the caller writes. {@code REQUIRES_NEW} would commit the row on its own, so a
     *       later failure in the caller — including a failure to save its own token — would leave a
     *       committed outbox row whose link points at a token that never existed.
     *   <li>{@code noRollbackFor} keeps a suppressed {@code RATE_LIMIT_002}/{@code MAIL_004}
     *       rejection from marking the shared transaction rollback-only. The caller catches that
     *       exception and still has to commit the token and audit entry; without the exclusion the
     *       shared transaction would roll back at commit time with an {@code
     *       UnexpectedRollbackException}.
     * </ul>
     *
     * <p>The rejection is raised before anything is written, so excluding it from rollback cannot
     * preserve a half-written outbox row.
     *
     * @param userId the user's unique identifier
     * @param username the user's display name for email personalization
     * @param email the recipient email address
     * @param token the password reset token for the email link
     * @return {@link EmptyResponse} indicating success, with {@code idempotentSkip=true} if the
     *     request was deduplicated within the idempotent window
     * @throws TooManyRequestsException with {@code MAIL_004} when the recipient's anti-abuse window
     *     is full, or {@code RATE_LIMIT_002} when the daily sending budget is exhausted
     */
    @Transactional(noRollbackFor = TooManyRequestsException.class)
    public EmptyResponse enqueuePasswordResetEmail(
            UUID userId, String username, String email, String token) {
        if (isIdempotentSkip(userId, email, BIZ_TYPE_PASSWORD_RESET)) {
            return EmptyResponse.ok(true);
        }

        checkRateLimit(email, BIZ_TYPE_PASSWORD_RESET, PASSWORD_RESET_RATE_WINDOW);

        String link = buildPasswordResetLink(token);
        var data = new PasswordResetTemplateData(username, link, PASSWORD_RESET_TOKEN_TTL);

        MailOutbox outbox =
                buildOutboxEntity(
                        userId,
                        userId,
                        email,
                        BIZ_TYPE_PASSWORD_RESET,
                        "Reset Your Password",
                        data.getTemplateName(),
                        renderer.renderHtml(data),
                        renderer.renderText(data),
                        data.getVariables());

        repository.save(outbox);
        logMailEnqueued(outbox);
        return EmptyResponse.ok("Email queued successfully");
    }

    /**
     * Enqueues an email change verification email for delivery.
     *
     * <p>Rate-limited to 3 requests per 10-minute window. Pre-renders HTML and text templates
     * before persistence.
     *
     * @param userId the user's unique identifier
     * @param username the user's display name for email personalization
     * @param newEmail the new email address to verify
     * @param token the email change verification token
     * @return {@link EmptyResponse} indicating success, with {@code idempotentSkip=true} if the
     *     request was deduplicated within the idempotent window
     * @throws TooManyRequestsException with {@code MAIL_004} when the target address's anti-abuse
     *     window is full, or {@code RATE_LIMIT_002} when the daily sending budget is exhausted
     */
    @Transactional
    public EmptyResponse enqueueChangeEmailVerification(
            UUID userId, String username, String newEmail, String token) {
        if (isIdempotentSkip(userId, newEmail, BIZ_TYPE_CHANGE_EMAIL)) {
            return EmptyResponse.ok(true);
        }

        checkRateLimit(newEmail, BIZ_TYPE_CHANGE_EMAIL, CHANGE_EMAIL_RATE_WINDOW);

        String link = buildChangeEmailLink(token);
        var data = new ChangeEmailTemplateData(username, newEmail, link, CHANGE_EMAIL_TOKEN_TTL);

        MailOutbox outbox =
                buildOutboxEntity(
                        userId,
                        userId,
                        newEmail,
                        BIZ_TYPE_CHANGE_EMAIL,
                        "Confirm Your Email Change",
                        data.getTemplateName(),
                        renderer.renderHtml(data),
                        renderer.renderText(data),
                        data.getVariables());

        repository.save(outbox);
        logMailEnqueued(outbox);
        return EmptyResponse.ok("Email change verification email queued successfully");
    }

    /**
     * Enqueues a security notification after a passkey is registered.
     *
     * <p>Rate-limited to 3 requests per 10-minute window. The message contains the credential label
     * but never the credential ID, public key or challenge.
     *
     * @param userId the account
     * @param username the account display name
     * @param email the recipient
     * @param passkeyName the label chosen for the credential
     * @return {@link EmptyResponse} indicating success
     * @throws TooManyRequestsException with {@code MAIL_004} when the recipient's anti-abuse window
     *     is full, or {@code RATE_LIMIT_002} when the daily sending budget is exhausted
     */
    @Transactional(propagation = Propagation.REQUIRES_NEW)
    public EmptyResponse enqueuePasskeyAddedEmail(
            UUID userId, String username, String email, String passkeyName) {
        checkRateLimit(email, BIZ_TYPE_PASSKEY_ADDED, PASSKEY_ADDED_RATE_WINDOW);

        var data = new PasskeyAddedTemplateData(username, passkeyName);
        MailOutbox outbox =
                buildOutboxEntity(
                        userId,
                        userId,
                        email,
                        BIZ_TYPE_PASSKEY_ADDED,
                        "New passkey added to your account",
                        data.getTemplateName(),
                        renderer.renderHtml(data),
                        renderer.renderText(data),
                        data.getVariables());

        repository.save(outbox);
        logMailEnqueued(outbox);
        return EmptyResponse.ok("Passkey notification queued successfully");
    }

    /**
     * Applies the per-recipient anti-abuse window and then the daily sending budget.
     *
     * <p>Both guards run before any template is rendered. The anti-abuse query counts every row in
     * its window, including failed and cancelled deliveries, so a permanently rejected address
     * cannot escape it. Only a request that passes the anti-abuse window and every applicable
     * budget counter may reserve budget, which keeps a rejected call from consuming the daily
     * allowance.
     *
     * @param email recipient address
     * @param bizType business category
     * @param window anti-abuse window for this business type
     * @throws TooManyRequestsException with {@code MAIL_004} when the anti-abuse window is full, or
     *     {@code RATE_LIMIT_002} when the daily budget is exhausted
     */
    private void checkRateLimit(String email, String bizType, Duration window) {
        Instant windowStart = Instant.now().minus(window);
        long count = repository.countAttempts(email, bizType, windowStart);

        if (count >= RATE_LIMIT_THRESHOLD) {
            Instant retryAfter =
                    repository
                            .findEarliestAttemptCreatedAt(email, bizType, windowStart)
                            .map(t -> t.plus(window))
                            .orElse(null);

            throw new TooManyRequestsException(ErrorCode.MAIL_004, null, retryAfter);
        }

        budgetService.enforceDailyBudget(email, bizType, clientIp());
    }

    private static String clientIp() {
        return RequestContext.current().map(RequestInfo::clientIp).orElse(null);
    }

    private boolean isIdempotentSkip(UUID bizId, String recipient, String bizType) {
        Instant windowStart = Instant.now().minus(IDEMPOTENT_WINDOW);
        boolean exists =
                repository.existsByRecipientAndBizTypeAndBizIdAndStatusInAndCreatedAtAfter(
                        recipient, bizType, bizId, ACTIVE_STATUSES, windowStart);

        if (exists) {
            log.info(
                    "Idempotent skip: email '{}' of type '{}' for user '{}' already exists in window",
                    DesensitizeUtils.maskEmail(recipient),
                    bizType,
                    bizId);

            auditLog.log(
                    bizId,
                    AuditAction.MAIL_IDEMPOTENT_SKIP,
                    ResourceType.MAIL_OUTBOX,
                    bizId.toString(),
                    SecuritySeverity.INFO,
                    AuditDetails.extension(
                            Map.of(
                                    "bizType",
                                    bizType,
                                    "windowMinutes",
                                    IDEMPOTENT_WINDOW.toMinutes())));

            return true;
        }

        return false;
    }

    private void logMailEnqueued(MailOutbox outbox) {
        auditLog.log(
                outbox.getBizId(),
                AuditAction.MAIL_ENQUEUED,
                ResourceType.MAIL_OUTBOX,
                outbox.getId().toString(),
                SecuritySeverity.INFO,
                MailOutboxAuditDetails.of(outbox));
    }

    private String buildVerificationLink(String token) {
        return UriComponentsBuilder.fromUriString(properties.frontend().baseUrl())
                .path(properties.frontend().verifyEmailPath())
                .queryParam("token", token)
                .build()
                .toUriString();
    }

    private String buildPasswordResetLink(String token) {
        return UriComponentsBuilder.fromUriString(properties.frontend().baseUrl())
                .path(properties.frontend().resetPasswordPath())
                .queryParam("token", token)
                .build()
                .toUriString();
    }

    private String buildChangeEmailLink(String token) {
        return UriComponentsBuilder.fromUriString(properties.frontend().baseUrl())
                .path(properties.frontend().changeEmailPath())
                .queryParam("token", token)
                .build()
                .toUriString();
    }

    private MailOutbox buildOutboxEntity(
            UUID userId,
            UUID bizId,
            String recipient,
            String bizType,
            String subject,
            String templateCode,
            String bodyHtml,
            String bodyText,
            Map<String, Object> payload) {
        MailOutbox outbox = new MailOutbox();
        outbox.setBizId(bizId);
        outbox.setUserId(userId);
        outbox.setRecipient(recipient);
        outbox.setBizType(bizType);
        outbox.setSubject(subject);
        outbox.setTemplateCode(templateCode);
        outbox.setBodyHtml(bodyHtml);
        outbox.setBodyText(bodyText);
        outbox.setPayload(payload);
        outbox.setTraceId(extractCurrentTraceId());
        outbox.setMaxRetries(properties.retry().maxAttempts());
        outbox.setStatus(MailOutboxStatus.PENDING);
        outbox.setRetryCount(0);
        outbox.setNextRetryAt(Instant.now());
        return outbox;
    }

    private String extractCurrentTraceId() {
        return RequestContext.current()
                .map(RequestInfo::traceId)
                .orElseGet(this::getTraceIdFromMdc);
    }

    private String getTraceIdFromMdc() {
        String traceId = MDC.get(MdcKey.TRACE_ID);
        return traceId != null ? traceId : "no-trace";
    }
}
