package com.ahogek.cttserver.stats.service;

import com.ahogek.cttserver.language.LanguageVocabulary;
import com.ahogek.cttserver.sync.entity.CodingSession;

import jakarta.annotation.PostConstruct;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.ApplicationArguments;
import org.springframework.boot.ApplicationRunner;
import org.springframework.context.annotation.Profile;
import org.springframework.security.oauth2.jose.jws.MacAlgorithm;
import org.springframework.security.oauth2.jwt.JwsHeader;
import org.springframework.security.oauth2.jwt.JwtClaimsSet;
import org.springframework.security.oauth2.jwt.JwtEncoder;
import org.springframework.security.oauth2.jwt.JwtEncoderParameters;
import org.springframework.stereotype.Component;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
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
public class StatsWarmup implements ApplicationRunner {

    private static final Logger log = LoggerFactory.getLogger(StatsWarmup.class);
    private static final int SESSION_COUNT = 22_000;
    private static final ZoneOffset ZONE = ZoneOffset.ofHours(8);

    private static final String[] STATS_PATHS = {
        "/api/v1/stats/summary?timezoneOffset=480",
        "/api/v1/stats/heatmap?timezoneOffset=480&start=2025-12-18&end=2026-12-18",
        "/api/v1/stats/streaks?timezoneOffset=480",
        "/api/v1/stats/distribution?type=LANGUAGES&timezoneOffset=480",
        "/api/v1/stats/distribution?type=PROJECTS&timezoneOffset=480",
        "/api/v1/stats/distribution?type=TIME_OF_DAY&timezoneOffset=480",
        "/api/v1/stats/hourly?timezoneOffset=480",
        "/api/v1/stats/hourly-days?timezoneOffset=480",
        "/api/v1/stats/week-hour?timezoneOffset=480",
        "/api/v1/stats/recent?limit=20",
        "/api/v1/stats/heatmap-years?timezoneOffset=480",
        "/api/v1/stats/heatmap-months?timezoneOffset=480"
    };

    private final LanguageVocabulary languageVocabulary;
    private final StatsSessionLoader sessionLoader;
    private final JwtEncoder jwtEncoder;
    private final StatsResponseCache statsResponseCache;
    private final int serverPort;
    private final String contextPath;

    public StatsWarmup(
            LanguageVocabulary languageVocabulary,
            StatsSessionLoader sessionLoader,
            JwtEncoder jwtEncoder,
            StatsResponseCache statsResponseCache,
            @Value("${server.port:8080}") int serverPort,
            @Value("${server.servlet.context-path:}") String contextPath) {
        this.languageVocabulary = languageVocabulary;
        this.sessionLoader = sessionLoader;
        this.jwtEncoder = jwtEncoder;
        this.statsResponseCache = statsResponseCache;
        this.serverPort = serverPort;
        this.contextPath = contextPath == null ? "" : contextPath;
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

    @Override
    public void run(ApplicationArguments args) {
        warmHttpPath();
    }

    private void warmHttpPath() {
        UUID warmupUser = UUID.randomUUID();
        try {
            long started = System.nanoTime();
            String token = warmToken(warmupUser);
            HttpClient client =
                    HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(2)).build();
            int ok = 0;
            for (String path : STATS_PATHS) {
                HttpRequest request =
                        HttpRequest.newBuilder(
                                        URI.create(
                                                "http://127.0.0.1:"
                                                        + serverPort
                                                        + contextPath
                                                        + path))
                                .header("Authorization", "Bearer " + token)
                                .timeout(Duration.ofSeconds(10))
                                .GET()
                                .build();
                HttpResponse<Void> response =
                        client.send(request, HttpResponse.BodyHandlers.discarding());
                if (response.statusCode() == 200) {
                    ok++;
                }
            }
            statsResponseCache.evict(warmupUser);
            log.info(
                    "Warmed statistics HTTP path: {}/{} probes in {} ms",
                    ok,
                    STATS_PATHS.length,
                    (System.nanoTime() - started) / 1_000_000);
        } catch (Exception e) {
            log.warn("Statistics HTTP warmup skipped after failure", e);
        }
    }

    private String warmToken(UUID userId) {
        Instant now = Instant.now();
        JwtClaimsSet claims =
                JwtClaimsSet.builder()
                        .issuer("ctt-identity-provider")
                        .issuedAt(now)
                        .expiresAt(now.plusSeconds(120))
                        .subject(userId.toString())
                        .claim("email", "warmup@internal.invalid")
                        .claim("status", "ACTIVE")
                        .claim("authorities", "ROLE_USER")
                        .claim("termsVersion", "1.0.0")
                        .build();
        JwsHeader header = JwsHeader.with(MacAlgorithm.HS256).build();
        return jwtEncoder.encode(JwtEncoderParameters.from(header, claims)).getTokenValue();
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
