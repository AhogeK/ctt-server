package com.ahogek.cttserver.auth;

import com.ahogek.cttserver.auth.dto.PasswordResetRequest;
import com.ahogek.cttserver.common.BaseIntegrationTest;
import com.ahogek.cttserver.common.exception.ErrorCode;
import com.ahogek.cttserver.common.exception.TooManyRequestsException;
import com.ahogek.cttserver.fixtures.UserFixtures;
import com.ahogek.cttserver.mail.service.MailOutboxService;
import com.ahogek.cttserver.user.entity.User;
import com.ahogek.cttserver.user.enums.UserStatus;
import com.ahogek.cttserver.user.repository.UserRepository;

import jakarta.persistence.EntityManager;

import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.http.MediaType;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.test.context.TestPropertySource;
import org.springframework.test.web.servlet.assertj.MockMvcTester;
import org.springframework.transaction.support.TransactionTemplate;

import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.BooleanNode;
import com.fasterxml.jackson.databind.node.TextNode;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.csrf;

/**
 * Proves the password reset request endpoint stays an anti-enumeration surface when the daily
 * sending budget rejects the notification.
 *
 * <p>The global budget is lowered to one for this context: a verification mail spends it, so the
 * reset request is the call that meets {@code RATE_LIMIT_002}. The per-recipient counters cannot be
 * used for this, because they are scoped by business type — a verification mail no longer spends
 * the reset address's allowance. An endpoint that surfaces the rejection would tell the caller the
 * account exists and is active.
 *
 * @author AhogeK
 * @since 2026-12-14
 */
@BaseIntegrationTest
@TestPropertySource(
        properties = {
            "ctt.mail.budget.global-daily=1",
            "ctt.mail.outbox.poll-interval-ms=999999999"
        })
@DisplayName("Password reset under mail protection")
class PasswordResetMailProtectionIntegrationTest {

    private static final String GENERIC_RESET_MESSAGE =
            "If your email address exists in our database, you will receive a password recovery link at your email address in a few minutes.";

    @Autowired private MockMvcTester mvc;
    @Autowired private JdbcClient jdbcClient;
    @Autowired private UserRepository userRepository;
    @Autowired private MailOutboxService mailOutboxService;
    @Autowired private StringRedisTemplate redisTemplate;
    @Autowired private ObjectMapper objectMapper;
    @Autowired private TransactionTemplate transactionTemplate;
    @Autowired private EntityManager entityManager;

    @BeforeEach
    void setUp() {
        clearDatabase();
        clearBudgetKeys();
    }

    @AfterEach
    void tearDown() {
        clearDatabase();
        clearBudgetKeys();
    }

    @Test
    @DisplayName(
            "returns generic success, keeps the token and recovers once the budget is available")
    void shouldReturnGenericSuccess_whenDailyBudgetRejectsPasswordResetMail() throws Exception {
        String email = "pwd-budget." + UUID.randomUUID() + "@test.example";
        User user =
                UserFixtures.regularUser()
                        .email(email)
                        .rawPassword(UserFixtures.DEFAULT_RAW_PASSWORD)
                        .status(UserStatus.ACTIVE)
                        .emailVerified(true)
                        .build();
        userRepository.saveAndFlush(user);

        // Spend the installation's single daily slot, so the reset request reaches the budget
        // guard rather than the RESET_PASSWORD anti-abuse window.
        mailOutboxService.enqueueVerificationEmail(
                user.getId(), user.getDisplayName(), email, "verification-token");

        var response =
                assertThat(
                        mvc.post()
                                .uri("/api/v1/auth/password-reset/request")
                                .with(csrf())
                                .contentType(MediaType.APPLICATION_JSON)
                                .content(passwordResetRequestJson(email)));

        response.hasStatus(200);
        response.bodyJson().extractingPath("$.data.success").isEqualTo(true);
        response.bodyJson().extractingPath("$.data.message").isEqualTo(GENERIC_RESET_MESSAGE);
        response.bodyJson().extractingPath("$.data.idempotentSkip").isEqualTo(false);

        assertThat(countResetMails(email)).isZero();
        assertThat(countActiveResetTokens(user.getId())).isEqualTo(1);

        // A later request, once the budget allows mail again, replaces the outstanding token and
        // queues the reset link normally.
        clearBudgetKeys();

        assertThat(
                        mvc.post()
                                .uri("/api/v1/auth/password-reset/request")
                                .with(csrf())
                                .contentType(MediaType.APPLICATION_JSON)
                                .content(passwordResetRequestJson(email)))
                .hasStatus(200);

        assertThat(countResetMails(email)).isEqualTo(1);
        assertThat(countActiveResetTokens(user.getId())).isEqualTo(1);
        assertThat(countAllResetTokens(user.getId())).isEqualTo(2);
    }

    @Test
    @DisplayName(
            "returns the same generic payload for an active, a repeated and an unknown address")
    void shouldReturnSameGenericPayload_forActiveRepeatAndUnknownAddresses() throws Exception {
        String activeEmail = "pwd-generic." + UUID.randomUUID() + "@test.example";
        User user =
                UserFixtures.regularUser()
                        .email(activeEmail)
                        .rawPassword(UserFixtures.DEFAULT_RAW_PASSWORD)
                        .status(UserStatus.ACTIVE)
                        .emailVerified(true)
                        .build();
        userRepository.saveAndFlush(user);

        JsonNode firstPayload = resetDataPayload(activeEmail);

        assertThat(genericFields(firstPayload))
                .containsEntry("message", TextNode.valueOf(GENERIC_RESET_MESSAGE))
                .containsEntry("idempotentSkip", BooleanNode.FALSE);
        assertThat(countResetMails(activeEmail)).isEqualTo(1);

        // The second request is inside the 10-minute idempotent window: no second mail is
        // written, yet the caller must not learn that its address is known and active.
        JsonNode repeatPayload = resetDataPayload(activeEmail);
        assertThat(countResetMails(activeEmail)).isEqualTo(1);
        assertThat(countAllResetTokens(user.getId())).isEqualTo(2);

        JsonNode unknownPayload =
                resetDataPayload("pwd-missing." + UUID.randomUUID() + "@test.example");

        assertThat(genericFields(repeatPayload)).isEqualTo(genericFields(firstPayload));
        assertThat(genericFields(unknownPayload)).isEqualTo(genericFields(firstPayload));
    }

    @Test
    @DisplayName("keeps the caller's transaction committable when the reset mail is rejected")
    void shouldKeepCallerTransactionCommittable_whenResetMailRejected() {
        String email = "pwd-rollback-only." + UUID.randomUUID() + "@test.example";
        User user =
                UserFixtures.regularUser()
                        .email(email)
                        .rawPassword(UserFixtures.DEFAULT_RAW_PASSWORD)
                        .status(UserStatus.ACTIVE)
                        .emailVerified(true)
                        .build();
        userRepository.saveAndFlush(user);

        // Exhaust the installation's single daily slot so the reset enqueue meets RATE_LIMIT_002.
        mailOutboxService.enqueueVerificationEmail(
                user.getId(), user.getDisplayName(), email, "verification-token");

        AtomicReference<ErrorCode> rejection = new AtomicReference<>();

        // Returning from executeWithoutResult proves the shared transaction was not marked
        // rollback-only: a rollback-only marker would surface here as UnexpectedRollbackException,
        // even though the exception above was caught by the caller.
        transactionTemplate.executeWithoutResult(
                status -> {
                    try {
                        mailOutboxService.enqueuePasswordResetEmail(
                                user.getId(), user.getDisplayName(), email, "reset-token");
                    } catch (TooManyRequestsException ex) {
                        rejection.set(ex.errorCode());
                    }
                });

        assertThat(rejection).hasValue(ErrorCode.RATE_LIMIT_002);
        assertThat(countResetMails(email)).isZero();
    }

    @Test
    @DisplayName("rolls the enqueued reset mail back when the caller's transaction fails")
    void shouldRollBackEnqueuedResetMail_whenCallerTransactionFails() {
        String email = "pwd-orphan." + UUID.randomUUID() + "@test.example";
        User user =
                UserFixtures.regularUser()
                        .email(email)
                        .rawPassword(UserFixtures.DEFAULT_RAW_PASSWORD)
                        .status(UserStatus.ACTIVE)
                        .emailVerified(true)
                        .build();
        userRepository.saveAndFlush(user);

        AtomicLong rowsInsideTransaction = new AtomicLong();

        // The row is flushed and visible inside the caller's transaction, then the caller fails:
        // joining the transaction is what removes it. A REQUIRES_NEW enqueue would have committed
        // the row already and left it as an orphan here.
        assertThatThrownBy(
                        () ->
                                transactionTemplate.executeWithoutResult(
                                        status -> {
                                            mailOutboxService.enqueuePasswordResetEmail(
                                                    user.getId(),
                                                    user.getDisplayName(),
                                                    email,
                                                    "reset-token");
                                            entityManager.flush();
                                            rowsInsideTransaction.set(countResetMails(email));
                                            throw new IllegalStateException(
                                                    "caller fails after the mail was written");
                                        }))
                .isInstanceOf(IllegalStateException.class);

        assertThat(rowsInsideTransaction).hasValue(1);
        assertThat(countResetMails(email)).isZero();
    }

    private String passwordResetRequestJson(String email) throws Exception {
        return objectMapper.writeValueAsString(new PasswordResetRequest(email, null));
    }

    private JsonNode resetDataPayload(String email) throws Exception {
        var result =
                mvc.post()
                        .uri("/api/v1/auth/password-reset/request")
                        .with(csrf())
                        .contentType(MediaType.APPLICATION_JSON)
                        .content(passwordResetRequestJson(email))
                        .exchange();

        assertThat(result).hasStatus(200);
        return objectMapper.readTree(result.getResponse().getContentAsString()).path("data");
    }

    private static Map<String, JsonNode> genericFields(JsonNode data) {
        return Map.of(
                "message", data.path("message"),
                "idempotentSkip", data.path("idempotentSkip"));
    }

    private long countResetMails(String email) {
        return jdbcClient
                .sql(
                        "SELECT COUNT(*) FROM mail_outbox WHERE recipient = ? AND biz_type = 'RESET_PASSWORD'")
                .param(email)
                .query(Long.class)
                .single();
    }

    private long countActiveResetTokens(UUID userId) {
        return jdbcClient
                .sql(
                        "SELECT COUNT(*) FROM password_reset_tokens "
                                + "WHERE user_id = ? AND revoked_at IS NULL AND consumed_at IS NULL")
                .param(userId)
                .query(Long.class)
                .single();
    }

    private long countAllResetTokens(UUID userId) {
        return jdbcClient
                .sql("SELECT COUNT(*) FROM password_reset_tokens WHERE user_id = ?")
                .param(userId)
                .query(Long.class)
                .single();
    }

    private void clearBudgetKeys() {
        Set<String> keys = redisTemplate.keys("mail_budget:*");
        if (keys != null && !keys.isEmpty()) {
            redisTemplate.delete(keys);
        }
    }

    private void clearDatabase() {
        jdbcClient.sql("DELETE FROM audit_logs").update();
        jdbcClient.sql("DELETE FROM mail_outbox").update();
        jdbcClient.sql("DELETE FROM password_reset_tokens").update();
        jdbcClient.sql("DELETE FROM users").update();
    }
}
