package com.ahogek.cttserver.common.config.properties;

import jakarta.validation.constraints.Min;

import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.validation.annotation.Validated;

/**
 * Daily sending budget for transactional mail.
 *
 * <p>The budget bounds provider quota consumption independently of the per-recipient anti-abuse
 * rate limit: the rate limit stops one address from being bombed, while this budget stops the whole
 * installation from draining the provider quota.
 *
 * @param globalDaily maximum emails the installation may enqueue per UTC day
 * @param perRecipientDaily maximum emails any single recipient may receive per UTC day, per
 *     business type
 * @param perClientIpDaily maximum emails one client IP address may trigger per UTC day; requests
 *     outside a request context carry no client IP and are checked against the other two counters
 *     only
 * @author AhogeK
 * @since 2026-12-14
 */
@ConfigurationProperties(prefix = "ctt.mail.budget")
@Validated
public record MailBudgetProperties(
        @Min(1) int globalDaily, @Min(1) int perRecipientDaily, @Min(1) int perClientIpDaily) {}
