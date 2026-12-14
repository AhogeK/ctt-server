package com.ahogek.cttserver.mail.service;

import com.ahogek.cttserver.audit.enums.AuditAction;
import com.ahogek.cttserver.audit.enums.ResourceType;
import com.ahogek.cttserver.audit.enums.SecuritySeverity;
import com.ahogek.cttserver.audit.model.AuditDetails;
import com.ahogek.cttserver.audit.service.AuditLogService;
import com.ahogek.cttserver.common.config.properties.CttMailProperties;
import com.ahogek.cttserver.common.context.ClientIdentity;
import com.ahogek.cttserver.common.context.RequestContext;
import com.ahogek.cttserver.common.context.RequestInfo;
import com.ahogek.cttserver.common.exception.ErrorCode;
import com.ahogek.cttserver.common.exception.TooManyRequestsException;
import com.ahogek.cttserver.common.response.EmptyResponse;
import com.ahogek.cttserver.mail.entity.MailOutbox;
import com.ahogek.cttserver.mail.enums.MailOutboxStatus;
import com.ahogek.cttserver.mail.repository.MailOutboxRepository;
import com.ahogek.cttserver.mail.template.MailTemplateRenderer;

import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Nested;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.mockito.ArgumentCaptor;
import org.mockito.Captor;
import org.mockito.Mock;
import org.mockito.junit.jupiter.MockitoExtension;
import org.mockito.junit.jupiter.MockitoSettings;
import org.mockito.quality.Strictness;
import org.slf4j.MDC;

import java.time.Duration;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.assertj.core.api.Assertions.within;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyList;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.doThrow;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

@ExtendWith(MockitoExtension.class)
@MockitoSettings(strictness = Strictness.LENIENT)
class MailOutboxServiceTest {

    private static final String FRONTEND_BASE_URL = "http://localhost:5173";
    private static final String VERIFY_EMAIL_PATH = "/auth/verify-email";
    private static final String RESET_PASSWORD_PATH = "/auth/reset-password";
    private static final int MAX_RETRIES = 5;

    @Mock private MailOutboxRepository repository;
    @Mock private MailTemplateRenderer renderer;
    @Mock private AuditLogService auditLog;
    @Mock private MailBudgetService budgetService;

    @Captor private ArgumentCaptor<MailOutbox> outboxCaptor;
    @Captor private ArgumentCaptor<AuditDetails> auditDetailsCaptor;

    private MailOutboxService service;

    @BeforeEach
    void setUp() {
        CttMailProperties properties =
                new CttMailProperties(
                        new CttMailProperties.From("test@localhost", "CTT Test"),
                        new CttMailProperties.Outbox(5000, 50, 300, 120000),
                        new CttMailProperties.Retry(10, 2.0, 3600, MAX_RETRIES, 0.1),
                        new CttMailProperties.Frontend(
                                FRONTEND_BASE_URL,
                                VERIFY_EMAIL_PATH,
                                RESET_PASSWORD_PATH,
                                "/auth/change-email"));

        service = new MailOutboxService(repository, renderer, properties, auditLog, budgetService);

        // Mock repository.save() to set ID on entity to support MAIL_ENQUEUED audit event
        when(repository.save(any(MailOutbox.class)))
                .thenAnswer(
                        invocation -> {
                            MailOutbox outbox = invocation.getArgument(0);
                            if (outbox.getId() == null) {
                                outbox.setId(UUID.randomUUID());
                            }
                            return outbox;
                        });
    }

    @AfterEach
    void tearDown() {
        MDC.clear();
    }

    @Nested
    @DisplayName("enqueueVerificationEmail")
    class EnqueueVerificationEmailTests {

        @Test
        @DisplayName("should enqueue email when rate limit not exceeded")
        void shouldEnqueueEmail_whenRateLimitNotExceeded() {
            // Given
            UUID userId = UUID.randomUUID();
            String username = "testuser";
            String email = "test@example.com";
            String token = "verification-token-123";

            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(0L);
            when(renderer.renderHtml(any())).thenReturn("<html>verification</html>");
            when(renderer.renderText(any())).thenReturn("verification text");

            // When
            EmptyResponse response =
                    service.enqueueVerificationEmail(userId, username, email, token);

            // Then
            assertThat(response.success()).isTrue();
            assertThat(response.message()).isEqualTo("Email queued successfully");
            assertThat(response.idempotentSkip()).isNull();

            verify(repository).save(outboxCaptor.capture());
            MailOutbox saved = outboxCaptor.getValue();

            assertThat(saved.getBizId()).isEqualTo(userId);
            assertThat(saved.getRecipient()).isEqualTo(email);
            assertThat(saved.getBizType()).isEqualTo("REGISTER_VERIFY");
            assertThat(saved.getSubject()).isEqualTo("Verify Your Email Address");
            assertThat(saved.getTemplateCode()).isEqualTo("email-verification");
            assertThat(saved.getBodyHtml()).isEqualTo("<html>verification</html>");
            assertThat(saved.getBodyText()).isEqualTo("verification text");
            assertThat(saved.getMaxRetries()).isEqualTo(MAX_RETRIES);
            assertThat(saved.getStatus()).isEqualTo(MailOutboxStatus.PENDING);
            assertThat(saved.getRetryCount()).isZero();
            assertThat(saved.getNextRetryAt()).isNotNull();
        }

        @Test
        @DisplayName("should build correct verification link")
        void shouldBuildCorrectVerificationLink() {
            // Given
            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(0L);
            when(renderer.renderHtml(any())).thenReturn("<html></html>");
            when(renderer.renderText(any())).thenReturn("text");

            // When
            EmptyResponse response =
                    service.enqueueVerificationEmail(
                            UUID.randomUUID(), "user", "email@test.com", "abc123");

            // Then
            assertThat(response.success()).isTrue();
            assertThat(response.idempotentSkip()).isNull();

            verify(renderer).renderHtml(any());
            verify(repository).save(outboxCaptor.capture());

            Map<String, Object> payload = outboxCaptor.getValue().getPayload();
            String expectedLink = FRONTEND_BASE_URL + VERIFY_EMAIL_PATH + "?token=abc123";
            assertThat(payload).containsEntry("verificationLink", expectedLink);
        }

        @Test
        @DisplayName("should throw TooManyRequestsException when rate limit exceeded")
        void shouldThrowException_whenRateLimitExceeded() {
            Instant earliest = Instant.now().minusSeconds(30);
            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(3L);
            when(repository.findEarliestAttemptCreatedAt(anyString(), anyString(), any()))
                    .thenReturn(Optional.of(earliest));

            var thrown =
                    assertThatThrownBy(
                            () ->
                                    service.enqueueVerificationEmail(
                                            UUID.randomUUID(),
                                            "user",
                                            "test@example.com",
                                            "token"));
            thrown.isInstanceOf(TooManyRequestsException.class)
                    .hasFieldOrPropertyWithValue("errorCode", ErrorCode.MAIL_004);

            TooManyRequestsException ex = (TooManyRequestsException) thrown.actual();
            assertThat(ex.retryAfter())
                    .isCloseTo(earliest.plus(Duration.ofMinutes(1)), within(2, ChronoUnit.SECONDS));

            verify(repository, never()).save(any());
        }

        @Test
        @DisplayName(
                "should throw TooManyRequestsException with null retryAfter when earliest missing")
        void shouldThrowExceptionWithNullRetryAfter_whenEarliestMissing() {
            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(3L);
            when(repository.findEarliestAttemptCreatedAt(anyString(), anyString(), any()))
                    .thenReturn(Optional.empty());

            assertThatThrownBy(
                            () ->
                                    service.enqueueVerificationEmail(
                                            UUID.randomUUID(), "user", "test@example.com", "token"))
                    .isInstanceOf(TooManyRequestsException.class)
                    .hasFieldOrPropertyWithValue("errorCode", ErrorCode.MAIL_004)
                    .satisfies(
                            ex ->
                                    assertThat(((TooManyRequestsException) ex).retryAfter())
                                            .isNull());

            verify(repository, never()).save(any());
        }

        @Test
        @DisplayName("should check rate limit with correct parameters")
        void shouldCheckRateLimit_withCorrectParameters() {
            // Given
            String email = "test@example.com";
            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(0L);
            when(renderer.renderHtml(any())).thenReturn("<html></html>");
            when(renderer.renderText(any())).thenReturn("text");

            // When
            EmptyResponse response =
                    service.enqueueVerificationEmail(UUID.randomUUID(), "user", email, "token");

            // Then
            assertThat(response.success()).isTrue();
            assertThat(response.idempotentSkip()).isNull();

            verify(repository).countAttempts(eq(email), eq("REGISTER_VERIFY"), any());
        }
    }

    @Nested
    @DisplayName("daily budget")
    class DailyBudgetTests {

        @Test
        @DisplayName("should reserve budget after the anti-abuse window accepts the request")
        void shouldReserveBudget_whenAntiAbuseWindowAllows() {
            String email = "test@example.com";
            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(0L);
            when(renderer.renderHtml(any())).thenReturn("<html></html>");
            when(renderer.renderText(any())).thenReturn("text");

            service.enqueueVerificationEmail(UUID.randomUUID(), "user", email, "token");

            verify(budgetService).enforceDailyBudget(email, "REGISTER_VERIFY", null);
        }

        @Test
        @DisplayName("should pass the trusted client IP from the request context")
        void shouldPassClientIp_whenRequestContextIsBound() {
            String email = "test@example.com";
            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(0L);
            when(renderer.renderHtml(any())).thenReturn("<html></html>");
            when(renderer.renderText(any())).thenReturn("text");
            RequestInfo requestInfo =
                    new RequestInfo(
                            "trace-1",
                            "203.0.113.55",
                            "TestAgent",
                            "/api/v1/auth/verify-email",
                            "POST",
                            ClientIdentity.empty());

            ScopedValue.where(RequestContext.CONTEXT, requestInfo)
                    .run(
                            () ->
                                    service.enqueueVerificationEmail(
                                            UUID.randomUUID(), "user", email, "token"));

            verify(budgetService).enforceDailyBudget(email, "REGISTER_VERIFY", "203.0.113.55");
        }

        @Test
        @DisplayName("should not consume budget when the anti-abuse window rejects")
        void shouldNotReserveBudget_whenAntiAbuseWindowRejects() {
            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(3L);
            when(repository.findEarliestAttemptCreatedAt(anyString(), anyString(), any()))
                    .thenReturn(Optional.empty());

            assertThatThrownBy(
                            () ->
                                    service.enqueueVerificationEmail(
                                            UUID.randomUUID(), "user", "test@example.com", "token"))
                    .isInstanceOf(TooManyRequestsException.class)
                    .hasFieldOrPropertyWithValue("errorCode", ErrorCode.MAIL_004);

            verify(budgetService, never()).enforceDailyBudget(anyString(), anyString(), any());
        }

        @Test
        @DisplayName("should reject without rendering when the daily budget is exhausted")
        void shouldThrowRateLimit002_whenBudgetIsExhausted() {
            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(0L);
            doThrow(
                            new TooManyRequestsException(
                                    ErrorCode.RATE_LIMIT_002,
                                    null,
                                    Instant.now().plusSeconds(3600)))
                    .when(budgetService)
                    .enforceDailyBudget(anyString(), anyString(), any());

            assertThatThrownBy(
                            () ->
                                    service.enqueueVerificationEmail(
                                            UUID.randomUUID(), "user", "test@example.com", "token"))
                    .isInstanceOf(TooManyRequestsException.class)
                    .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);

            verify(renderer, never()).renderHtml(any());
            verify(renderer, never()).renderText(any());
            verify(repository, never()).save(any());
        }
    }

    @Nested
    @DisplayName("enqueuePasswordResetEmail")
    class EnqueuePasswordResetEmailTests {

        @Test
        @DisplayName("should enqueue email when rate limit not exceeded")
        void shouldEnqueueEmail_whenRateLimitNotExceeded() {
            // Given
            UUID userId = UUID.randomUUID();
            String username = "testuser";
            String email = "test@example.com";
            String token = "reset-token-456";

            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(0L);
            when(renderer.renderHtml(any())).thenReturn("<html>reset</html>");
            when(renderer.renderText(any())).thenReturn("reset text");

            // When
            EmptyResponse response =
                    service.enqueuePasswordResetEmail(userId, username, email, token);

            // Then
            assertThat(response.success()).isTrue();
            assertThat(response.message()).isEqualTo("Email queued successfully");
            assertThat(response.idempotentSkip()).isNull();

            verify(repository).save(outboxCaptor.capture());
            MailOutbox saved = outboxCaptor.getValue();

            assertThat(saved.getBizId()).isEqualTo(userId);
            assertThat(saved.getRecipient()).isEqualTo(email);
            assertThat(saved.getBizType()).isEqualTo("RESET_PASSWORD");
            assertThat(saved.getSubject()).isEqualTo("Reset Your Password");
            assertThat(saved.getTemplateCode()).isEqualTo("password-reset");
            assertThat(saved.getBodyHtml()).isEqualTo("<html>reset</html>");
            assertThat(saved.getBodyText()).isEqualTo("reset text");
            assertThat(saved.getMaxRetries()).isEqualTo(MAX_RETRIES);
            assertThat(saved.getStatus()).isEqualTo(MailOutboxStatus.PENDING);
            assertThat(saved.getRetryCount()).isZero();
            assertThat(saved.getNextRetryAt()).isNotNull();
        }

        @Test
        @DisplayName("should build correct password reset link")
        void shouldBuildCorrectPasswordResetLink() {
            // Given
            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(0L);
            when(renderer.renderHtml(any())).thenReturn("<html></html>");
            when(renderer.renderText(any())).thenReturn("text");

            // When
            EmptyResponse response =
                    service.enqueuePasswordResetEmail(
                            UUID.randomUUID(), "user", "email@test.com", "xyz789");

            // Then
            assertThat(response.success()).isTrue();
            assertThat(response.idempotentSkip()).isNull();

            verify(repository).save(outboxCaptor.capture());

            Map<String, Object> payload = outboxCaptor.getValue().getPayload();
            String expectedLink = FRONTEND_BASE_URL + RESET_PASSWORD_PATH + "?token=xyz789";
            assertThat(payload).containsEntry("resetLink", expectedLink);
        }

        @Test
        @DisplayName("should skip enqueue when duplicate exists in idempotent window")
        void shouldSkipEnqueue_whenDuplicateExistsInWindow() {
            // Given
            UUID userId = UUID.randomUUID();
            String email = "test@example.com";
            when(repository.existsByRecipientAndBizTypeAndBizIdAndStatusInAndCreatedAtAfter(
                            anyString(), anyString(), any(UUID.class), anyList(), any()))
                    .thenReturn(true);

            // When
            EmptyResponse response =
                    service.enqueuePasswordResetEmail(userId, "user", email, "token");

            // Then
            assertThat(response.success()).isTrue();
            assertThat(response.idempotentSkip()).isTrue();

            verify(repository, never()).save(any());
            verify(repository, never()).countAttempts(anyString(), anyString(), any());
            verify(auditLog)
                    .log(
                            eq(userId),
                            eq(AuditAction.MAIL_IDEMPOTENT_SKIP),
                            eq(ResourceType.MAIL_OUTBOX),
                            eq(userId.toString()),
                            eq(SecuritySeverity.INFO),
                            any(AuditDetails.class));
        }
    }

    @Nested
    @DisplayName("idempotent protection")
    class IdempotentProtectionTests {

        @Test
        @DisplayName("should skip verification email when duplicate exists in window")
        void shouldSkipVerificationEmail_whenDuplicateExistsInWindow() {
            // Given
            UUID userId = UUID.randomUUID();
            String email = "test@example.com";
            when(repository.existsByRecipientAndBizTypeAndBizIdAndStatusInAndCreatedAtAfter(
                            anyString(), anyString(), any(UUID.class), anyList(), any()))
                    .thenReturn(true);

            // When
            EmptyResponse response =
                    service.enqueuePasswordResetEmail(userId, "user", email, "token");

            // Then
            assertThat(response.success()).isTrue();
            assertThat(response.idempotentSkip()).isTrue();

            verify(repository, never()).save(any());
            verify(repository, never()).countAttempts(anyString(), anyString(), any());
            verify(auditLog)
                    .log(
                            eq(userId),
                            eq(AuditAction.MAIL_IDEMPOTENT_SKIP),
                            eq(ResourceType.MAIL_OUTBOX),
                            eq(userId.toString()),
                            eq(SecuritySeverity.INFO),
                            any(AuditDetails.class));
        }

        @Test
        @DisplayName("should skip password reset email when duplicate exists in window")
        void shouldSkipPasswordResetEmail_whenDuplicateExistsInWindow() {
            // Given
            UUID userId = UUID.randomUUID();
            String email = "test@example.com";
            when(repository.existsByRecipientAndBizTypeAndBizIdAndStatusInAndCreatedAtAfter(
                            anyString(), anyString(), any(UUID.class), anyList(), any()))
                    .thenReturn(true);

            // When
            EmptyResponse response =
                    service.enqueuePasswordResetEmail(userId, "user", email, "token");

            // Then
            assertThat(response.success()).isTrue();
            assertThat(response.idempotentSkip()).isTrue();

            verify(repository, never()).save(any());
            verify(auditLog)
                    .log(
                            eq(userId),
                            eq(AuditAction.MAIL_IDEMPOTENT_SKIP),
                            eq(ResourceType.MAIL_OUTBOX),
                            eq(userId.toString()),
                            eq(SecuritySeverity.INFO),
                            any(AuditDetails.class));
        }

        @Test
        @DisplayName("should check idempotency before rate limit")
        void shouldCheckIdempotency_beforeRateLimit() {
            // Given
            UUID userId = UUID.randomUUID();
            String email = "test@example.com";
            when(repository.existsByRecipientAndBizTypeAndBizIdAndStatusInAndCreatedAtAfter(
                            anyString(), anyString(), any(UUID.class), anyList(), any()))
                    .thenReturn(true);

            // When
            EmptyResponse response =
                    service.enqueueVerificationEmail(userId, "user", email, "token");

            // Then - idempotent skip should win, rate limit never checked
            assertThat(response.idempotentSkip()).isTrue();
            verify(repository, never()).countAttempts(anyString(), anyString(), any());
            verify(repository, never()).save(any());
        }

        @Test
        @DisplayName("should return EmptyResponse with idempotentSkip=true for verification email")
        void shouldReturnEmptyResponse_withIdempotentSkipTrue_forVerificationEmail() {
            // Given
            UUID userId = UUID.randomUUID();
            String email = "test@example.com";
            when(repository.existsByRecipientAndBizTypeAndBizIdAndStatusInAndCreatedAtAfter(
                            anyString(), anyString(), any(UUID.class), anyList(), any()))
                    .thenReturn(true);

            // When
            EmptyResponse response =
                    service.enqueueVerificationEmail(userId, "user", email, "token");

            // Then
            assertThat(response.success()).isTrue();
            assertThat(response.message()).isEqualTo("Operation successful");
            assertThat(response.idempotentSkip()).isTrue();
            assertThat(response.timestamp()).isNotNull();
        }

        @Test
        @DisplayName(
                "should return EmptyResponse with idempotentSkip=true for password reset email")
        void shouldReturnEmptyResponse_withIdempotentSkipTrue_forPasswordResetEmail() {
            // Given
            UUID userId = UUID.randomUUID();
            String email = "test@example.com";
            when(repository.existsByRecipientAndBizTypeAndBizIdAndStatusInAndCreatedAtAfter(
                            anyString(), anyString(), any(UUID.class), anyList(), any()))
                    .thenReturn(true);

            // When
            EmptyResponse response =
                    service.enqueuePasswordResetEmail(userId, "user", email, "token");

            // Then
            assertThat(response.success()).isTrue();
            assertThat(response.message()).isEqualTo("Operation successful");
            assertThat(response.idempotentSkip()).isTrue();
            assertThat(response.timestamp()).isNotNull();
        }

        @Test
        @DisplayName("should check idempotency with correct parameters")
        void shouldCheckIdempotency_withCorrectParameters() {
            // Given
            UUID userId = UUID.randomUUID();
            String email = "test@example.com";
            when(repository.existsByRecipientAndBizTypeAndBizIdAndStatusInAndCreatedAtAfter(
                            anyString(), anyString(), any(UUID.class), anyList(), any()))
                    .thenReturn(true);

            // When
            EmptyResponse response =
                    service.enqueueVerificationEmail(userId, "user", email, "token");

            // Then
            assertThat(response.success()).isTrue();
            assertThat(response.idempotentSkip()).isTrue();

            verify(repository, never()).save(any());
        }

        @Test
        @DisplayName("should propagate exception when template text rendering fails")
        void shouldPropagateException_whenTextRenderingFails() {
            // Given
            UUID userId = UUID.randomUUID();
            String email = "test@example.com";
            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(0L);
            when(renderer.renderHtml(any())).thenReturn("<html></html>");
            when(renderer.renderText(any()))
                    .thenThrow(new RuntimeException("Text rendering failed"));

            // When & Then
            assertThatThrownBy(
                            () -> service.enqueuePasswordResetEmail(userId, "user", email, "token"))
                    .isInstanceOf(RuntimeException.class)
                    .hasMessage("Text rendering failed");

            verify(repository, never()).save(any());
        }
    }

    @Nested
    @DisplayName("MAIL_ENQUEUED audit event")
    class MailEnqueuedAuditTests {

        @Test
        @DisplayName("should publish MAIL_ENQUEUED when verification email is enqueued")
        void shouldPublishMailEnqueued_whenVerificationEmailEnqueued() {
            // Given
            UUID userId = UUID.randomUUID();
            String email = "test@example.com";
            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(0L);
            when(renderer.renderHtml(any())).thenReturn("<html></html>");
            when(renderer.renderText(any())).thenReturn("text");

            // When
            service.enqueueVerificationEmail(userId, "user", email, "token");

            // Then
            verify(auditLog)
                    .log(
                            eq(userId),
                            eq(AuditAction.MAIL_ENQUEUED),
                            eq(ResourceType.MAIL_OUTBOX),
                            anyString(),
                            eq(SecuritySeverity.INFO),
                            any(AuditDetails.class));
        }

        @Test
        @DisplayName("should publish MAIL_ENQUEUED when password reset email is enqueued")
        void shouldPublishMailEnqueued_whenPasswordResetEmailEnqueued() {
            // Given
            UUID userId = UUID.randomUUID();
            String email = "test@example.com";
            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(0L);
            when(renderer.renderHtml(any())).thenReturn("<html></html>");
            when(renderer.renderText(any())).thenReturn("text");

            // When
            service.enqueuePasswordResetEmail(userId, "user", email, "token");

            // Then
            verify(auditLog)
                    .log(
                            eq(userId),
                            eq(AuditAction.MAIL_ENQUEUED),
                            eq(ResourceType.MAIL_OUTBOX),
                            anyString(),
                            eq(SecuritySeverity.INFO),
                            any(AuditDetails.class));
        }

        @Test
        @DisplayName("should include standardized fields in MAIL_ENQUEUED audit details")
        void shouldIncludeDetails_inMailEnqueuedAudit() {
            // Given
            UUID userId = UUID.randomUUID();
            String email = "test@example.com";
            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(0L);
            when(renderer.renderHtml(any())).thenReturn("<html></html>");
            when(renderer.renderText(any())).thenReturn("text");

            // When
            service.enqueueVerificationEmail(userId, "user", email, "token");

            // Then
            verify(repository).save(outboxCaptor.capture());
            MailOutbox saved = outboxCaptor.getValue();

            verify(auditLog)
                    .log(
                            any(UUID.class),
                            eq(AuditAction.MAIL_ENQUEUED),
                            eq(ResourceType.MAIL_OUTBOX),
                            anyString(),
                            eq(SecuritySeverity.INFO),
                            auditDetailsCaptor.capture());

            AuditDetails details = auditDetailsCaptor.getValue();
            assertThat(details.ext()).containsEntry("mailOutboxId", saved.getId().toString());
            assertThat(details.ext()).containsEntry("templateName", "email-verification");
            assertThat(details.ext()).doesNotContainKey("recipientMasked");
            assertThat(details.ext()).containsEntry("retryCount", 0);
        }

        @Test
        @DisplayName("should not publish MAIL_ENQUEUED when idempotent skip occurs")
        void shouldNotPublishMailEnqueued_whenIdempotentSkip() {
            // Given
            UUID userId = UUID.randomUUID();
            String email = "test@example.com";
            when(repository.existsByRecipientAndBizTypeAndBizIdAndStatusInAndCreatedAtAfter(
                            anyString(), anyString(), any(UUID.class), anyList(), any()))
                    .thenReturn(true);

            // When
            service.enqueueVerificationEmail(userId, "user", email, "token");

            // Then - should publish MAIL_IDEMPOTENT_SKIP, not MAIL_ENQUEUED
            verify(auditLog)
                    .log(
                            eq(userId),
                            eq(AuditAction.MAIL_IDEMPOTENT_SKIP),
                            eq(ResourceType.MAIL_OUTBOX),
                            eq(userId.toString()),
                            eq(SecuritySeverity.INFO),
                            any(AuditDetails.class));
            verify(auditLog, never())
                    .log(
                            any(UUID.class),
                            eq(AuditAction.MAIL_ENQUEUED),
                            any(ResourceType.class),
                            anyString(),
                            any(SecuritySeverity.class),
                            any(AuditDetails.class));
        }
    }

    @Nested
    @DisplayName("configurable paths")
    class ConfigurablePathTests {

        private static final String CUSTOM_BASE_URL = "https://custom.example.com";
        private static final String CUSTOM_VERIFY_PATH = "/custom/verify";
        private static final String CUSTOM_RESET_PATH = "/custom/reset";

        private MailOutboxService createCustomService() {
            CttMailProperties customProperties =
                    new CttMailProperties(
                            new CttMailProperties.From("test@localhost", "CTT Test"),
                            new CttMailProperties.Outbox(5000, 50, 300, 120000),
                            new CttMailProperties.Retry(10, 2.0, 3600, MAX_RETRIES, 0.1),
                            new CttMailProperties.Frontend(
                                    CUSTOM_BASE_URL,
                                    CUSTOM_VERIFY_PATH,
                                    CUSTOM_RESET_PATH,
                                    "/auth/change-email"));
            return new MailOutboxService(
                    repository, renderer, customProperties, auditLog, budgetService);
        }

        private void setupCommonMocks() {
            when(repository.countAttempts(anyString(), anyString(), any())).thenReturn(0L);
            when(renderer.renderHtml(any())).thenReturn("<html></html>");
            when(renderer.renderText(any())).thenReturn("text");
        }

        @Test
        @DisplayName("should use custom frontend paths for verification email link")
        void shouldUseCustomPaths_forVerificationEmailLink() {
            // Given
            MailOutboxService customService = createCustomService();
            setupCommonMocks();
            String token = "custom-token-123";

            // When
            customService.enqueueVerificationEmail(
                    UUID.randomUUID(), "user", "email@test.com", token);

            // Then
            verify(repository).save(outboxCaptor.capture());
            Map<String, Object> payload = outboxCaptor.getValue().getPayload();
            String expectedLink = CUSTOM_BASE_URL + CUSTOM_VERIFY_PATH + "?token=" + token;
            assertThat(payload).containsEntry("verificationLink", expectedLink);
        }

        @Test
        @DisplayName("should use custom frontend paths for password reset email link")
        void shouldUseCustomPaths_forPasswordResetEmailLink() {
            // Given
            MailOutboxService customService = createCustomService();
            setupCommonMocks();
            String token = "custom-reset-token-456";

            // When
            customService.enqueuePasswordResetEmail(
                    UUID.randomUUID(), "user", "email@test.com", token);

            // Then
            verify(repository).save(outboxCaptor.capture());
            Map<String, Object> payload = outboxCaptor.getValue().getPayload();
            String expectedLink = CUSTOM_BASE_URL + CUSTOM_RESET_PATH + "?token=" + token;
            assertThat(payload).containsEntry("resetLink", expectedLink);
        }
    }
}
