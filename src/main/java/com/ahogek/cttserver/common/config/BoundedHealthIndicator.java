package com.ahogek.cttserver.common.config;

import org.jspecify.annotations.Nullable;
import org.springframework.boot.health.contributor.Health;
import org.springframework.boot.health.contributor.HealthIndicator;
import org.springframework.util.Assert;

import java.time.Duration;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Future;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

/**
 * Runs a dependency health check on a worker and reports {@code DOWN} if it does not answer within
 * a bounded budget.
 *
 * <p>Boot's database and Redis indicators call straight through to their clients. A stopped
 * database makes {@code getConnection} wait for Hikari's connection timeout; a stopped Redis makes
 * {@code INFO} wait for Lettuce's command timeout. Both are longer than a probe's client timeout,
 * so the probe records no response at all instead of seeing the {@code OUT_OF_SERVICE} it needs to
 * stop routing traffic.
 *
 * <p>Only the readiness contribution is bounded. The application's connection pool and Redis
 * timeouts stay as configured, and liveness does not call this wrapper.
 *
 * @author AhogeK [ahogek@gmail.com]
 * @since 2026-12-11
 */
final class BoundedHealthIndicator implements HealthIndicator {

    private final String name;

    private final HealthIndicator delegate;

    private final Duration timeout;

    private final ExecutorService executor;

    BoundedHealthIndicator(
            String name, HealthIndicator delegate, Duration timeout, ExecutorService executor) {
        Assert.hasText(name, "'name' must not be empty");
        Assert.notNull(delegate, "'delegate' must not be null");
        Assert.isTrue(!timeout.isNegative() && !timeout.isZero(), "'timeout' must be positive");
        Assert.notNull(executor, "'executor' must not be null");
        this.name = name;
        this.delegate = delegate;
        this.timeout = timeout;
        this.executor = executor;
    }

    @Override
    public @Nullable Health health(boolean includeDetails) {
        Future<Health> check;
        try {
            check = this.executor.submit(() -> this.delegate.health(includeDetails));
        } catch (RejectedExecutionException ex) {
            // A saturated executor means a previous check is still stuck; never let that
            // turn into an unbounded wait on this request thread.
            return Health.down(ex).build();
        }
        try {
            return check.get(this.timeout.toMillis(), TimeUnit.MILLISECONDS);
        } catch (TimeoutException ex) {
            check.cancel(true);
            return Health.down(
                            new TimeoutException(
                                    this.name
                                            + " health check did not answer within "
                                            + this.timeout.toMillis()
                                            + "ms"))
                    .build();
        } catch (ExecutionException ex) {
            return Health.down(ex.getCause()).build();
        } catch (InterruptedException ex) {
            check.cancel(true);
            Thread.currentThread().interrupt();
            return Health.down(ex).build();
        }
    }

    @Override
    public @Nullable Health health() {
        return health(true);
    }
}
