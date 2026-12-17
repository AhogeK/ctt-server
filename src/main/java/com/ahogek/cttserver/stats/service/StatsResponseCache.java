package com.ahogek.cttserver.stats.service;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Component;

import java.time.Duration;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutionException;

/**
 * Bounded in-memory cache for statistics responses.
 *
 * <p>Entries are keyed by user id plus the invoked method and its arguments; identical concurrent
 * requests share one computation instead of each loading and sorting the full history. Entries
 * expire after {@link #TTL} and are evicted immediately when the user pushes new sessions.
 */
@Component
public class StatsResponseCache {

    private static final Logger log = LoggerFactory.getLogger(StatsResponseCache.class);
    private static final Duration TTL = Duration.ofSeconds(30);
    private static final int MAX_ENTRIES = 256;

    private final ConcurrentHashMap<String, Entry> entries = new ConcurrentHashMap<>();
    private final ConcurrentHashMap<String, CompletableFuture<Object>> inFlight =
            new ConcurrentHashMap<>();

    /** Supplies a value that may throw checked or unchecked exceptions. */
    @FunctionalInterface
    public interface Loader<T> {
        T load() throws Throwable;
    }

    /**
     * Returns a cached value or computes it once for all concurrent callers of the same key.
     *
     * @param userId owning user, used for eviction
     * @param key method and argument key
     * @param loader computation to run on a cache miss
     * @return cached or freshly loaded value
     * @throws Throwable the loader failure when computation fails
     */
    @SuppressWarnings("unchecked")
    public <T> T get(UUID userId, String key, Loader<T> loader) throws Throwable {
        String fullKey = userId + ":" + key;
        long now = System.nanoTime();
        Entry cached = entries.get(fullKey);
        if (cached != null && cached.expiresAtNanos() > now) {
            return (T) cached.value();
        }
        if (cached != null) {
            entries.remove(fullKey, cached);
        }

        CompletableFuture<Object> mine = new CompletableFuture<>();
        CompletableFuture<Object> existing = inFlight.putIfAbsent(fullKey, mine);
        if (existing != null) {
            return await(existing);
        }
        try {
            cached = entries.get(fullKey);
            if (cached != null && cached.expiresAtNanos() > now) {
                mine.complete(cached.value());
                return (T) cached.value();
            }
            T value = loader.load();
            entries.put(fullKey, new Entry(value, System.nanoTime() + TTL.toNanos()));
            trim();
            mine.complete(value);
            return value;
        } catch (Throwable failure) {
            mine.completeExceptionally(failure);
            throw failure;
        } finally {
            inFlight.remove(fullKey, mine);
        }
    }

    /** Evicts all cached statistics for one user after a sync write. */
    public void evict(UUID userId) {
        String prefix = userId + ":";
        entries.keySet().removeIf(key -> key.startsWith(prefix));
        log.debug("Evicted statistics cache entries for user {}", userId);
    }

    private void trim() {
        if (entries.size() <= MAX_ENTRIES) {
            return;
        }
        long now = System.nanoTime();
        entries.entrySet().removeIf(entry -> entry.getValue().expiresAtNanos() <= now);
        if (entries.size() > MAX_ENTRIES) {
            entries.clear();
        }
    }

    @SuppressWarnings("unchecked")
    private <T> T await(CompletableFuture<Object> future) throws Throwable {
        try {
            return (T) future.get();
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw e;
        } catch (ExecutionException e) {
            throw e.getCause();
        }
    }

    private record Entry(Object value, long expiresAtNanos) {}
}
