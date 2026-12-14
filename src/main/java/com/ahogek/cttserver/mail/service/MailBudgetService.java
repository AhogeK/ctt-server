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

import java.net.InetAddress;
import java.net.UnknownHostException;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneOffset;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;
import java.util.Objects;

/**
 * Daily sending budget backed by atomic Redis counters.
 *
 * <p>The counters reset at the next UTC midnight: every key expires after the number of seconds
 * between {@link Clock#instant()} and that boundary, so a deployment in any timezone shares one
 * budget day. The Lua script checks every counter before incrementing any, which makes a rejected
 * request unable to consume budget — otherwise a caller hammering an exhausted budget would keep
 * the counter pinned forever.
 *
 * <p>The recipient counter is scoped by business type as well as by address. Without the type in
 * the key, a passkey-notice flood to one address would exhaust that same address's password-reset
 * and verification allowance for the day, which is a denial of recovery for the account's owner.
 *
 * <p>Recipients and client IP addresses are hashed with SHA-256 before entering a Redis key, so the
 * raw values do not appear verbatim in the Redis keyspace or in a {@code MONITOR} trace. That is
 * pseudonymisation, not a confidentiality boundary: an attacker who can read the Redis keyspace can
 * hash candidate addresses offline. IPv6 client addresses are reduced to their /64 prefix first, so
 * one host cannot multiply its allowance by rotating the low 64 bits.
 *
 * @author AhogeK
 * @since 2026-12-14
 */
@Component
public class MailBudgetService {

    static final String GLOBAL_KEY = "mail_budget:global";
    static final String RECIPIENT_KEY_PREFIX = "mail_budget:recipient:";
    static final String CLIENT_IP_KEY_PREFIX = "mail_budget:client_ip:";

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

        // Lua script for an atomic daily budget over up to three dimensions.
        // KEYS[1] = global counter, KEYS[2] = recipient counter,
        // KEYS[3] = client IP counter (absent when the caller has no request context)
        // ARGV[1] = global limit, ARGV[2] = recipient limit, ARGV[3] = client IP limit,
        // ARGV[4] = TTL to UTC midnight
        // Returns: {1, 0} when permitted, {0, 1} when the global budget is exhausted,
        // {0, 2} when the recipient budget is exhausted, {0, 3} when the client IP budget is
        // exhausted. Every counter is checked before any is incremented.
        String lua =
                """
                local globalCount = tonumber(redis.call('GET', KEYS[1]) or '0')
                if globalCount >= tonumber(ARGV[1]) then
                    return {0, 1}
                end
                local recipientCount = tonumber(redis.call('GET', KEYS[2]) or '0')
                if recipientCount >= tonumber(ARGV[2]) then
                    return {0, 2}
                end
                if KEYS[3] then
                    local clientCount = tonumber(redis.call('GET', KEYS[3]) or '0')
                    if clientCount >= tonumber(ARGV[3]) then
                        return {0, 3}
                    end
                end
                local newGlobal = redis.call('INCR', KEYS[1])
                if newGlobal == 1 then
                    redis.call('EXPIRE', KEYS[1], tonumber(ARGV[4]))
                end
                local newRecipient = redis.call('INCR', KEYS[2])
                if newRecipient == 1 then
                    redis.call('EXPIRE', KEYS[2], tonumber(ARGV[4]))
                end
                if KEYS[3] then
                    local newClient = redis.call('INCR', KEYS[3])
                    if newClient == 1 then
                        redis.call('EXPIRE', KEYS[3], tonumber(ARGV[4]))
                    end
                end
                return {1, 0}
                """;

        this.budgetScript = new DefaultRedisScript<>(lua, List.class);
    }

    /**
     * Reserves one send from the global, per-recipient and per-client-IP budgets.
     *
     * <p>The reservation is atomic and only happens when every applicable counter is below its
     * limit. A rejected call leaves all counters untouched, so retrying an exhausted budget cannot
     * deepen the exhaustion.
     *
     * @param recipient target email address; it is normalized and hashed before use as a key
     * @param bizType business category; part of the recipient key so one category cannot spend
     *     another category's allowance for the same address
     * @param clientIp trusted client IP from the request context, or {@code null}/blank outside a
     *     request; when absent only the global and recipient counters apply
     * @throws TooManyRequestsException with {@link ErrorCode#RATE_LIMIT_002} when any budget is
     *     exhausted; the exception carries the next UTC midnight as {@code retryAfter}
     */
    public void enforceDailyBudget(String recipient, String bizType, String clientIp) {
        Objects.requireNonNull(recipient, "recipient");
        Objects.requireNonNull(bizType, "bizType");
        long ttlSeconds = secondsUntilNextUtcMidnight();

        List<String> keys = budgetKeys(recipient, bizType, clientIp);

        @SuppressWarnings("unchecked")
        List<Long> result =
                (List<Long>)
                        redisTemplate.execute(
                                budgetScript,
                                keys,
                                String.valueOf(properties.globalDaily()),
                                String.valueOf(properties.perRecipientDaily()),
                                String.valueOf(properties.perClientIpDaily()),
                                String.valueOf(ttlSeconds));

        if (result == null || result.isEmpty()) {
            reject(MailBudgetScope.GLOBAL, recipient, clientIp);
            return;
        }
        if (result.getFirst() == 1L) {
            return;
        }

        long reason = result.size() > 1 ? result.get(1) : 1L;
        MailBudgetScope scope =
                switch ((int) reason) {
                    case 2 -> MailBudgetScope.RECIPIENT;
                    case 3 -> MailBudgetScope.CLIENT_IP;
                    default -> MailBudgetScope.GLOBAL;
                };
        reject(scope, recipient, clientIp);
    }

    private static List<String> budgetKeys(String recipient, String bizType, String clientIp) {
        if (clientIp == null || clientIp.isBlank()) {
            return List.of(GLOBAL_KEY, recipientKey(recipient, bizType));
        }
        return List.of(GLOBAL_KEY, recipientKey(recipient, bizType), clientIpKey(clientIp));
    }

    /**
     * Returns the instant when every daily counter expires.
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

    /**
     * Builds the type-scoped recipient counter key.
     *
     * <p>The business type is hashed together with the normalized address, so the raw address never
     * reaches the keyspace while each mail category gets its own daily allowance.
     *
     * @param recipient target email address
     * @param bizType business category
     * @return the recipient counter key
     */
    static String recipientKey(String recipient, String bizType) {
        String normalized = recipient.trim().toLowerCase(Locale.ROOT);
        return RECIPIENT_KEY_PREFIX + TokenUtils.hashToken(bizType + "\n" + normalized);
    }

    /**
     * Builds the client IP counter key.
     *
     * @param clientIp client address
     * @return the client IP counter key, hashed so the address does not reach the keyspace verbatim
     */
    static String clientIpKey(String clientIp) {
        return CLIENT_IP_KEY_PREFIX + TokenUtils.hashToken(normalizeClientIp(clientIp));
    }

    /**
     * Normalizes a client address to the unit one caller's budget is counted against.
     *
     * <p>An IPv6 address is reduced to its /64 prefix — the smallest block a single subscriber is
     * normally delegated — by zeroing the last 64 bits, so a host that rotates its interface
     * identifier cannot multiply its daily allowance. Addresses stay textual after that, which also
     * collapses the many valid spellings of one address to one key. IPv4 literals (including the
     * IPv4-mapped IPv6 form) are kept as their dotted-quad text, and input that is not an IP
     * literal is left as a trimmed, lower-cased string.
     *
     * @param clientIp client address
     * @return the normalized address text used as hash input
     */
    static String normalizeClientIp(String clientIp) {
        String trimmed = clientIp.trim().toLowerCase(Locale.ROOT);
        if (!trimmed.contains(":")) {
            return trimmed;
        }
        try {
            byte[] address = InetAddress.getByName(trimmed).getAddress();
            if (address.length == 4) {
                return InetAddress.getByAddress(address).getHostAddress();
            }
            Arrays.fill(address, 8, address.length, (byte) 0);
            return InetAddress.getByAddress(address).getHostAddress();
        } catch (UnknownHostException notAnIpLiteral) {
            return trimmed;
        }
    }

    private void reject(MailBudgetScope scope, String recipient, String clientIp) {
        metrics.recordMailBudgetRejection(scope);
        if (scope == MailBudgetScope.CLIENT_IP) {
            log.warn(
                    "Daily mail budget exhausted [scope={}] for {} (client {})",
                    scope,
                    DesensitizeUtils.maskEmail(recipient),
                    DesensitizeUtils.maskIp(clientIp));
        } else {
            log.warn(
                    "Daily mail budget exhausted [scope={}] for {}",
                    scope,
                    DesensitizeUtils.maskEmail(recipient));
        }
        throw new TooManyRequestsException(ErrorCode.RATE_LIMIT_002, null, nextUtcMidnight());
    }
}
