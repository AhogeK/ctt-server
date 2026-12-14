package com.ahogek.cttserver.mail.service;

import com.ahogek.cttserver.common.BaseIntegrationTest;
import com.ahogek.cttserver.common.config.properties.MailBudgetProperties;
import com.ahogek.cttserver.common.exception.ErrorCode;
import com.ahogek.cttserver.common.exception.TooManyRequestsException;
import com.ahogek.cttserver.common.metrics.BusinessMetrics;

import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.data.redis.core.StringRedisTemplate;

import java.time.Duration;
import java.util.Set;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * Verifies the daily budget against a real Redis instance.
 *
 * <p>The atomic script is the part a mock cannot prove: every counter must be checked before any is
 * incremented, so a rejected request leaves the budget untouched.
 *
 * @author AhogeK
 * @since 2026-12-14
 */
@BaseIntegrationTest
@DisplayName("Mail daily budget")
class MailBudgetServiceIntegrationTest {

    private static final String RECIPIENT = "budget-a@test.example";
    private static final String OTHER_RECIPIENT = "budget-b@test.example";
    private static final String BIZ_TYPE = "RESET_PASSWORD";
    private static final String OTHER_BIZ_TYPE = "REGISTER_VERIFY";
    private static final String CLIENT_IP = "198.51.100.10";
    private static final String OTHER_CLIENT_IP = "198.51.100.11";

    @Autowired private StringRedisTemplate redisTemplate;

    @Autowired private BusinessMetrics metrics;

    @BeforeEach
    void clearBudgetKeys() {
        Set<String> keys = redisTemplate.keys("mail_budget:*");
        if (keys != null && !keys.isEmpty()) {
            redisTemplate.delete(keys);
        }
    }

    @AfterEach
    void removeBudgetKeys() {
        clearBudgetKeys();
    }

    private MailBudgetService service(
            int globalDaily, int perRecipientDaily, int perClientIpDaily) {
        return new MailBudgetService(
                redisTemplate,
                new MailBudgetProperties(globalDaily, perRecipientDaily, perClientIpDaily),
                metrics);
    }

    @Test
    @DisplayName("enforces the recipient limit without spending the global budget")
    void shouldIsolateRecipients_whenPerRecipientLimitIsReached() {
        MailBudgetService budget = service(100, 1, 100);

        budget.enforceDailyBudget(RECIPIENT, BIZ_TYPE, null);

        assertThatThrownBy(() -> budget.enforceDailyBudget(RECIPIENT, BIZ_TYPE, null))
                .isInstanceOf(TooManyRequestsException.class)
                .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);

        budget.enforceDailyBudget(OTHER_RECIPIENT, BIZ_TYPE, null);

        assertThat(redisTemplate.opsForValue().get(MailBudgetService.GLOBAL_KEY)).isEqualTo("2");
        assertThat(
                        redisTemplate
                                .opsForValue()
                                .get(MailBudgetService.recipientKey(RECIPIENT, BIZ_TYPE)))
                .isEqualTo("1");
    }

    @Test
    @DisplayName("one business type cannot exhaust another type's allowance for the same address")
    void shouldIsolateBusinessTypes_whenTheRecipientLimitIsReached() {
        MailBudgetService budget = service(100, 1, 100);

        budget.enforceDailyBudget(RECIPIENT, BIZ_TYPE, null);
        budget.enforceDailyBudget(RECIPIENT, OTHER_BIZ_TYPE, null);

        assertThatThrownBy(() -> budget.enforceDailyBudget(RECIPIENT, BIZ_TYPE, null))
                .isInstanceOf(TooManyRequestsException.class)
                .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);

        assertThat(
                        redisTemplate
                                .opsForValue()
                                .get(MailBudgetService.recipientKey(RECIPIENT, BIZ_TYPE)))
                .isEqualTo("1");
        assertThat(
                        redisTemplate
                                .opsForValue()
                                .get(MailBudgetService.recipientKey(RECIPIENT, OTHER_BIZ_TYPE)))
                .isEqualTo("1");
    }

    @Test
    @DisplayName("rejects the whole installation when the global budget is exhausted")
    void shouldRejectRecipients_whenGlobalBudgetIsReached() {
        MailBudgetService budget = service(2, 100, 100);

        budget.enforceDailyBudget(RECIPIENT, BIZ_TYPE, null);
        budget.enforceDailyBudget(OTHER_RECIPIENT, BIZ_TYPE, null);

        assertThatThrownBy(() -> budget.enforceDailyBudget("budget-c@test.example", BIZ_TYPE, null))
                .isInstanceOf(TooManyRequestsException.class)
                .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);

        assertThat(redisTemplate.opsForValue().get(MailBudgetService.GLOBAL_KEY)).isEqualTo("2");
        assertThat(
                        redisTemplate
                                .opsForValue()
                                .get(
                                        MailBudgetService.recipientKey(
                                                "budget-c@test.example", BIZ_TYPE)))
                .isNull();
    }

    @Test
    @DisplayName("rejects a client IP over its own ceiling without spending the recipient's")
    void shouldRejectClientIp_whenPerClientIpLimitIsReached() {
        MailBudgetService budget = service(100, 100, 1);

        budget.enforceDailyBudget(RECIPIENT, BIZ_TYPE, CLIENT_IP);

        assertThatThrownBy(() -> budget.enforceDailyBudget(OTHER_RECIPIENT, BIZ_TYPE, CLIENT_IP))
                .isInstanceOf(TooManyRequestsException.class)
                .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);

        assertThat(redisTemplate.opsForValue().get(MailBudgetService.GLOBAL_KEY)).isEqualTo("1");
        assertThat(redisTemplate.opsForValue().get(MailBudgetService.clientIpKey(CLIENT_IP)))
                .isEqualTo("1");
        assertThat(
                        redisTemplate
                                .opsForValue()
                                .get(MailBudgetService.recipientKey(OTHER_RECIPIENT, BIZ_TYPE)))
                .isNull();
    }

    @Test
    @DisplayName("two IPv6 addresses in one /64 share one ceiling")
    void shouldShareClientIpBudget_whenTwoIpv6AddressesShareASlash64() {
        MailBudgetService budget = service(100, 100, 1);

        budget.enforceDailyBudget(RECIPIENT, BIZ_TYPE, "2001:db8:1:2::1");

        assertThatThrownBy(
                        () ->
                                budget.enforceDailyBudget(
                                        OTHER_RECIPIENT, BIZ_TYPE, "2001:db8:1:2:abcd::99"))
                .isInstanceOf(TooManyRequestsException.class)
                .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);

        assertThat(
                        redisTemplate
                                .opsForValue()
                                .get(MailBudgetService.clientIpKey("2001:db8:1:2::1")))
                .isEqualTo("1");
        assertThat(
                        redisTemplate
                                .opsForValue()
                                .get(MailBudgetService.clientIpKey("2001:db8:1:3::1")))
                .isNull();

        budget.enforceDailyBudget(RECIPIENT, OTHER_BIZ_TYPE, "2001:db8:1:3::1");
    }

    @Test
    @DisplayName("two client IPs do not share one ceiling")
    void shouldIsolateClientIps_whenPerClientIpLimitIsReached() {
        MailBudgetService budget = service(100, 100, 1);

        budget.enforceDailyBudget(RECIPIENT, BIZ_TYPE, CLIENT_IP);
        budget.enforceDailyBudget(OTHER_RECIPIENT, BIZ_TYPE, OTHER_CLIENT_IP);

        assertThatThrownBy(() -> budget.enforceDailyBudget(RECIPIENT, OTHER_BIZ_TYPE, CLIENT_IP))
                .isInstanceOf(TooManyRequestsException.class)
                .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);

        assertThat(redisTemplate.opsForValue().get(MailBudgetService.clientIpKey(CLIENT_IP)))
                .isEqualTo("1");
        assertThat(redisTemplate.opsForValue().get(MailBudgetService.clientIpKey(OTHER_CLIENT_IP)))
                .isEqualTo("1");
        assertThat(redisTemplate.opsForValue().get(MailBudgetService.GLOBAL_KEY)).isEqualTo("2");
    }

    @Test
    @DisplayName("a call without a client IP is checked against the other counters only")
    void shouldSkipClientIpCounter_whenTheClientIpIsMissingOrBlank() {
        MailBudgetService budget = service(100, 100, 1);

        budget.enforceDailyBudget(RECIPIENT, BIZ_TYPE, null);
        budget.enforceDailyBudget(OTHER_RECIPIENT, BIZ_TYPE, null);
        budget.enforceDailyBudget(RECIPIENT, OTHER_BIZ_TYPE, "   ");
        budget.enforceDailyBudget(OTHER_RECIPIENT, OTHER_BIZ_TYPE, "");

        assertThat(redisTemplate.opsForValue().get(MailBudgetService.GLOBAL_KEY)).isEqualTo("4");
        assertThat(redisTemplate.keys(MailBudgetService.CLIENT_IP_KEY_PREFIX + "*")).isEmpty();
    }

    @Test
    @DisplayName("a rejected request never consumes budget")
    void shouldNotConsumeBudget_whenTheRequestIsRejected() {
        MailBudgetService budget = service(1, 1, 1);

        budget.enforceDailyBudget(RECIPIENT, BIZ_TYPE, CLIENT_IP);

        for (int attempt = 0; attempt < 3; attempt++) {
            assertThatThrownBy(() -> budget.enforceDailyBudget(RECIPIENT, BIZ_TYPE, CLIENT_IP))
                    .isInstanceOf(TooManyRequestsException.class)
                    .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);
        }

        assertThat(redisTemplate.opsForValue().get(MailBudgetService.GLOBAL_KEY)).isEqualTo("1");
        assertThat(
                        redisTemplate
                                .opsForValue()
                                .get(MailBudgetService.recipientKey(RECIPIENT, BIZ_TYPE)))
                .isEqualTo("1");
        assertThat(redisTemplate.opsForValue().get(MailBudgetService.clientIpKey(CLIENT_IP)))
                .isEqualTo("1");
    }

    @Test
    @DisplayName("every counter expires at the next UTC midnight")
    void shouldExpireCounters_atNextUtcMidnight() {
        MailBudgetService budget = service(100, 100, 100);

        budget.enforceDailyBudget(RECIPIENT, BIZ_TYPE, CLIENT_IP);

        Long globalTtl = redisTemplate.getExpire(MailBudgetService.GLOBAL_KEY);
        Long recipientTtl =
                redisTemplate.getExpire(MailBudgetService.recipientKey(RECIPIENT, BIZ_TYPE));
        Long clientIpTtl = redisTemplate.getExpire(MailBudgetService.clientIpKey(CLIENT_IP));

        assertThat(globalTtl).isPositive().isLessThanOrEqualTo(Duration.ofDays(1).toSeconds());
        assertThat(recipientTtl).isPositive().isLessThanOrEqualTo(Duration.ofDays(1).toSeconds());
        assertThat(clientIpTtl).isPositive().isLessThanOrEqualTo(Duration.ofDays(1).toSeconds());
    }
}
