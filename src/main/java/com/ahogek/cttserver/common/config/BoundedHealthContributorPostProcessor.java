package com.ahogek.cttserver.common.config;

import org.springframework.beans.BeansException;
import org.springframework.beans.factory.config.BeanPostProcessor;
import org.springframework.boot.health.contributor.HealthIndicator;

import java.time.Duration;
import java.util.Locale;
import java.util.Set;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Applies the readiness budget to the database and Redis health contributors.
 *
 * <p>Wrapping the beans instead of rebuilding them keeps Boot's own contributor construction —
 * including its validation query and connection factory selection — intact. The wrapper is applied
 * after initialization, so the health contributor registry sees the bounded instance under the same
 * {@code db} and {@code redis} names.
 *
 * @author AhogeK [ahogek@gmail.com]
 * @since 2026-12-11
 */
final class BoundedHealthContributorPostProcessor implements BeanPostProcessor, AutoCloseable {

    /** Two bounded checks (db then redis) stay inside the 4-second readiness client timeout. */
    static final Duration TIMEOUT = Duration.ofSeconds(1);

    private static final Set<String> BEAN_NAMES =
            Set.of(
                    "dbHealthIndicator",
                    "dbHealthContributor",
                    "redisHealthIndicator",
                    "redisHealthContributor");

    private final ThreadPoolExecutor executor;

    BoundedHealthContributorPostProcessor() {
        AtomicInteger sequence = new AtomicInteger();
        // A bounded queue keeps a stuck dependency from accumulating cancelled checks.
        // Extra work is rejected and reported as DOWN rather than queued without limit.
        this.executor =
                new ThreadPoolExecutor(
                        2,
                        2,
                        0L,
                        TimeUnit.MILLISECONDS,
                        new ArrayBlockingQueue<>(4),
                        runnable -> {
                            Thread thread =
                                    new Thread(
                                            runnable,
                                            "readiness-health-" + sequence.incrementAndGet());
                            thread.setDaemon(true);
                            return thread;
                        },
                        new ThreadPoolExecutor.AbortPolicy());
    }

    @Override
    public Object postProcessAfterInitialization(Object bean, String beanName)
            throws BeansException {
        if (!BEAN_NAMES.contains(beanName)
                || !(bean instanceof HealthIndicator indicator)
                || bean instanceof BoundedHealthIndicator) {
            return bean;
        }
        return new BoundedHealthIndicator(
                contributorName(beanName), indicator, TIMEOUT, this.executor);
    }

    private static String contributorName(String beanName) {
        String lower = beanName.toLowerCase(Locale.ROOT);
        if (lower.endsWith("healthindicator")) {
            return beanName.substring(0, beanName.length() - "HealthIndicator".length());
        }
        return beanName.substring(0, beanName.length() - "HealthContributor".length());
    }

    @Override
    public void close() {
        this.executor.shutdownNow();
    }
}
