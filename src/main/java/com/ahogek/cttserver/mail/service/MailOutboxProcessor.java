package com.ahogek.cttserver.mail.service;

import com.ahogek.cttserver.audit.enums.AuditAction;
import com.ahogek.cttserver.audit.enums.ResourceType;
import com.ahogek.cttserver.audit.enums.SecuritySeverity;
import com.ahogek.cttserver.audit.service.AuditLogService;
import com.ahogek.cttserver.common.logging.LogRecord;
import com.ahogek.cttserver.common.metrics.BusinessMetrics;
import com.ahogek.cttserver.common.utils.DesensitizeUtils;
import com.ahogek.cttserver.mail.dispatch.ExponentialBackoffRetryStrategy;
import com.ahogek.cttserver.mail.dispatch.MailDeliveryFailure;
import com.ahogek.cttserver.mail.dispatch.MailDispatcher;
import com.ahogek.cttserver.mail.dispatch.SmtpFailureClassifier;
import com.ahogek.cttserver.mail.entity.MailOutbox;
import com.ahogek.cttserver.mail.enums.MailOutboxStatus;
import com.ahogek.cttserver.mail.repository.MailOutboxRepository;

import jakarta.mail.MessagingException;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.dao.OptimisticLockingFailureException;
import org.springframework.mail.MailException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

import java.io.UnsupportedEncodingException;
import java.time.Instant;
import java.util.UUID;

/**
 * Single-message processor for outbox email delivery.
 *
 * <p>Handles the complete lifecycle of a single email delivery attempt:
 *
 * <ul>
 *   <li>Optimistic locking via {@code @Version} to prevent duplicate sends
 *   <li>State transitions: PENDING → SENDING → SENT/FAILED
 *   <li>Exponential backoff retry scheduling with jitter
 *   <li>Audit event publishing for delivery tracking
 * </ul>
 *
 * <p>Transaction isolation: Each message is processed in a separate transaction ({@code
 * REQUIRES_NEW}) so that failures don't rollback the entire batch.
 *
 * @author AhogeK
 * @since 2026-03-20
 * @see MailOutboxPoller
 * @see MailDispatcher
 * @see ExponentialBackoffRetryStrategy
 */
@Service
public class MailOutboxProcessor {

    private static final Logger log = LoggerFactory.getLogger(MailOutboxProcessor.class);

    private final MailOutboxRepository outboxRepository;
    private final MailDispatcher mailDispatcher;
    private final AuditLogService auditLogService;
    private final ExponentialBackoffRetryStrategy retryStrategy;
    private final BusinessMetrics metrics;

    public MailOutboxProcessor(
            MailOutboxRepository outboxRepository,
            MailDispatcher mailDispatcher,
            AuditLogService auditLogService,
            ExponentialBackoffRetryStrategy retryStrategy,
            BusinessMetrics metrics) {
        this.outboxRepository = outboxRepository;
        this.mailDispatcher = mailDispatcher;
        this.auditLogService = auditLogService;
        this.retryStrategy = retryStrategy;
        this.metrics = metrics;
    }

    /**
     * Processes a single outbox message with isolated transaction.
     *
     * <p>Workflow:
     *
     * <ol>
     *   <li>Mark message as SENDING (optimistic lock check)
     *   <li>Dispatch via SMTP
     *   <li>On success: mark SENT, publish MAIL_SENT audit
     *   <li>On failure: calculate next retry, mark FAILED, publish MAIL_DELIVERY_FAILED audit
     *   <li>If retries exhausted: mark CANCELLED, publish MAIL_DELIVERY_EXHAUSTED audit
     * </ol>
     *
     * <p>Optimistic locking failures are silently ignored (another node processed it).
     *
     * @param outbox the outbox entry to process
     */
    @Transactional(propagation = Propagation.REQUIRES_NEW)
    public void processSingleMessage(MailOutbox outbox) {
        UUID messageId = outbox.getId();

        try {
            // Merge detached entity into persistence context
            MailOutbox managedOutbox = outboxRepository.saveAndFlush(outbox);

            // Optimistic lock: mark as SENDING
            managedOutbox.markSending();
            outboxRepository.saveAndFlush(managedOutbox);

            log.debug(
                    "Processing email [id={}, traceId={}] to {}",
                    messageId,
                    managedOutbox.getTraceId(),
                    DesensitizeUtils.maskEmail(managedOutbox.getRecipient()));

            // Attempt SMTP delivery
            mailDispatcher.dispatch(managedOutbox);

            // Success: mark as SENT
            managedOutbox.markSent();
            outboxRepository.save(managedOutbox);

            log.info(
                    "Email sent successfully [id={}] to {}",
                    messageId,
                    DesensitizeUtils.maskEmail(managedOutbox.getRecipient()));

            metrics.recordMailSent();
            publishMailSentAudit(managedOutbox);

        } catch (OptimisticLockingFailureException _) {
            // Another node is processing this message - skip silently
            log.debug("Optimistic lock conflict for email [id={}], skipping", messageId);

        } catch (MessagingException | UnsupportedEncodingException | MailException e) {
            MailDeliveryFailure failure = SmtpFailureClassifier.classify(e);
            outboxRepository
                    .findById(messageId)
                    .ifPresent(currentOutbox -> handleDeliveryFailure(currentOutbox, failure));
        }
    }

    /**
     * Applies the provider failure taxonomy to the outbox state machine.
     *
     * <p>An SMTP 5xx reply (or a local message-construction error) is permanent: the message is
     * cancelled after one attempt. Every other failure schedules bounded exponential backoff and is
     * cancelled only when the configured attempt limit is reached.
     *
     * @param outbox the failed message
     * @param failure classified provider failure; its code is safe to log and persist
     */
    private void handleDeliveryFailure(MailOutbox outbox, MailDeliveryFailure failure) {
        UUID messageId = outbox.getId();
        String sanitizedError = failure.statusCode() + " " + failure.failureClass();

        if (failure.permanent()) {
            outbox.markPermanentFailure(sanitizedError);
            outboxRepository.save(outbox);

            logDeliveryFailure(
                    outbox, failure, "Mail delivery failed permanently [id={}] to {}, status={}");
            publishMailDeliveryFailedAudit(outbox);
            return;
        }

        Instant nextRetryAt = retryStrategy.calculateNextRetryTime(outbox.getRetryCount());
        outbox.markFailed(sanitizedError, nextRetryAt);
        outboxRepository.save(outbox);

        if (outbox.getStatus() == MailOutboxStatus.CANCELLED) {
            logDeliveryFailure(
                    outbox,
                    failure,
                    "Email delivery exhausted max retries [id={}] to {}, status={}");
            publishMailDeliveryExhaustedAudit(outbox);
        } else {
            log.atWarn()
                    .addKeyValue("outbox_id", messageId.toString())
                    .addKeyValue("smtp_status_code", failure.statusCode())
                    .addKeyValue("failure_class", failure.failureClass())
                    .addKeyValue("retry_count", outbox.getRetryCount())
                    .log(
                            "Email delivery failed [id={}] to {}, status={}, retry {}/{} scheduled at {}",
                            messageId,
                            DesensitizeUtils.maskEmail(outbox.getRecipient()),
                            failure.statusCode(),
                            outbox.getRetryCount(),
                            outbox.getMaxRetries(),
                            nextRetryAt);
            publishMailDeliveryFailedAudit(outbox);
        }
    }

    private void logDeliveryFailure(
            MailOutbox outbox, MailDeliveryFailure failure, String message) {
        LogRecord.warn(MailOutboxProcessor.class)
                .with("outbox_id", outbox.getId().toString())
                .with("smtp_status_code", failure.statusCode())
                .with("failure_class", failure.failureClass())
                .with("retry_count", outbox.getRetryCount())
                .log(
                        message,
                        outbox.getId(),
                        DesensitizeUtils.maskEmail(outbox.getRecipient()),
                        failure.statusCode());
    }

    private void publishMailSentAudit(MailOutbox outbox) {
        auditLogService.log(
                outbox.getBizId(),
                AuditAction.MAIL_SENT,
                ResourceType.MAIL_OUTBOX,
                outbox.getId().toString(),
                SecuritySeverity.INFO,
                MailOutboxAuditDetails.of(outbox));
    }

    private void publishMailDeliveryFailedAudit(MailOutbox outbox) {
        auditLogService.log(
                outbox.getBizId(),
                AuditAction.MAIL_DELIVERY_FAILED,
                ResourceType.MAIL_OUTBOX,
                outbox.getId().toString(),
                SecuritySeverity.WARNING,
                MailOutboxAuditDetails.of(outbox));
    }

    private void publishMailDeliveryExhaustedAudit(MailOutbox outbox) {
        auditLogService.log(
                outbox.getBizId(),
                AuditAction.MAIL_DELIVERY_EXHAUSTED,
                ResourceType.MAIL_OUTBOX,
                outbox.getId().toString(),
                SecuritySeverity.CRITICAL,
                MailOutboxAuditDetails.of(outbox));
    }
}
