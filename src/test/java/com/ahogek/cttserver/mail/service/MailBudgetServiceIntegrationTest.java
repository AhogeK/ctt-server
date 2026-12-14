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
 * <p>The atomic script is the part a mock cannot prove: both counters must be checked before either
 * is incremented, so a rejected request leaves the budget untouched.
 *
 * @author AhogeK
 * @since 2026-12-14
 */
@BaseIntegrationTest
@DisplayName("Mail daily budget")
class MailBudgetServiceIntegrationTest {

    private static final String RECIPIENT = "budget-a@test.example";
    private static final String OTHER_RECIPIENT = "budget-b@test.example";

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

    private MailBudgetService service(int globalDaily, int perRecipientDaily) {
        return new MailBudgetService(
                redisTemplate, new MailBudgetProperties(globalDaily, perRecipientDaily), metrics);
    }

    @Test
    @DisplayName("enforces the recipient limit without spending the global budget")
    void shouldIsolateRecipients_whenPerRecipientLimitIsReached() {
        MailBudgetService budget = service(100, 1);

        budget.enforceDailyBudget(RECIPIENT);

        assertThatThrownBy(() -> budget.enforceDailyBudget(RECIPIENT))
                .isInstanceOf(TooManyRequestsException.class)
                .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);

        budget.enforceDailyBudget(OTHER_RECIPIENT);

        assertThat(redisTemplate.opsForValue().get(MailBudgetService.GLOBAL_KEY)).isEqualTo("2");
        assertThat(redisTemplate.opsForValue().get(MailBudgetService.recipientKey(RECIPIENT)))
                .isEqualTo("1");
    }

    @Test
    @DisplayName("rejects the whole installation when the global budget is exhausted")
    void shouldRejectRecipients_whenGlobalBudgetIsReached() {
        MailBudgetService budget = service(2, 100);

        budget.enforceDailyBudget(RECIPIENT);
        budget.enforceDailyBudget(OTHER_RECIPIENT);

        assertThatThrownBy(() -> budget.enforceDailyBudget("budget-c@test.example"))
                .isInstanceOf(TooManyRequestsException.class)
                .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);

        assertThat(redisTemplate.opsForValue().get(MailBudgetService.GLOBAL_KEY)).isEqualTo("2");
        assertThat(
                        redisTemplate
                                .opsForValue()
                                .get(MailBudgetService.recipientKey("budget-c@test.example")))
                .isNull();
    }

    @Test
    @DisplayName("a rejected request never consumes budget")
    void shouldNotConsumeBudget_whenTheRequestIsRejected() {
        MailBudgetService budget = service(1, 1);

        budget.enforceDailyBudget(RECIPIENT);

        for (int attempt = 0; attempt < 3; attempt++) {
            assertThatThrownBy(() -> budget.enforceDailyBudget(RECIPIENT))
                    .isInstanceOf(TooManyRequestsException.class)
                    .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);
        }

        assertThat(redisTemplate.opsForValue().get(MailBudgetService.GLOBAL_KEY)).isEqualTo("1");
        assertThat(redisTemplate.opsForValue().get(MailBudgetService.recipientKey(RECIPIENT)))
                .isEqualTo("1");
    }

    @Test
    @DisplayName("both counters expire at the next UTC midnight")
    void shouldExpireCounters_atNextUtcMidnight() {
        MailBudgetService budget = service(100, 100);

        budget.enforceDailyBudget(RECIPIENT);

        Long globalTtl = redisTemplate.getExpire(MailBudgetService.GLOBAL_KEY);
        Long recipientTtl = redisTemplate.getExpire(MailBudgetService.recipientKey(RECIPIENT));

        assertThat(globalTtl).isPositive().isLessThanOrEqualTo(Duration.ofDays(1).toSeconds());
        assertThat(recipientTtl).isPositive().isLessThanOrEqualTo(Duration.ofDays(1).toSeconds());
    }
}
