package com.ahogek.cttserver.stats.service;

import java.lang.annotation.ElementType;
import java.lang.annotation.Retention;
import java.lang.annotation.RetentionPolicy;
import java.lang.annotation.Target;

/**
 * Marks a statistics read method whose result can be served from the short-lived per-user cache.
 *
 * <p>The statistics dashboard requests many dimensions for the same user at once. Computing each
 * dimension from the full session history on every request is CPU-heavy for large histories, so
 * responses are cached with single-flight semantics and evicted whenever the user pushes changes.
 */
@Target(ElementType.METHOD)
@Retention(RetentionPolicy.RUNTIME)
public @interface StatsCached {}
