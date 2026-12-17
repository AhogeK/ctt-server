package com.ahogek.cttserver.stats.service;

import com.ahogek.cttserver.language.LanguageVocabulary;
import com.ahogek.cttserver.sync.entity.CodingSession;

import jakarta.annotation.PostConstruct;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.context.annotation.Profile;
import org.springframework.stereotype.Component;

import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;

/**
 * Warms the pure statistics calculators during production startup.
 *
 * <p>The first concurrent dashboard load after a fresh JVM showed multi-second latency from class
 * loading and C2 compilation of the statistics loops, even though subsequent loads were fast. A
 * bounded synthetic session set exercises every calculator path before the application accepts
 * traffic; the work is independent of user data and is skipped in test profiles.
 */
@Component
@Profile("prod")
public class StatsWarmup {

    private static final Logger log = LoggerFactory.getLogger(StatsWarmup.class);
    private static final int SESSION_COUNT = 22_000;
    private static final ZoneOffset ZONE = ZoneOffset.ofHours(8);

    private final LanguageVocabulary languageVocabulary;
    private final StatsSessionLoader sessionLoader;

    public StatsWarmup(LanguageVocabulary languageVocabulary, StatsSessionLoader sessionLoader) {
        this.languageVocabulary = languageVocabulary;
        this.sessionLoader = sessionLoader;
    }

    @PostConstruct
    void warm() {
        try {
            long started = System.nanoTime();
            List<CodingSession> sessions = syntheticSessions();
            LocalDate today = LocalDate.now(ZONE);
            StatsCalculator.summary(sessions, ZONE, today);
            StatsCalculator.heatmap(sessions, ZONE, today.minusYears(1), today);
            StatsCalculator.streaks(sessions, ZONE, today);
            StatsCalculator.languageDistribution(sessions, ZONE, languageVocabulary);
            StatsCalculator.accumulateBy(sessions, ZONE, CodingSession::getProjectName);
            StatsCalculator.timeOfDayDistribution(sessions, ZONE);
            StatsCalculator.weekdayDistribution(sessions, ZONE);
            StatsCalculator.hourlyDistribution(sessions, ZONE, null, null);
            StatsCalculator.hourlySecondsByDay(sessions, ZONE, null, null);
            StatsCalculator.weekHourDistribution(sessions, ZONE, null, null);
            StatsCalculator.activeYearMonths(sessions, ZONE);
            sessionLoader.warmMapping();
            log.info(
                    "Warmed statistics calculators with {} synthetic sessions in {} ms",
                    SESSION_COUNT,
                    (System.nanoTime() - started) / 1_000_000);
        } catch (RuntimeException e) {
            // Warmup is an optimization; it must never prevent the service from starting.
            log.warn("Statistics warmup skipped after failure", e);
        }
    }

    private static List<CodingSession> syntheticSessions() {
        List<CodingSession> sessions = new ArrayList<>(SESSION_COUNT);
        Instant base = Instant.parse("2025-11-01T00:00:00Z");
        UUID device = UUID.fromString("00000000-0000-0000-0000-000000000001");
        String[] languages = {"Java", "Kotlin", "TypeScript", "Python"};
        for (int i = 0; i < SESSION_COUNT; i++) {
            CodingSession session = new CodingSession();
            session.setId(UUID.randomUUID());
            session.setSessionUuid(UUID.randomUUID());
            session.setProjectName("project-" + (i % 40));
            session.setLanguage(languages[i % languages.length]);
            Instant start = base.plusSeconds(i * 1_400L + (i % 13) * 60L);
            session.setStartTime(start);
            session.setEndTime(start.plusSeconds(300 + (i % 1_500)));
            session.setOriginDeviceId(device);
            session.setIdeName(i % 2 == 0 ? "IntelliJ IDEA" : "WebStorm");
            sessions.add(session);
        }
        return sessions;
    }
}
