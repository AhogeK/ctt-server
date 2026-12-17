package com.ahogek.cttserver.stats.service;

import org.aspectj.lang.ProceedingJoinPoint;
import org.aspectj.lang.annotation.Around;
import org.aspectj.lang.annotation.Aspect;
import org.springframework.core.Ordered;
import org.springframework.core.annotation.Order;
import org.springframework.stereotype.Component;

import java.util.Arrays;
import java.util.UUID;

/**
 * Applies {@link StatsCached} to statistics service reads.
 *
 * <p>The aspect derives the cache key from the invoked method and all of its arguments, with the
 * user id taken from the first parameter (every statistics read starts with it). Single-flight
 * behavior lives in {@link StatsResponseCache} so a dashboard fan-out cannot run the same
 * computation more than once.
 */
@Aspect
@Component
@Order(Ordered.HIGHEST_PRECEDENCE + 10)
public class StatsCacheAspect {

    private final StatsResponseCache cache;

    public StatsCacheAspect(StatsResponseCache cache) {
        this.cache = cache;
    }

    @Around("@annotation(com.ahogek.cttserver.stats.service.StatsCached)")
    public Object around(ProceedingJoinPoint joinPoint) throws Throwable {
        Object[] args = joinPoint.getArgs();
        if (args.length == 0 || !(args[0] instanceof UUID userId)) {
            return joinPoint.proceed();
        }
        String key = joinPoint.getSignature().toLongString() + ":" + Arrays.deepToString(args);
        return cache.get(userId, key, joinPoint::proceed);
    }
}
