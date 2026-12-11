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
 * database makes {@code getConnection} wait for Hikari's connection timeout (30s under the
 * local/staging profile, 20s in production); a stopped Redis makes {@code INFO} wait for Lettuce's
 * command timeout (60s under the local/staging profile, 2s in production). The database waits and
 * the local/staging Redis wait exceed the readiness probe's 4-second client timeout, so without a
 * bound the probe records no response at all instead of seeing the {@code OUT_OF_SERVICE} it needs
 * to stop routing traffic. The 1-second wrapper bounds Redis in production as well, where its
 * client timeout is already 2s.
 *
 * <p>The bound applies to the {@code db} and {@code redis} contributors wherever they are
 * evaluated, including the primary health endpoint. Liveness does not include either contributor,
 * so it stays independent. The application's connection pool and Redis client timeouts stay as
 * configured.
 *
 * <p>Failure details follow the {@link HealthIndicator} contract: exception text is included only
 * when {@code includeDetails} is true, so a details-free response never serializes it.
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
            return failure(ex, includeDetails);
        }
        try {
            Health health = check.get(this.timeout.toMillis(), TimeUnit.MILLISECONDS);
            if (health == null || includeDetails) {
                return health;
            }
            return Health.status(health.getStatus()).build();
        } catch (TimeoutException ex) {
            check.cancel(true);
            return timeoutFailure(includeDetails);
        } catch (ExecutionException ex) {
            Throwable cause = (ex.getCause() != null) ? ex.getCause() : ex;
            return failure(cause, includeDetails);
        } catch (InterruptedException ex) {
            check.cancel(true);
            Thread.currentThread().interrupt();
            return failure(ex, includeDetails);
        }
    }

    private Health timeoutFailure(boolean includeDetails) {
        if (!includeDetails) {
            return Health.down().build();
        }
        return Health.down(
                        new TimeoutException(
                                this.name
                                        + " health check did not answer within "
                                        + this.timeout.toMillis()
                                        + "ms"))
                .build();
    }

    private static Health failure(Throwable failure, boolean includeDetails) {
        return includeDetails ? Health.down(failure).build() : Health.down().build();
    }

    @Override
    public @Nullable Health health() {
        return health(true);
    }
}
