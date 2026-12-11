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
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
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
