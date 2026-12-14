package com.ahogek.cttserver.mail.service;

import com.ahogek.cttserver.common.config.properties.MailBudgetProperties;
import com.ahogek.cttserver.common.exception.ErrorCode;
import com.ahogek.cttserver.common.exception.TooManyRequestsException;
import com.ahogek.cttserver.common.metrics.BusinessMetrics;
import com.ahogek.cttserver.common.metrics.BusinessMetrics.MailBudgetScope;
import com.ahogek.cttserver.common.utils.DesensitizeUtils;
import com.ahogek.cttserver.common.utils.TokenUtils;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.data.redis.core.script.DefaultRedisScript;
import org.springframework.stereotype.Component;

import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneOffset;
import java.util.List;
import java.util.Locale;
import java.util.Objects;

/**
 * Daily sending budget backed by atomic Redis counters.
 *
 * <p>The counters reset at the next UTC midnight: both keys expire after the number of seconds
 * between {@link Clock#instant()} and that boundary, so a deployment in any timezone shares one
 * budget day. The Lua script checks both counters before incrementing either, which makes a
 * rejected request unable to consume budget — otherwise a caller hammering an exhausted budget
 * would keep the counter pinned forever.
 *
 * <p>Recipients are hashed with SHA-256 before entering a Redis key. The raw address therefore
 * never appears in the Redis keyspace, in a {@code MONITOR} trace or in a key dump.
 *
 * @author AhogeK
 * @since 2026-12-14
 */
@Component
public class MailBudgetService {

    static final String GLOBAL_KEY = "mail_budget:global";
    static final String RECIPIENT_KEY_PREFIX = "mail_budget:recipient:";

    private static final Logger log = LoggerFactory.getLogger(MailBudgetService.class);

    private final StringRedisTemplate redisTemplate;
    private final MailBudgetProperties properties;
    private final BusinessMetrics metrics;
    private final Clock clock;
    private final DefaultRedisScript<List> budgetScript;

    @Autowired
    public MailBudgetService(
            StringRedisTemplate redisTemplate,
            MailBudgetProperties properties,
            BusinessMetrics metrics) {
        this(redisTemplate, properties, metrics, Clock.systemUTC());
    }

    /**
     * Creates the service with an explicit clock.
     *
     * <p>Visible for testing the TTL calculation without sleeping until midnight.
     *
     * @param redisTemplate Redis client holding the counters
     * @param properties configured daily limits
     * @param metrics business metrics receiving rejections
     * @param clock source of the current instant
     */
    MailBudgetService(
            StringRedisTemplate redisTemplate,
            MailBudgetProperties properties,
            BusinessMetrics metrics,
            Clock clock) {
        this.redisTemplate = redisTemplate;
        this.properties = properties;
        this.metrics = metrics;
        this.clock = clock;

        // Lua script for an atomic two-dimension daily budget.
        // KEYS[1] = global counter, KEYS[2] = recipient counter
        // ARGV[1] = global limit, ARGV[2] = recipient limit, ARGV[3] = TTL to UTC midnight
        // Returns: {1, 0} when permitted, {0, 1} when the global budget is exhausted,
        // {0, 2} when the recipient budget is exhausted.
        String lua =
                """
                local globalCount = tonumber(redis.call('GET', KEYS[1]) or '0')
                local recipientCount = tonumber(redis.call('GET', KEYS[2]) or '0')
                if globalCount >= tonumber(ARGV[1]) then
                    return {0, 1}
                end
                if recipientCount >= tonumber(ARGV[2]) then
                    return {0, 2}
                end
                local newGlobal = redis.call('INCR', KEYS[1])
                if newGlobal == 1 then
                    redis.call('EXPIRE', KEYS[1], tonumber(ARGV[3]))
                end
                local newRecipient = redis.call('INCR', KEYS[2])
                if newRecipient == 1 then
                    redis.call('EXPIRE', KEYS[2], tonumber(ARGV[3]))
                end
                return {1, 0}
                """;

        this.budgetScript = new DefaultRedisScript<>(lua, List.class);
    }

    /**
     * Reserves one send from the global and per-recipient budgets.
     *
     * <p>The reservation is atomic and only happens when both counters are below their limits. A
     * rejected call leaves both counters untouched, so retrying an exhausted budget cannot deepen
     * the exhaustion.
     *
     * @param recipient target email address; it is normalized and hashed before use as a key
     * @throws TooManyRequestsException with {@link ErrorCode#RATE_LIMIT_002} when either budget is
     *     exhausted; the exception carries the next UTC midnight as {@code retryAfter}
     */
    public void enforceDailyBudget(String recipient) {
        Objects.requireNonNull(recipient, "recipient");
        long ttlSeconds = secondsUntilNextUtcMidnight();

        @SuppressWarnings("unchecked")
        List<Long> result =
                (List<Long>)
                        redisTemplate.execute(
                                budgetScript,
                                List.of(GLOBAL_KEY, recipientKey(recipient)),
                                String.valueOf(properties.globalDaily()),
                                String.valueOf(properties.perRecipientDaily()),
                                String.valueOf(ttlSeconds));

        if (result == null || result.isEmpty()) {
            reject(MailBudgetScope.GLOBAL, recipient);
            return;
        }
        if (result.getFirst() == 1L) {
            return;
        }

        MailBudgetScope scope =
                result.size() > 1 && result.get(1) == 2L
                        ? MailBudgetScope.RECIPIENT
                        : MailBudgetScope.GLOBAL;
        reject(scope, recipient);
    }

    /**
     * Returns the instant when both daily counters expire.
     *
     * @return the next UTC midnight
     */
    public Instant nextUtcMidnight() {
        return LocalDate.ofInstant(clock.instant(), ZoneOffset.UTC)
                .plusDays(1)
                .atStartOfDay(ZoneOffset.UTC)
                .toInstant();
    }

    private long secondsUntilNextUtcMidnight() {
        long seconds = Duration.between(clock.instant(), nextUtcMidnight()).toSeconds();
        return Math.max(1, seconds);
    }

    static String recipientKey(String recipient) {
        String normalized = recipient.trim().toLowerCase(Locale.ROOT);
        return RECIPIENT_KEY_PREFIX + TokenUtils.hashToken(normalized);
    }

    private void reject(MailBudgetScope scope, String recipient) {
        metrics.recordMailBudgetRejection(scope);
        log.warn(
                "Daily mail budget exhausted [scope={}] for {}",
                scope,
                DesensitizeUtils.maskEmail(recipient));
        throw new TooManyRequestsException(ErrorCode.RATE_LIMIT_002, null, nextUtcMidnight());
    }
}
