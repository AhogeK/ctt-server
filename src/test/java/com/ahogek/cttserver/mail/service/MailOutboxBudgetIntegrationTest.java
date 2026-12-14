package com.ahogek.cttserver.mail.service;

import com.ahogek.cttserver.audit.repository.AuditLogRepository;
import com.ahogek.cttserver.common.BaseIntegrationTest;
import com.ahogek.cttserver.common.exception.ErrorCode;
import com.ahogek.cttserver.common.exception.TooManyRequestsException;
import com.ahogek.cttserver.mail.repository.MailOutboxRepository;
import com.ahogek.cttserver.user.entity.User;
import com.ahogek.cttserver.user.repository.UserRepository;

import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.test.context.TestPropertySource;

import java.util.Set;
import java.util.UUID;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * Proves the daily budget is enforced by the outbox write path itself, before rendering.
 *
 * <p>The per-recipient limit is lowered to one for this context so a second attempt reaches the
 * budget instead of the anti-abuse window.
 *
 * @author AhogeK
 * @since 2026-12-14
 */
@BaseIntegrationTest
@TestPropertySource(
        properties = {
            "ctt.mail.budget.global-daily=1000",
            "ctt.mail.budget.per-recipient-daily=1",
            "ctt.mail.outbox.poll-interval-ms=999999999"
        })
@DisplayName("Mail outbox daily budget")
class MailOutboxBudgetIntegrationTest {

    private static final String RECIPIENT = "outbox-budget@test.example";

    @Autowired private MailOutboxService mailOutboxService;
    @Autowired private MailOutboxRepository mailOutboxRepository;
    @Autowired private AuditLogRepository auditLogRepository;
    @Autowired private UserRepository userRepository;
    @Autowired private StringRedisTemplate redisTemplate;

    @BeforeEach
    void setUp() {
        mailOutboxRepository.deleteAll();
        auditLogRepository.deleteAll();
        userRepository.deleteAll();
        Set<String> keys = redisTemplate.keys("mail_budget:*");
        if (keys != null && !keys.isEmpty()) {
            redisTemplate.delete(keys);
        }
    }

    @AfterEach
    void tearDown() {
        mailOutboxRepository.deleteAll();
        auditLogRepository.deleteAll();
        userRepository.deleteAll();
    }

    @Test
    @DisplayName("rejects the second email to one recipient and leaves the counter at one")
    void shouldRejectSecondEmail_whenPerRecipientBudgetIsOne() {
        UUID firstUser = createUser();
        UUID secondUser = createUser();

        mailOutboxService.enqueueVerificationEmail(firstUser, "BudgetUser", RECIPIENT, "token-one");

        assertThatThrownBy(
                        () ->
                                mailOutboxService.enqueueVerificationEmail(
                                        secondUser, "BudgetUser", RECIPIENT, "token-two"))
                .isInstanceOf(TooManyRequestsException.class)
                .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);

        assertThat(mailOutboxRepository.count()).isEqualTo(1);
        assertThat(
                        redisTemplate
                                .opsForValue()
                                .get(MailBudgetService.recipientKey(RECIPIENT, "REGISTER_VERIFY")))
                .isEqualTo("1");
    }

    private UUID createUser() {
        User user = new User();
        user.setEmail("budget-" + UUID.randomUUID() + "@test.example");
        user.setDisplayName("BudgetUser");
        return userRepository.saveAndFlush(user).getId();
    }
}
