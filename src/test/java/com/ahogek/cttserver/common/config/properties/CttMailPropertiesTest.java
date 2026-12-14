package com.ahogek.cttserver.common.config.properties;

import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.boot.test.context.runner.ApplicationContextRunner;
import org.springframework.context.annotation.Configuration;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * Pins the startup guard that keeps every scheduled retry inside the Resend idempotency window.
 *
 * @author AhogeK
 * @since 2026-12-14
 */
@DisplayName("Mail configuration guards")
class CttMailPropertiesTest {

    @Configuration
    @EnableConfigurationProperties({CttMailProperties.class, MailBudgetProperties.class})
    static class PropertiesConfiguration {}

    private final ApplicationContextRunner runner =
            new ApplicationContextRunner()
                    .withUserConfiguration(PropertiesConfiguration.class)
                    .withPropertyValues(
                            "ctt.mail.from.address=test@localhost",
                            "ctt.mail.from.name=CTT Test",
                            "ctt.mail.outbox.poll-interval-ms=5000",
                            "ctt.mail.outbox.batch-size=50",
                            "ctt.mail.outbox.zombie-timeout-seconds=300",
                            "ctt.mail.outbox.zombie-interval-ms=120000",
                            "ctt.mail.retry.base-delay-seconds=10",
                            "ctt.mail.retry.multiplier=2.0",
                            "ctt.mail.retry.max-delay-seconds=3600",
                            "ctt.mail.retry.max-attempts=5",
                            "ctt.mail.retry.jitter-factor=0.1",
                            "ctt.mail.frontend.base-url=http://localhost:5173",
                            "ctt.mail.frontend.verify-email-path=/auth/verify-email",
                            "ctt.mail.frontend.reset-password-path=/auth/reset-password",
                            "ctt.mail.frontend.change-email-path=/auth/change-email",
                            "ctt.mail.budget.global-daily=1000",
                            "ctt.mail.budget.per-recipient-daily=20",
                            "ctt.mail.budget.per-client-ip-daily=20");

    @Test
    @DisplayName("binds the default retry schedule because four hours fit inside 24 hours")
    void shouldStart_whenRetryScheduleFitsTheIdempotencyWindow() {
        runner.run(
                context -> {
                    assertThat(context).hasNotFailed();
                    assertThat(context.getBean(MailBudgetProperties.class))
                            .isEqualTo(new MailBudgetProperties(1000, 20, 20));
                });
    }

    @Test
    @DisplayName("fails startup when (maxAttempts - 1) * maxDelaySeconds reaches 24 hours")
    void shouldFailStartup_whenRetryScheduleReachesTheIdempotencyWindow() {
        runner.withPropertyValues("ctt.mail.retry.max-delay-seconds=21600")
                .run(
                        context -> {
                            assertThat(context).hasFailed();
                            assertThat(context.getStartupFailure())
                                    .hasStackTraceContaining("max-attempts");
                        });
    }

    @Test
    @DisplayName("fails startup when the retry schedule exceeds 24 hours")
    void shouldFailStartup_whenRetryScheduleExceedsTheIdempotencyWindow() {
        runner.withPropertyValues(
                        "ctt.mail.retry.max-delay-seconds=36000", "ctt.mail.retry.max-attempts=7")
                .run(
                        context -> {
                            assertThat(context).hasFailed();
                            assertThat(context.getStartupFailure())
                                    .hasStackTraceContaining("max-attempts");
                        });
    }

    @Test
    @DisplayName("fails startup when jitter pushes the retry schedule past 24 hours")
    void shouldFailStartup_whenJitterPushesRetrySchedulePastTheIdempotencyWindow() {
        // 6 * 14 000 = 84 000 seconds fits inside 86 400 without jitter, but the worst-case
        // 10% upward jitter expands it to 92 400 seconds and leaves the idempotency key expired.
        runner.withPropertyValues(
                        "ctt.mail.retry.max-delay-seconds=14000",
                        "ctt.mail.retry.max-attempts=7",
                        "ctt.mail.retry.jitter-factor=0.1")
                .run(
                        context -> {
                            assertThat(context).hasFailed();
                            assertThat(context.getStartupFailure())
                                    .hasStackTraceContaining("jitter-factor");
                        });
    }

    @Test
    @DisplayName("rejects a non-positive daily budget")
    void shouldFailStartup_whenBudgetLimitIsNotPositive() {
        runner.withPropertyValues("ctt.mail.budget.global-daily=0")
                .run(
                        context -> {
                            assertThat(context).hasFailed();
                            assertThat(context.getStartupFailure())
                                    .hasStackTraceContaining("globalDaily");
                        });
    }
}
