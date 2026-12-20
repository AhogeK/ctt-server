package com.ahogek.cttserver.stats.service;

import com.ahogek.cttserver.auth.infrastructure.security.JwtToCurrentUserConverter;
import com.ahogek.cttserver.common.config.properties.TermsProperties;
import com.ahogek.cttserver.language.LanguageVocabulary;
import com.ahogek.cttserver.stats.enums.DistributionType;
import com.ahogek.cttserver.sync.entity.CodingSession;

import jakarta.annotation.PostConstruct;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.ApplicationArguments;
import org.springframework.boot.ApplicationRunner;
import org.springframework.context.annotation.Profile;
import org.springframework.security.oauth2.jose.jws.MacAlgorithm;
import org.springframework.security.oauth2.jwt.JwsHeader;
import org.springframework.security.oauth2.jwt.JwtClaimsSet;
import org.springframework.security.oauth2.jwt.JwtDecoder;
import org.springframework.security.oauth2.jwt.JwtEncoder;
import org.springframework.security.oauth2.jwt.JwtEncoderParameters;
import org.springframework.stereotype.Component;

import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;

/**
 * Warms the statistics computation and authenticated service path during production startup.
 *
 * <p>The first concurrent dashboard load after a fresh JVM showed multi-second latency from C2
 * compilation and class loading of the statistics loops, even though subsequent loads were fast. A
 * bounded synthetic session set exercises every calculator path, the JDBC row mapper, and the
 * service methods before the application accepts traffic. No user data is touched and this
 * component is skipped outside the production profile.
 */
@Component
@Profile("prod")
public class StatsWarmup implements ApplicationRunner {

    private static final Logger log = LoggerFactory.getLogger(StatsWarmup.class);
    private static final int SESSION_COUNT = 22_000;
    private static final ZoneOffset ZONE = ZoneOffset.ofHours(8);

    private final LanguageVocabulary languageVocabulary;
    private final StatsSessionLoader sessionLoader;
    private final StatsService statsService;
    private final JwtEncoder jwtEncoder;
    private final JwtDecoder jwtDecoder;
    private final JwtToCurrentUserConverter jwtToCurrentUserConverter;
    private final StatsResponseCache statsResponseCache;
    private final TermsProperties termsProperties;

    public StatsWarmup(
            LanguageVocabulary languageVocabulary,
            StatsSessionLoader sessionLoader,
            StatsService statsService,
            JwtEncoder jwtEncoder,
            JwtDecoder jwtDecoder,
            JwtToCurrentUserConverter jwtToCurrentUserConverter,
            StatsResponseCache statsResponseCache,
            TermsProperties termsProperties) {
        this.languageVocabulary = languageVocabulary;
        this.sessionLoader = sessionLoader;
        this.statsService = statsService;
        this.jwtEncoder = jwtEncoder;
        this.jwtDecoder = jwtDecoder;
        this.jwtToCurrentUserConverter = jwtToCurrentUserConverter;
        this.statsResponseCache = statsResponseCache;
        this.termsProperties = termsProperties;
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
        warmAuthenticatedServicePath();
    }

    private void warmAuthenticatedServicePath() {
        UUID warmupUser = UUID.randomUUID();
        try {
            String token = warmToken(warmupUser);
            jwtToCurrentUserConverter.convert(jwtDecoder.decode(token));
            LocalDate today = LocalDate.now(ZONE);
            statsService.summary(warmupUser, ZONE, null);
            statsService.heatmap(warmupUser, ZONE, today.minusYears(1), today, null);
            statsService.streaks(warmupUser, ZONE, null);
            for (DistributionType type : DistributionType.values()) {
                statsService.distribution(warmupUser, ZONE, type, null, null, null);
            }
            statsService.hourly(warmupUser, ZONE, null, null, null);
            statsService.hourlyDays(warmupUser, ZONE, null, null, null);
            statsService.weekHour(warmupUser, ZONE, null, null, null);
            statsService.recent(warmupUser, 20, null);
            statsService.heatmapYears(warmupUser, ZONE);
            statsService.heatmapMonths(warmupUser, ZONE);
            statsService.ideFilters(warmupUser);
        } catch (RuntimeException e) {
            log.warn("Statistics authenticated-path warmup skipped after failure", e);
        } finally {
            statsResponseCache.evict(warmupUser);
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
                        .claim("termsVersion", termsProperties.currentVersion())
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
