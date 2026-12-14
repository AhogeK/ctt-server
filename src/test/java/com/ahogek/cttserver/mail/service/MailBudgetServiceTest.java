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
    private static final String BIZ_TYPE = "REGISTER_VERIFY";
    private static final String OTHER_BIZ_TYPE = "RESET_PASSWORD";
    private static final String CLIENT_IP = "203.0.113.7";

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
                        new MailBudgetProperties(100, 5, 4),
                        new BusinessMetrics(registry),
                        clock);
    }

    @SuppressWarnings("unchecked")
    private void stubScriptResult(List<Long> result, List<String> keys) {
        when(redisTemplate.execute(
                        any(RedisScript.class), eq(keys), eq("100"), eq("5"), eq("4"), eq("3600")))
                .thenReturn(result);
    }

    private String expectedRecipientKey() {
        return MailBudgetService.RECIPIENT_KEY_PREFIX
                + TokenUtils.hashToken(BIZ_TYPE + "\n" + RECIPIENT);
    }

    private String expectedClientIpKey() {
        return MailBudgetService.CLIENT_IP_KEY_PREFIX + TokenUtils.hashToken(CLIENT_IP);
    }

    @Test
    @DisplayName("should reserve every budget and hash both the address and the client IP")
    @SuppressWarnings("unchecked")
    void shouldReserveBudget_andHashRecipientAndClientIp_whenUnderEveryLimit() {
        List<String> keys =
                List.of(
                        MailBudgetService.GLOBAL_KEY,
                        expectedRecipientKey(),
                        expectedClientIpKey());
        stubScriptResult(List.of(1L, 0L), keys);

        service.enforceDailyBudget(RECIPIENT, BIZ_TYPE, CLIENT_IP);

        ArgumentCaptor<List<String>> keysCaptor = ArgumentCaptor.forClass(List.class);
        verify(redisTemplate)
                .execute(
                        any(RedisScript.class),
                        keysCaptor.capture(),
                        eq("100"),
                        eq("5"),
                        eq("4"),
                        eq("3600"));

        List<String> captured = keysCaptor.getValue();
        assertThat(captured).containsExactlyElementsOf(keys);
        assertThat(captured.get(1))
                .doesNotContain(RECIPIENT)
                .matches("mail_budget:recipient:[0-9a-f]{64}");
        assertThat(captured.get(2))
                .doesNotContain(CLIENT_IP)
                .matches("mail_budget:client_ip:[0-9a-f]{64}");
        assertThat(budgetRejections()).isZero();
    }

    @Test
    @DisplayName("should normalize the recipient before hashing")
    void shouldNormalizeRecipient_whenBuildingTheKey() {
        assertThat(MailBudgetService.recipientKey("  User@Example.COM ", BIZ_TYPE))
                .isEqualTo(MailBudgetService.recipientKey(RECIPIENT, BIZ_TYPE));
    }

    @Test
    @DisplayName("should give every business type its own recipient counter")
    void shouldSeparateRecipientCounters_whenTheBusinessTypeDiffers() {
        assertThat(MailBudgetService.recipientKey(RECIPIENT, BIZ_TYPE))
                .isNotEqualTo(MailBudgetService.recipientKey(RECIPIENT, OTHER_BIZ_TYPE));
    }

    @Test
    @DisplayName("should count two IPv6 addresses in one /64 as the same client")
    void shouldShareClientIpKey_whenTwoIpv6AddressesShareASlash64() {
        assertThat(MailBudgetService.clientIpKey("2001:db8:1:2::1"))
                .isEqualTo(MailBudgetService.clientIpKey("2001:db8:1:2:ffff:ffff:ffff:ffff"))
                .isEqualTo(MailBudgetService.clientIpKey("2001:0db8:0001:0002:8000::1"));
    }

    @Test
    @DisplayName("should keep different IPv6 /64 prefixes on different client counters")
    void shouldSeparateClientIpKeys_whenTheIpv6Slash64Differs() {
        assertThat(MailBudgetService.clientIpKey("2001:db8:1:2::1"))
                .isNotEqualTo(MailBudgetService.clientIpKey("2001:db8:1:3::1"))
                .isNotEqualTo(MailBudgetService.clientIpKey("2001:db8:2:2::1"));
    }

    @Test
    @DisplayName("should keep an IPv4 client key unchanged")
    void shouldKeepClientIpKey_whenTheClientIsIpv4() {
        assertThat(MailBudgetService.clientIpKey(" 203.0.113.7 "))
                .isEqualTo(MailBudgetService.clientIpKey(CLIENT_IP))
                .isEqualTo(MailBudgetService.clientIpKey("::ffff:203.0.113.7"));
    }

    @Test
    @DisplayName("should skip the client IP counter when no client IP is available")
    void shouldCheckOnlyGlobalAndRecipient_whenClientIpIsNull() {
        List<String> keys = List.of(MailBudgetService.GLOBAL_KEY, expectedRecipientKey());
        stubScriptResult(List.of(1L, 0L), keys);

        service.enforceDailyBudget(RECIPIENT, BIZ_TYPE, null);

        verify(redisTemplate)
                .execute(any(RedisScript.class), eq(keys), eq("100"), eq("5"), eq("4"), eq("3600"));
    }

    @Test
    @DisplayName("should skip the client IP counter when the client IP is blank")
    void shouldCheckOnlyGlobalAndRecipient_whenClientIpIsBlank() {
        List<String> keys = List.of(MailBudgetService.GLOBAL_KEY, expectedRecipientKey());
        stubScriptResult(List.of(1L, 0L), keys);

        service.enforceDailyBudget(RECIPIENT, BIZ_TYPE, "   ");

        verify(redisTemplate)
                .execute(any(RedisScript.class), eq(keys), eq("100"), eq("5"), eq("4"), eq("3600"));
    }

    @Test
    @DisplayName(
            "should reject with RATE_LIMIT_002 and GLOBAL scope when the global budget is full")
    void shouldRejectWithGlobalScope_whenGlobalBudgetIsExhausted() {
        stubScriptResult(
                List.of(0L, 1L),
                List.of(
                        MailBudgetService.GLOBAL_KEY,
                        expectedRecipientKey(),
                        expectedClientIpKey()));

        assertThatThrownBy(() -> service.enforceDailyBudget(RECIPIENT, BIZ_TYPE, CLIENT_IP))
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
        stubScriptResult(
                List.of(0L, 2L),
                List.of(
                        MailBudgetService.GLOBAL_KEY,
                        expectedRecipientKey(),
                        expectedClientIpKey()));

        assertThatThrownBy(() -> service.enforceDailyBudget(RECIPIENT, BIZ_TYPE, CLIENT_IP))
                .isInstanceOf(TooManyRequestsException.class)
                .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002);
        assertThat(budgetRejections(MailBudgetScope.RECIPIENT)).isEqualTo(1.0);
    }

    @Test
    @DisplayName("should reject with CLIENT_IP scope when only the client IP budget is full")
    void shouldRejectWithClientIpScope_whenClientIpBudgetIsExhausted() {
        stubScriptResult(
                List.of(0L, 3L),
                List.of(
                        MailBudgetService.GLOBAL_KEY,
                        expectedRecipientKey(),
                        expectedClientIpKey()));

        assertThatThrownBy(() -> service.enforceDailyBudget(RECIPIENT, BIZ_TYPE, CLIENT_IP))
                .isInstanceOf(TooManyRequestsException.class)
                .hasFieldOrPropertyWithValue("errorCode", ErrorCode.RATE_LIMIT_002)
                .satisfies(
                        ex ->
                                assertThat(((TooManyRequestsException) ex).retryAfter())
                                        .isEqualTo(Instant.parse("2026-01-02T00:00:00Z")));
        assertThat(budgetRejections(MailBudgetScope.CLIENT_IP)).isEqualTo(1.0);
    }

    @Test
    @DisplayName("should fail closed when Redis returns no decision")
    void shouldReject_whenRedisReturnsNoDecision() {
        stubScriptResult(
                null,
                List.of(
                        MailBudgetService.GLOBAL_KEY,
                        expectedRecipientKey(),
                        expectedClientIpKey()));

        assertThatThrownBy(() -> service.enforceDailyBudget(RECIPIENT, BIZ_TYPE, CLIENT_IP))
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
                        new MailBudgetProperties(100, 5, 4),
                        new BusinessMetrics(registry),
                        nearMidnight);

        List<String> keys = List.of(MailBudgetService.GLOBAL_KEY, expectedRecipientKey());
        @SuppressWarnings("unchecked")
        List<Long> result = List.of(1L, 0L);
        when(redisTemplate.execute(
                        any(RedisScript.class), eq(keys), eq("100"), eq("5"), eq("4"), eq("1")))
                .thenReturn(result);

        nearMidnightService.enforceDailyBudget(RECIPIENT, BIZ_TYPE, null);

        verify(redisTemplate)
                .execute(any(RedisScript.class), eq(keys), eq("100"), eq("5"), eq("4"), eq("1"));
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
