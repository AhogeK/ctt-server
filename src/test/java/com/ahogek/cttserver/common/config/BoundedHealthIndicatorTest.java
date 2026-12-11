package com.ahogek.cttserver.common.config;

import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.boot.data.redis.health.DataRedisHealthIndicator;
import org.springframework.boot.health.contributor.Health;
import org.springframework.boot.health.contributor.HealthIndicator;
import org.springframework.boot.health.contributor.Status;
import org.springframework.boot.jdbc.health.DataSourceHealthIndicator;
import org.springframework.data.redis.connection.RedisConnection;
import org.springframework.data.redis.connection.RedisConnectionFactory;
import org.springframework.data.redis.connection.RedisServerCommands;

import java.sql.SQLException;
import java.time.Duration;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

import javax.sql.DataSource;

import static org.assertj.core.api.Assertions.assertThat;
import static org.awaitility.Awaitility.await;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.when;

/**
 * Proves that a dependency check which hangs cannot hold a readiness request until the dependency's
 * own client timeout expires.
 *
 * @author AhogeK [ahogek@gmail.com]
 * @since 2026-12-11
 */
class BoundedHealthIndicatorTest {

    private static final Duration TIMEOUT = Duration.ofMillis(200);

    private ExecutorService executor;

    @BeforeEach
    void startWorkers() {
        this.executor = Executors.newFixedThreadPool(2);
    }

    @AfterEach
    void stopWorkers() {
        this.executor.shutdownNow();
    }

    @Test
    @DisplayName("Should keep the delegate health when it answers in time")
    void shouldKeepDelegateHealth_whenItAnswersInTime() {
        HealthIndicator fast = () -> Health.up().withDetail("database", "PostgreSQL").build();

        Health health = new BoundedHealthIndicator("db", fast, TIMEOUT, this.executor).health(true);

        assertThat(health.getStatus()).isEqualTo(Status.UP);
        assertThat(health.getDetails()).containsEntry("database", "PostgreSQL");
    }

    @Test
    @DisplayName("Should return DOWN within the budget and interrupt a hanging check")
    void shouldReturnDownWithinBudget_whenTheCheckHangs() {
        AtomicBoolean interrupted = new AtomicBoolean();
        HealthIndicator hanging =
                () -> {
                    try {
                        Thread.sleep(Duration.ofSeconds(10));
                    } catch (InterruptedException ex) {
                        interrupted.set(true);
                        Thread.currentThread().interrupt();
                    }
                    return Health.up().build();
                };

        long start = System.nanoTime();
        Health health =
                new BoundedHealthIndicator("db", hanging, TIMEOUT, this.executor).health(true);
        Duration elapsed = Duration.ofNanos(System.nanoTime() - start);

        assertThat(health.getStatus()).isEqualTo(Status.DOWN);
        assertThat(health.getDetails().get("error"))
                .asString()
                .contains("db health check did not answer within 200ms");
        assertThat(elapsed).isLessThan(Duration.ofSeconds(1));
        await().atMost(Duration.ofSeconds(2)).until(interrupted::get);
    }

    @Test
    @DisplayName("Should omit delegate details when details are excluded")
    void shouldOmitDelegateDetails_whenDetailsAreExcluded() {
        HealthIndicator fast = () -> Health.up().withDetail("database", "PostgreSQL").build();
        BoundedHealthIndicator indicator =
                new BoundedHealthIndicator("db", fast, TIMEOUT, this.executor);

        Health withDetails = indicator.health(true);
        Health withoutDetails = indicator.health(false);

        assertThat(withDetails.getDetails()).containsEntry("database", "PostgreSQL");
        assertThat(withoutDetails.getStatus()).isEqualTo(Status.UP);
        assertThat(withoutDetails.getDetails()).isEmpty();
    }

    @Test
    @DisplayName("Should omit timeout exception text when details are excluded")
    void shouldOmitTimeoutDetails_whenDetailsAreExcluded() {
        HealthIndicator hanging =
                () -> {
                    try {
                        Thread.sleep(Duration.ofSeconds(10));
                    } catch (InterruptedException ex) {
                        Thread.currentThread().interrupt();
                    }
                    return Health.up().build();
                };
        BoundedHealthIndicator indicator =
                new BoundedHealthIndicator("db", hanging, TIMEOUT, this.executor);

        Health withDetails = indicator.health(true);
        Health withoutDetails = indicator.health(false);

        assertThat(withDetails.getStatus()).isEqualTo(Status.DOWN);
        assertThat(withDetails.getDetails().get("error"))
                .asString()
                .contains("db health check did not answer within 200ms");
        assertThat(withoutDetails.getStatus()).isEqualTo(Status.DOWN);
        assertThat(withoutDetails.getDetails()).isEmpty();
    }

    @Test
    @DisplayName("Should omit execution exception text when details are excluded")
    void shouldOmitExecutionFailureDetails_whenDetailsAreExcluded() {
        HealthIndicator broken =
                () -> {
                    throw new IllegalStateException("secret failure detail");
                };
        BoundedHealthIndicator indicator =
                new BoundedHealthIndicator("db", broken, TIMEOUT, this.executor);

        Health withDetails = indicator.health(true);
        Health withoutDetails = indicator.health(false);

        assertThat(withDetails.getStatus()).isEqualTo(Status.DOWN);
        assertThat(withDetails.getDetails().get("error"))
                .asString()
                .contains("secret failure detail");
        assertThat(withoutDetails.getStatus()).isEqualTo(Status.DOWN);
        assertThat(withoutDetails.getDetails()).isEmpty();
        assertThat(withoutDetails.toString()).doesNotContain("secret failure detail");
    }

    @Test
    @DisplayName("Should omit rejection text and return DOWN when the executor is saturated")
    void shouldOmitRejectionDetails_whenDetailsAreExcluded() throws InterruptedException {
        ThreadPoolExecutor saturated =
                new ThreadPoolExecutor(
                        1,
                        1,
                        0L,
                        TimeUnit.MILLISECONDS,
                        new ArrayBlockingQueue<>(1),
                        new ThreadPoolExecutor.AbortPolicy());
        CountDownLatch started = new CountDownLatch(1);
        CountDownLatch release = new CountDownLatch(1);
        try {
            saturated.submit(
                    () -> {
                        started.countDown();
                        release.await();
                        return null;
                    });
            assertThat(started.await(2, TimeUnit.SECONDS)).isTrue();
            saturated.submit(
                    () -> {
                        release.await();
                        return null;
                    });
            BoundedHealthIndicator indicator =
                    new BoundedHealthIndicator("db", () -> Health.up().build(), TIMEOUT, saturated);

            Health health = indicator.health(false);

            assertThat(health.getStatus()).isEqualTo(Status.DOWN);
            assertThat(health.getDetails()).isEmpty();
        } finally {
            release.countDown();
            saturated.shutdownNow();
        }
    }

    @Test
    @DisplayName(
            "Should complete both failing dependency checks inside the readiness client timeout")
    void shouldCompleteBothFailingDependencyChecks_withinReadinessClientTimeout() {
        Duration budget = BoundedHealthContributorPostProcessor.TIMEOUT;
        HealthIndicator hanging =
                () -> {
                    try {
                        Thread.sleep(Duration.ofSeconds(10));
                    } catch (InterruptedException ex) {
                        Thread.currentThread().interrupt();
                    }
                    return Health.up().build();
                };
        BoundedHealthIndicator db =
                new BoundedHealthIndicator("db", hanging, budget, this.executor);
        BoundedHealthIndicator redis =
                new BoundedHealthIndicator("redis", hanging, budget, this.executor);

        long start = System.nanoTime();
        Health dbHealth = db.health(true);
        Health redisHealth = redis.health(true);
        Duration elapsed = Duration.ofNanos(System.nanoTime() - start);

        assertThat(budget.multipliedBy(2)).isLessThan(Duration.ofSeconds(4));
        assertThat(dbHealth.getStatus()).isEqualTo(Status.DOWN);
        assertThat(redisHealth.getStatus()).isEqualTo(Status.DOWN);
        assertThat(elapsed).isLessThan(Duration.ofSeconds(4));
    }

    @Test
    @DisplayName(
            "Should bound the Boot database indicator when the pool never returns a connection")
    void shouldBoundDatabaseIndicator_whenThePoolNeverReturns() throws SQLException {
        DataSource dataSource = mock(DataSource.class);
        when(dataSource.getConnection())
                .thenAnswer(
                        invocation -> {
                            Thread.sleep(Duration.ofSeconds(10));
                            return null;
                        });
        HealthIndicator db = new DataSourceHealthIndicator(dataSource);

        long start = System.nanoTime();
        Health health = new BoundedHealthIndicator("db", db, TIMEOUT, this.executor).health(true);
        Duration elapsed = Duration.ofNanos(System.nanoTime() - start);

        assertThat(health.getStatus()).isEqualTo(Status.DOWN);
        assertThat(elapsed).isLessThan(Duration.ofSeconds(1));
    }

    @Test
    @DisplayName("Should bound the Boot Redis indicator when INFO never answers")
    void shouldBoundRedisIndicator_whenInfoNeverAnswers() {
        RedisConnectionFactory factory = mock(RedisConnectionFactory.class);
        RedisConnection connection = mock(RedisConnection.class);
        RedisServerCommands commands = mock(RedisServerCommands.class);
        when(factory.getConnection()).thenReturn(connection);
        when(connection.serverCommands()).thenReturn(commands);
        when(commands.info())
                .thenAnswer(
                        invocation -> {
                            Thread.sleep(Duration.ofSeconds(10));
                            return null;
                        });
        HealthIndicator redis = new DataRedisHealthIndicator(factory);

        long start = System.nanoTime();
        Health health =
                new BoundedHealthIndicator("redis", redis, TIMEOUT, this.executor).health(true);
        Duration elapsed = Duration.ofNanos(System.nanoTime() - start);

        assertThat(health.getStatus()).isEqualTo(Status.DOWN);
        assertThat(elapsed).isLessThan(Duration.ofSeconds(1));
    }
}
