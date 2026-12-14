package com.ahogek.cttserver.mail.service;

import com.ahogek.cttserver.common.config.properties.MailBudgetProperties;
import com.ahogek.cttserver.common.exception.ErrorCode;
import com.ahogek.cttserver.common.exception.TooManyRequestsException;
import com.ahogek.cttserver.common.metrics.BusinessMetrics;
import com.ahogek.cttserver.common.metrics.BusinessMetrics.MailBudgetScope;
import com.ahogek.cttserver.common.utils.TokenUtils;

import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.mockito.ArgumentCaptor;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.data.redis.core.script.RedisScript;

import java.time.Clock;
import java.time.Instant;
import java.time.ZoneOffset;
import java.util.List;

import io.micrometer.core.instrument.simple.SimpleMeterRegistry;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

class MailBudgetServiceTest {

    private static final Instant NOW = Instant.parse("2026-01-01T23:00:00Z");
    private static final String RECIPIENT = "user@example.com";

    private StringRedisTemplate redisTemplate;
    private SimpleMeterRegistry registry;
    private MailBudgetService service;

    @BeforeEach
    void setUp() {
        redisTemplate = mock(StringRedisTemplate.class);
        registry = new SimpleMeterRegistry();
        Clock clock = Clock.fixed(NOW, ZoneOffset.UTC);
        service =
                new MailBudgetService(
                        redisTemplate,
                        new MailBudgetProperties(100, 5),
                        new BusinessMetrics(registry),
                        clock);
    }

    @SuppressWarnings("unchecked")
    private void stubScriptResult(List<Long> result) {
        when(redisTemplate.execute(
                        any(RedisScript.class),
                        eq(List.of(MailBudgetService.GLOBAL_KEY, expectedRecipientKey())),
                        eq("100"),
                        eq("5"),
                        eq("3600")))
                .thenReturn(result);
    }

    private String expectedRecipientKey() {
        return MailBudgetService.RECIPIENT_KEY_PREFIX + TokenUtils.hashToken(RECIPIENT);
    }

    @Test
    @DisplayName("should reserve both budgets and hide the raw address in the Redis keys")
    @SuppressWarnings("unchecked")
    void shouldReserveBudget_andHashRecipient_whenUnderBothLimits() {
        stubScriptResult(List.of(1L, 0L));

        service.enforceDailyBudget(RECIPIENT);

        ArgumentCaptor<List<String>> keysCaptor = ArgumentCaptor.forClass(List.class);
        verify(redisTemplate)
                .execute(
                        any(RedisScript.class),
                        keysCaptor.capture(),
                        eq("100"),
                        eq("5"),
                        eq("3600"));

        List<String> keys = keysCaptor.getValue();
        assertThat(keys).containsExactly(MailBudgetService.GLOBAL_KEY, expectedRecipientKey());
        assertThat(keys.get(1)).doesNotContain(RECIPIENT);
        assertThat(keys.get(1)).matches("mail_budget:recipient:[0-9a-f]{64}");
        assertThat(budgetRejections()).isZero();
    }

    @Test
    @DisplayName("should normalize the recipient before hashing")
    void shouldNormalizeRecipient_whenBuildingTheKey() {
        assertThat(MailBudgetService.recipientKey("  User@Example.COM "))
                .isEqualTo(MailBudgetService.recipientKey(RECIPIENT));
    }

    @Test
    @DisplayName(
            "should reject with RATE_LIMIT_002 and GLOBAL scope when the global budget is full")
    void shouldRejectWithGlobalScope_whenGlobalBudgetIsExhausted() {
        stubScriptResult(List.of(0L, 1L));

        assertThatThrownBy(() -> service.enforceDailyBudget(RECIPIENT))
                .isInstanceOf(TooManyRequestsException.class)
                .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002)
                .satisfies(
                        ex ->
                                assertThat(((TooManyRequestsException) ex).retryAfter())
                                        .isEqualTo(Instant.parse("2026-01-02T00:00:00Z")));
        assertThat(budgetRejections(MailBudgetScope.GLOBAL)).isEqualTo(1.0);
    }

    @Test
    @DisplayName("should reject with RECIPIENT scope when only the recipient budget is full")
    void shouldRejectWithRecipientScope_whenRecipientBudgetIsExhausted() {
        stubScriptResult(List.of(0L, 2L));

        assertThatThrownBy(() -> service.enforceDailyBudget(RECIPIENT))
                .isInstanceOf(TooManyRequestsException.class)
                .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);
        assertThat(budgetRejections(MailBudgetScope.RECIPIENT)).isEqualTo(1.0);
    }

    @Test
    @DisplayName("should fail closed when Redis returns no decision")
    void shouldReject_whenRedisReturnsNoDecision() {
        stubScriptResult(null);

        assertThatThrownBy(() -> service.enforceDailyBudget(RECIPIENT))
                .isInstanceOf(TooManyRequestsException.class)
                .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);
        assertThat(budgetRejections(MailBudgetScope.GLOBAL)).isEqualTo(1.0);
    }

    @Test
    @DisplayName("should use at least one second of TTL at the UTC-midnight boundary")
    void shouldUseOneSecond_whenTheClockNearlyReachesMidnight() {
        Clock nearMidnight = Clock.fixed(Instant.parse("2026-01-01T23:59:59.500Z"), ZoneOffset.UTC);
        MailBudgetService nearMidnightService =
                new MailBudgetService(
                        redisTemplate,
                        new MailBudgetProperties(100, 5),
                        new BusinessMetrics(registry),
                        nearMidnight);

        @SuppressWarnings("unchecked")
        List<Long> result = List.of(1L, 0L);
        when(redisTemplate.execute(
                        any(RedisScript.class),
                        eq(List.of(MailBudgetService.GLOBAL_KEY, expectedRecipientKey())),
                        eq("100"),
                        eq("5"),
                        eq("1")))
                .thenReturn(result);

        nearMidnightService.enforceDailyBudget(RECIPIENT);

        verify(redisTemplate)
                .execute(
                        any(RedisScript.class),
                        eq(List.of(MailBudgetService.GLOBAL_KEY, expectedRecipientKey())),
                        eq("100"),
                        eq("5"),
                        eq("1"));
    }

    private double budgetRejections() {
        return registry.find(BusinessMetrics.MAIL_BUDGET_REJECTIONS).counter() == null
                ? 0.0
                : registry.get(BusinessMetrics.MAIL_BUDGET_REJECTIONS).counter().count();
    }

    private double budgetRejections(MailBudgetScope scope) {
        return registry.get(BusinessMetrics.MAIL_BUDGET_REJECTIONS)
                .tag(BusinessMetrics.TAG_TYPE, scope.name())
                .counter()
                .count();
    }
}
