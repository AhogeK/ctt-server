package com.ahogek.cttserver.mail.service;

import com.ahogek.cttserver.audit.enums.AuditAction;
import com.ahogek.cttserver.audit.enums.ResourceType;
import com.ahogek.cttserver.audit.enums.SecuritySeverity;
import com.ahogek.cttserver.audit.model.AuditDetails;
import com.ahogek.cttserver.audit.service.AuditLogService;
import com.ahogek.cttserver.common.metrics.BusinessMetrics;
import com.ahogek.cttserver.mail.dispatch.ExponentialBackoffRetryStrategy;
import com.ahogek.cttserver.mail.dispatch.MailDispatcher;
import com.ahogek.cttserver.mail.entity.MailOutbox;
import com.ahogek.cttserver.mail.enums.MailOutboxStatus;
import com.ahogek.cttserver.mail.repository.MailOutboxRepository;

import jakarta.mail.Address;
import jakarta.mail.SendFailedException;
import jakarta.mail.internet.InternetAddress;

import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Nested;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.mockito.ArgumentCaptor;
import org.mockito.Captor;
import org.mockito.Mock;
import org.mockito.junit.jupiter.MockitoExtension;
import org.slf4j.LoggerFactory;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.dao.OptimisticLockingFailureException;
import org.springframework.mail.MailSendException;

import java.time.Instant;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import java.util.stream.Collectors;

import ch.qos.logback.classic.Logger;
import ch.qos.logback.classic.spi.ILoggingEvent;
import ch.qos.logback.core.read.ListAppender;
import io.micrometer.core.instrument.simple.SimpleMeterRegistry;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyInt;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.doThrow;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.verifyNoInteractions;
import static org.mockito.Mockito.when;

@ExtendWith({MockitoExtension.class, OutputCaptureExtension.class})
class MailOutboxProcessorTest {

    private static final int MAX_ATTEMPTS = 5;

    @Mock private MailOutboxRepository outboxRepository;
    @Mock private MailDispatcher mailDispatcher;
    @Mock private AuditLogService auditLogService;
    @Mock private ExponentialBackoffRetryStrategy retryStrategy;

    @Captor private ArgumentCaptor<MailOutbox> outboxCaptor;
    @Captor private ArgumentCaptor<AuditDetails> auditDetailsCaptor;

    private SimpleMeterRegistry registry;
    private MailOutboxProcessor processor;

    @BeforeEach
    void setUp() {
        registry = new SimpleMeterRegistry();
        processor =
                new MailOutboxProcessor(
                        outboxRepository,
                        mailDispatcher,
                        auditLogService,
                        retryStrategy,
                        new BusinessMetrics(registry));
    }

    @Nested
    @DisplayName("processSingleMessage - Success Path")
    class SuccessPathTests {

        @Test
        @DisplayName("should mark sending, dispatch, mark sent and publish audit on success")
        void shouldProcessSuccessfully() throws Exception {
            // Given
            MailOutbox outbox = createPendingOutbox();
            when(outboxRepository.saveAndFlush(any())).thenReturn(outbox);

            // When
            processor.processSingleMessage(outbox);

            // Then
            verify(outboxRepository).save(any());
            verify(mailDispatcher).dispatch(any());
            verify(auditLogService)
                    .log(
                            eq(outbox.getBizId()),
                            eq(AuditAction.MAIL_SENT),
                            eq(ResourceType.MAIL_OUTBOX),
                            eq(outbox.getId().toString()),
                            eq(SecuritySeverity.INFO),
                            auditDetailsCaptor.capture());

            AuditDetails details = auditDetailsCaptor.getValue();
            assertThat(details.ext()).containsEntry("mailOutboxId", outbox.getId().toString());
            assertThat(details.ext()).containsEntry("templateName", outbox.getTemplateCode());
            assertThat(details.ext()).doesNotContainKey("recipientMasked");
            assertThat(details.ext()).containsEntry("retryCount", outbox.getRetryCount());
            assertThat(registry.get(BusinessMetrics.MAIL_SENT).counter().count()).isEqualTo(1.0);
        }
    }

    @Nested
    @DisplayName("processSingleMessage - Retry Path")
    class RetryPathTests {

        @Test
        @DisplayName("should schedule retry with strategy on failure")
        void shouldScheduleRetry_onFailure() throws Exception {
            // Given
            MailOutbox outbox = createPendingOutbox();
            outbox.setRetryCount(0);
            when(outboxRepository.saveAndFlush(any())).thenReturn(outbox);
            when(outboxRepository.findById(outbox.getId())).thenReturn(Optional.of(outbox));
            doThrow(temporaryFailure()).when(mailDispatcher).dispatch(any());

            Instant expectedRetryTime = Instant.now().plusSeconds(60);
            when(retryStrategy.calculateNextRetryTime(0)).thenReturn(expectedRetryTime);

            // When
            processor.processSingleMessage(outbox);

            // Then
            verify(retryStrategy).calculateNextRetryTime(0);
            verify(outboxRepository).save(outboxCaptor.capture());
            MailOutbox saved = outboxCaptor.getValue();

            assertThat(saved.getStatus()).isEqualTo(MailOutboxStatus.FAILED);
            assertThat(saved.getRetryCount()).isEqualTo(1);
            assertThat(saved.getLastError()).isEqualTo("450 temporary");
            assertThat(saved.getNextRetryAt()).isEqualTo(expectedRetryTime);

            verify(auditLogService)
                    .log(
                            eq(outbox.getBizId()),
                            eq(AuditAction.MAIL_DELIVERY_FAILED),
                            eq(ResourceType.MAIL_OUTBOX),
                            eq(outbox.getId().toString()),
                            eq(SecuritySeverity.WARNING),
                            any(AuditDetails.class));
        }

        @Test
        @DisplayName("should mask the recipient in delivery-failure logs")
        void shouldMaskRecipient_whenDeliveryFails(CapturedOutput output) throws Exception {
            MailOutbox outbox = createPendingOutbox();
            when(outboxRepository.saveAndFlush(any())).thenReturn(outbox);
            when(outboxRepository.findById(outbox.getId())).thenReturn(Optional.of(outbox));
            doThrow(temporaryFailure()).when(mailDispatcher).dispatch(any());
            when(retryStrategy.calculateNextRetryTime(0)).thenReturn(Instant.now().plusSeconds(60));

            processor.processSingleMessage(outbox);

            assertThat(output).contains("te***@example.com").doesNotContain("test@example.com");
        }

        @Test
        @DisplayName("should call strategy with correct retry count")
        void shouldCallStrategyWithCorrectRetryCount() throws Exception {
            // Given
            MailOutbox outbox = createPendingOutbox();
            outbox.setRetryCount(2);
            when(outboxRepository.saveAndFlush(any())).thenReturn(outbox);
            when(outboxRepository.findById(outbox.getId())).thenReturn(Optional.of(outbox));
            doThrow(temporaryFailure()).when(mailDispatcher).dispatch(any());

            Instant expectedRetryTime = Instant.now().plusSeconds(120);
            when(retryStrategy.calculateNextRetryTime(2)).thenReturn(expectedRetryTime);

            // When
            processor.processSingleMessage(outbox);

            // Then
            verify(retryStrategy).calculateNextRetryTime(2);
        }
    }

    @Nested
    @DisplayName("processSingleMessage - Exhausted Path")
    class ExhaustedPathTests {

        @Test
        @DisplayName("should mark cancelled and publish exhausted audit when max retries reached")
        void shouldMarkCancelled_whenMaxRetriesReached() throws Exception {
            // Given
            MailOutbox outbox = createPendingOutbox();
            outbox.setRetryCount(MAX_ATTEMPTS - 1);
            outbox.setMaxRetries(MAX_ATTEMPTS);
            when(outboxRepository.saveAndFlush(any())).thenReturn(outbox);
            when(outboxRepository.findById(outbox.getId())).thenReturn(Optional.of(outbox));
            doThrow(temporaryFailure()).when(mailDispatcher).dispatch(any());
            when(retryStrategy.calculateNextRetryTime(MAX_ATTEMPTS - 1))
                    .thenReturn(Instant.now().plusSeconds(60));

            // When
            processor.processSingleMessage(outbox);

            // Then
            verify(outboxRepository).save(outboxCaptor.capture());
            MailOutbox saved = outboxCaptor.getValue();

            assertThat(saved.getStatus()).isEqualTo(MailOutboxStatus.CANCELLED);
            assertThat(saved.getRetryCount()).isEqualTo(MAX_ATTEMPTS);

            verify(auditLogService)
                    .log(
                            eq(outbox.getBizId()),
                            eq(AuditAction.MAIL_DELIVERY_EXHAUSTED),
                            eq(ResourceType.MAIL_OUTBOX),
                            eq(outbox.getId().toString()),
                            eq(SecuritySeverity.CRITICAL),
                            auditDetailsCaptor.capture());

            AuditDetails details = auditDetailsCaptor.getValue();
            assertThat(details.ext()).containsEntry("mailOutboxId", outbox.getId().toString());
            assertThat(details.ext()).containsEntry("retryCount", MAX_ATTEMPTS);
            assertThat(details.ext()).doesNotContainKey("lastError");
        }
    }

    @Nested
    @DisplayName("processSingleMessage - Optimistic Locking")
    class OptimisticLockingTests {

        @Test
        @DisplayName("should silently skip when optimistic lock conflict occurs")
        void shouldSilentlySkip_onOptimisticLockConflict() {
            // Given
            MailOutbox outbox = createPendingOutbox();
            when(outboxRepository.saveAndFlush(any()))
                    .thenThrow(new OptimisticLockingFailureException("Conflict"));

            // When
            processor.processSingleMessage(outbox);

            // Then
            verifyNoInteractions(mailDispatcher);
            verify(auditLogService, never())
                    .log(any(), any(), any(), any(), any(), any(AuditDetails.class));
        }
    }

    @Nested
    @DisplayName("Audit Event Details")
    class AuditEventDetailsTests {

        @Test
        @DisplayName("should include standardized fields in MAIL_SENT audit")
        void shouldIncludeStandardizedFields_inMailSentAudit() {
            // Given
            MailOutbox outbox = createPendingOutbox();
            when(outboxRepository.saveAndFlush(any())).thenReturn(outbox);

            // When
            processor.processSingleMessage(outbox);

            // Then
            verify(auditLogService)
                    .log(
                            any(),
                            eq(AuditAction.MAIL_SENT),
                            any(),
                            any(),
                            any(),
                            auditDetailsCaptor.capture());

            AuditDetails details = auditDetailsCaptor.getValue();
            assertThat(details.ext()).containsEntry("mailOutboxId", outbox.getId().toString());
            assertThat(details.ext()).containsEntry("templateName", outbox.getTemplateCode());
            assertThat(details.ext()).doesNotContainKey("recipientMasked");
            assertThat(details.ext()).containsEntry("retryCount", 0);
            assertThat(details.ext()).doesNotContainKey("lastError");
        }

        @Test
        @DisplayName("should include retry information in MAIL_DELIVERY_FAILED audit")
        void shouldIncludeRetryInfo_inFailedAudit() throws Exception {
            // Given
            MailOutbox outbox = createPendingOutbox();
            outbox.setRetryCount(1);
            outbox.setMaxRetries(5);
            when(outboxRepository.saveAndFlush(any())).thenReturn(outbox);
            when(outboxRepository.findById(outbox.getId())).thenReturn(Optional.of(outbox));
            doThrow(temporaryFailure()).when(mailDispatcher).dispatch(any());
            when(retryStrategy.calculateNextRetryTime(1))
                    .thenReturn(Instant.now().plusSeconds(120));

            // When
            processor.processSingleMessage(outbox);

            // Then
            verify(auditLogService)
                    .log(
                            any(),
                            eq(AuditAction.MAIL_DELIVERY_FAILED),
                            any(),
                            any(),
                            any(),
                            auditDetailsCaptor.capture());

            AuditDetails details = auditDetailsCaptor.getValue();
            assertThat(details.ext()).containsEntry("retryCount", 2);
            assertThat(details.ext()).doesNotContainKey("lastError");
        }

        @Test
        @DisplayName("should not store provider error text when delivery fails")
        void shouldNotStoreProviderError_whenDeliveryFails() throws Exception {
            // Given
            MailOutbox outbox = createPendingOutbox();
            when(outboxRepository.saveAndFlush(any())).thenReturn(outbox);
            when(outboxRepository.findById(outbox.getId())).thenReturn(Optional.of(outbox));
            doThrow(temporaryFailure()).when(mailDispatcher).dispatch(any());
            when(retryStrategy.calculateNextRetryTime(0)).thenReturn(Instant.now().plusSeconds(60));

            // When
            processor.processSingleMessage(outbox);

            // Then
            verify(auditLogService)
                    .log(
                            any(),
                            eq(AuditAction.MAIL_DELIVERY_FAILED),
                            any(),
                            any(),
                            any(),
                            auditDetailsCaptor.capture());

            AuditDetails details = auditDetailsCaptor.getValue();
            assertThat(details.ext()).doesNotContainKey("lastError");
            assertThat(details.ext().toString())
                    .doesNotContain("user@example.com")
                    .doesNotContain("SMTP error");
        }
    }

    @Nested
    @DisplayName("Provider failure taxonomy")
    class ProviderFailureTaxonomyTests {

        @Test
        @DisplayName("should cancel without retry on SMTP 5xx")
        void shouldCancelWithoutRetry_whenSmtp5xx() throws Exception {
            MailOutbox outbox = createPendingOutbox();
            when(outboxRepository.saveAndFlush(any())).thenReturn(outbox);
            when(outboxRepository.findById(outbox.getId())).thenReturn(Optional.of(outbox));
            doThrow(permanentFailure(550)).when(mailDispatcher).dispatch(any());

            Logger logger = (Logger) LoggerFactory.getLogger(MailOutboxProcessor.class);
            ListAppender<ILoggingEvent> appender = new ListAppender<>();
            appender.start();
            logger.addAppender(appender);
            try {
                processor.processSingleMessage(outbox);
            } finally {
                logger.detachAppender(appender);
                appender.stop();
            }

            verify(mailDispatcher).dispatch(any());
            verify(retryStrategy, never()).calculateNextRetryTime(anyInt());
            verify(outboxRepository).save(outboxCaptor.capture());
            MailOutbox saved = outboxCaptor.getValue();
            assertThat(saved.getStatus()).isEqualTo(MailOutboxStatus.CANCELLED);
            assertThat(saved.getRetryCount()).isEqualTo(1);
            assertThat(saved.getLastError()).isEqualTo("550 permanent");
            verify(auditLogService)
                    .log(
                            eq(outbox.getBizId()),
                            eq(AuditAction.MAIL_DELIVERY_FAILED),
                            eq(ResourceType.MAIL_OUTBOX),
                            eq(outbox.getId().toString()),
                            eq(SecuritySeverity.WARNING),
                            any(AuditDetails.class));
            assertThat(appender.list)
                    .anySatisfy(
                            event -> {
                                Map<String, String> fields =
                                        event.getKeyValuePairs().stream()
                                                .collect(
                                                        Collectors.toMap(
                                                                pair -> pair.key,
                                                                pair ->
                                                                        String.valueOf(
                                                                                pair.value)));
                                assertThat(fields)
                                        .containsEntry("smtp_status_code", "550")
                                        .containsEntry("failure_class", "permanent");
                            });
        }

        @Test
        @DisplayName("should attempt a rejected address exactly once")
        void shouldAttemptBadAddressOnce_whenProviderRejectsRecipient() throws Exception {
            MailOutbox outbox = createPendingOutbox();
            when(outboxRepository.saveAndFlush(any())).thenReturn(outbox);
            when(outboxRepository.findById(outbox.getId())).thenReturn(Optional.of(outbox));
            doThrow(badAddressFailure()).when(mailDispatcher).dispatch(any());

            processor.processSingleMessage(outbox);

            verify(mailDispatcher).dispatch(any());
            verify(retryStrategy, never()).calculateNextRetryTime(anyInt());
            verify(outboxRepository).save(outboxCaptor.capture());
            assertThat(outboxCaptor.getValue().getStatus()).isEqualTo(MailOutboxStatus.CANCELLED);
            assertThat(outboxCaptor.getValue().getLastError()).isEqualTo("550 permanent");
        }

        @Test
        @DisplayName("should schedule bounded backoff on SMTP 4xx")
        void shouldScheduleBackoff_whenSmtp4xx() throws Exception {
            MailOutbox outbox = createPendingOutbox();
            when(outboxRepository.saveAndFlush(any())).thenReturn(outbox);
            when(outboxRepository.findById(outbox.getId())).thenReturn(Optional.of(outbox));
            doThrow(temporaryFailure()).when(mailDispatcher).dispatch(any());
            Instant nextRetry = Instant.now().plusSeconds(60);
            when(retryStrategy.calculateNextRetryTime(0)).thenReturn(nextRetry);

            processor.processSingleMessage(outbox);

            verify(retryStrategy).calculateNextRetryTime(0);
            verify(outboxRepository).save(outboxCaptor.capture());
            assertThat(outboxCaptor.getValue().getStatus()).isEqualTo(MailOutboxStatus.FAILED);
            assertThat(outboxCaptor.getValue().getNextRetryAt()).isEqualTo(nextRetry);
            assertThat(outboxCaptor.getValue().getLastError()).isEqualTo("450 temporary");
        }

        @Test
        @DisplayName("should log the provider status code as structured fields")
        void shouldLogStatusCode_whenSmtp4xx() throws Exception {
            MailOutbox outbox = createPendingOutbox();
            when(outboxRepository.saveAndFlush(any())).thenReturn(outbox);
            when(outboxRepository.findById(outbox.getId())).thenReturn(Optional.of(outbox));
            doThrow(temporaryFailure()).when(mailDispatcher).dispatch(any());
            when(retryStrategy.calculateNextRetryTime(0)).thenReturn(Instant.now().plusSeconds(60));

            Logger logger = (Logger) LoggerFactory.getLogger(MailOutboxProcessor.class);
            ListAppender<ILoggingEvent> appender = new ListAppender<>();
            appender.start();
            logger.addAppender(appender);
            try {
                processor.processSingleMessage(outbox);
            } finally {
                logger.detachAppender(appender);
                appender.stop();
            }

            assertThat(appender.list)
                    .anySatisfy(
                            event -> {
                                Map<String, String> fields =
                                        event.getKeyValuePairs().stream()
                                                .collect(
                                                        Collectors.toMap(
                                                                pair -> pair.key,
                                                                pair ->
                                                                        String.valueOf(
                                                                                pair.value)));
                                assertThat(fields)
                                        .containsEntry("smtp_status_code", "450")
                                        .containsEntry("failure_class", "temporary");
                            });
        }

        @Test
        @DisplayName("should never log or persist raw provider error text")
        void shouldNotLeakProviderText_whenDeliveryFails(CapturedOutput output) throws Exception {
            String apiKey = "re_secret-should-never-be-logged";
            MailOutbox outbox = createPendingOutbox();
            String rawResponse = "550 " + apiKey + " test@example.com";
            when(outboxRepository.saveAndFlush(any())).thenReturn(outbox);
            when(outboxRepository.findById(outbox.getId())).thenReturn(Optional.of(outbox));
            doThrow(new MailSendException(rawResponse, new ProviderSmtpException(550, rawResponse)))
                    .when(mailDispatcher)
                    .dispatch(any());

            processor.processSingleMessage(outbox);

            assertThat(output).doesNotContain(apiKey).doesNotContain("test@example.com");
            verify(outboxRepository).save(outboxCaptor.capture());
            assertThat(outboxCaptor.getValue().getLastError())
                    .doesNotContain(apiKey)
                    .doesNotContain("test@example.com");
            verify(auditLogService)
                    .log(
                            any(),
                            eq(AuditAction.MAIL_DELIVERY_FAILED),
                            any(),
                            any(),
                            any(),
                            auditDetailsCaptor.capture());
            assertThat(auditDetailsCaptor.getValue().ext().toString())
                    .doesNotContain(apiKey)
                    .doesNotContain("test@example.com");
        }
    }

    private MailOutbox createPendingOutbox() {
        MailOutbox outbox = new MailOutbox();
        outbox.setId(UUID.randomUUID());
        outbox.setBizId(UUID.randomUUID());
        outbox.setRecipient("test@example.com");
        outbox.setSubject("Test Subject");
        outbox.setBodyHtml("<html><body>Test</body></html>");
        outbox.setBodyText("Test plain text");
        outbox.setBizType("REGISTER_VERIFY");
        outbox.setTemplateCode("email-verification");
        outbox.setStatus(MailOutboxStatus.PENDING);
        outbox.setRetryCount(0);
        outbox.setMaxRetries(MAX_ATTEMPTS);
        outbox.setTraceId("trace-123");
        return outbox;
    }

    private static MailSendException temporaryFailure() {
        return new MailSendException(
                "Temporary SMTP failure", new ProviderSmtpException(450, "450 try again later"));
    }

    private static MailSendException permanentFailure(int code) {
        return new MailSendException(
                "Permanent SMTP failure", new ProviderSmtpException(code, code + " rejected"));
    }

    private static MailSendException badAddressFailure() throws Exception {
        return new MailSendException(
                "Bad recipient",
                new ProviderSmtpException(
                        550,
                        "550 bad@example.com: user unknown",
                        new Address[] {new InternetAddress("bad@example.com")}));
    }

    /** Mimics the provider SMTP exception without depending on its runtime-only class. */
    private static final class ProviderSmtpException extends SendFailedException {
        private final int returnCode;

        private ProviderSmtpException(int returnCode, String message) {
            this(returnCode, message, new Address[0]);
        }

        private ProviderSmtpException(int returnCode, String message, Address[] invalid) {
            super(message, null, null, null, invalid);
            this.returnCode = returnCode;
        }

        public int getReturnCode() {
            return returnCode;
        }
    }
}
