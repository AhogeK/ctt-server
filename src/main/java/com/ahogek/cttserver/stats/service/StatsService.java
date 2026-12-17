package com.ahogek.cttserver.stats.service;

import com.ahogek.cttserver.common.exception.ErrorCode;
import com.ahogek.cttserver.common.exception.NotFoundException;
import com.ahogek.cttserver.common.exception.ValidationException;
import com.ahogek.cttserver.device.entity.Device;
import com.ahogek.cttserver.device.repository.DeviceRepository;
import com.ahogek.cttserver.language.LanguageVocabulary;
import com.ahogek.cttserver.stats.dto.DailyStatPoint;
import com.ahogek.cttserver.stats.dto.DistributionEntryDto;
import com.ahogek.cttserver.stats.dto.DistributionResponse;
import com.ahogek.cttserver.stats.dto.HeatmapResponse;
import com.ahogek.cttserver.stats.dto.HourlyDayPoint;
import com.ahogek.cttserver.stats.dto.HourlyDaysResponse;
import com.ahogek.cttserver.stats.dto.HourlyDistributionResponse;
import com.ahogek.cttserver.stats.dto.HourlyStatPoint;
import com.ahogek.cttserver.stats.dto.RecentSessionResponse;
import com.ahogek.cttserver.stats.dto.StatsComparison;
import com.ahogek.cttserver.stats.dto.StatsComparisons;
import com.ahogek.cttserver.stats.dto.StatsSummaryResponse;
import com.ahogek.cttserver.stats.dto.StreakStatsResponse;
import com.ahogek.cttserver.stats.dto.WeekHourDistributionResponse;
import com.ahogek.cttserver.stats.dto.WeekHourStatPoint;
import com.ahogek.cttserver.stats.enums.DistributionType;
import com.ahogek.cttserver.stats.materialization.entity.DailyStats;
import com.ahogek.cttserver.stats.materialization.repository.DailyStatsRepository;
import com.ahogek.cttserver.stats.materialization.service.DailyStatsMaterializer;
import com.ahogek.cttserver.sync.entity.CodingSession;
import com.ahogek.cttserver.sync.repository.CodingSessionRepository;

import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.time.DayOfWeek;
import java.time.Duration;
import java.time.LocalDate;
import java.time.YearMonth;
import java.time.ZoneOffset;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Comparator;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.function.Function;
import java.util.stream.Collectors;
import java.util.stream.Stream;

/**
 * Statistics aggregation service.
 *
 * <p>Loads the user's live coding sessions and delegates to the pure {@link StatsCalculator} for
 * every dashboard dimension. All aggregations are timezone-aware via the caller-provided {@code
 * ZoneOffset}.
 *
 * @author AhogeK [ahogek@gmail.com]
 * @since 2026-08-30
 */
@Service
public class StatsService {

    private final CodingSessionRepository codingSessionRepository;
    private final DailyStatsRepository dailyStatsRepository;
    private final DailyStatsMaterializer dailyStatsMaterializer;
    private final DeviceRepository deviceRepository;
    private final LanguageVocabulary languageVocabulary;
    private final StatsSessionLoader sessionLoader;

    @Autowired
    public StatsService(
            CodingSessionRepository codingSessionRepository,
            DailyStatsRepository dailyStatsRepository,
            DailyStatsMaterializer dailyStatsMaterializer,
            DeviceRepository deviceRepository,
            LanguageVocabulary languageVocabulary,
            StatsSessionLoader sessionLoader) {
        this.codingSessionRepository = codingSessionRepository;
        this.dailyStatsRepository = dailyStatsRepository;
        this.dailyStatsMaterializer = dailyStatsMaterializer;
        this.deviceRepository = deviceRepository;
        this.languageVocabulary = languageVocabulary;
        this.sessionLoader = sessionLoader;
    }

    /**
     * Creates the service without the JDBC read model. Kept for unit tests that exercise the
     * repository-backed path.
     */
    StatsService(
            CodingSessionRepository codingSessionRepository,
            DailyStatsRepository dailyStatsRepository,
            DailyStatsMaterializer dailyStatsMaterializer,
            DeviceRepository deviceRepository,
            LanguageVocabulary languageVocabulary) {
        this(
                codingSessionRepository,
                dailyStatsRepository,
                dailyStatsMaterializer,
                deviceRepository,
                languageVocabulary,
                null);
    }

    /**
     * Computes the period summary for the user.
     *
     * @param userId the owning user
     * @param zone aggregation timezone
     * @param filter optional origin-device or IDE filter; {@code null} aggregates all sessions
     * @return the summary in seconds
     */
    @Transactional(readOnly = true)
    @StatsCached
    public StatsSummaryResponse summary(UUID userId, ZoneOffset zone, SessionFilter filter) {
        if (!canUseMaterializedDays(userId, zone, filter)) {
            return liveSummary(userId, zone, filter);
        }
        return materializedSummary(userId);
    }

    /**
     * Serves the summary from the live sessions, for the requests the materialized rows cannot
     * answer exactly: another timezone, a device or IDE filter, or an unbootstrapped history.
     *
     * @param userId the owning user
     * @param zone aggregation timezone
     * @param filter optional origin-device or IDE filter; {@code null} aggregates all sessions
     * @return the summary in seconds
     */
    private StatsSummaryResponse liveSummary(UUID userId, ZoneOffset zone, SessionFilter filter) {
        return toResponse(
                StatsCalculator.summary(sessionsOf(userId, filter), zone, LocalDate.now(zone)));
    }

    /**
     * Serves the summary from the materialized per-UTC-day rows, which is only valid when {@link
     * #canUseMaterializedDays} allows it — the signature cannot express that.
     *
     * <p>Week/month/year boundaries are whole-day sums, so day-granular rows are exact for them.
     * The current periods keep the open-ended sums they have always had, so future-dated rows are
     * not dropped; the previous periods are closed historical windows, because "the previous
     * complete week" has an end as well as a start. Multi-day windows here can differ from the live
     * aggregation by up to one second per day when sessions carry sub-second tails, since these
     * rows store whole seconds per day while the live path truncates the window sum once.
     *
     * @param userId the owning user
     * @return the summary in seconds
     */
    private StatsSummaryResponse materializedSummary(UUID userId) {
        List<DailyStats> days = dailyStatsRepository.findByUserIdOrderByUtcDateAsc(userId);
        LocalDate today = LocalDate.now(ZoneOffset.UTC);
        long total = days.stream().mapToLong(DailyStats::getMergedSeconds).sum();
        long todaySeconds =
                days.stream()
                        .filter(day -> day.getUtcDate().equals(today))
                        .mapToLong(DailyStats::getMergedSeconds)
                        .findFirst()
                        .orElse(0);
        LocalDate weekStart = today.with(DayOfWeek.MONDAY);
        LocalDate monthStart = today.withDayOfMonth(1);
        LocalDate yearStart = today.withDayOfYear(1);
        long week = secondsFrom(days, weekStart);
        long month = secondsFrom(days, monthStart);
        long year = secondsFrom(days, yearStart);
        LocalDate firstDate =
                days.stream().map(DailyStats::getUtcDate).min(LocalDate::compareTo).orElse(today);
        long daysSinceFirst = ChronoUnit.DAYS.between(firstDate, today) + 1;
        long dailyAverage = total / Math.max(daysSinceFirst, 1);
        long previousAverage =
                StatsCalculator.previousDailyAverage(total, todaySeconds, daysSinceFirst);

        return toResponse(
                new StatsCalculator.Summary(
                        todaySeconds,
                        dailyAverage,
                        week,
                        month,
                        year,
                        total,
                        new StatsCalculator.PreviousPeriods(
                                secondsBetween(days, today.minusDays(1), today),
                                previousAverage,
                                secondsBetween(days, weekStart.minusWeeks(1), weekStart),
                                secondsBetween(days, monthStart.minusMonths(1), monthStart),
                                secondsBetween(days, yearStart.minusYears(1), yearStart))));
    }

    /**
     * Sums the materialized rows from {@code startInclusive} onward, with no upper bound.
     *
     * @param days the user's rows
     * @param startInclusive first date to include
     * @return the summed seconds
     */
    private static long secondsFrom(List<DailyStats> days, LocalDate startInclusive) {
        return days.stream()
                .filter(day -> !day.getUtcDate().isBefore(startInclusive))
                .mapToLong(DailyStats::getMergedSeconds)
                .sum();
    }

    /**
     * Sums the materialized rows inside the half-open date range.
     *
     * @param days the user's rows
     * @param startInclusive first date to include
     * @param endExclusive first date to exclude
     * @return the summed seconds
     */
    private static long secondsBetween(
            List<DailyStats> days, LocalDate startInclusive, LocalDate endExclusive) {
        return days.stream()
                .filter(
                        day ->
                                !day.getUtcDate().isBefore(startInclusive)
                                        && day.getUtcDate().isBefore(endExclusive))
                .mapToLong(DailyStats::getMergedSeconds)
                .sum();
    }

    /**
     * Assembles the response, so both source paths pair each metric with its previous period in one
     * place instead of two that can drift apart.
     *
     * @param summary the current periods and the previous ones behind them
     * @return the summary with per-metric comparisons
     */
    private static StatsSummaryResponse toResponse(StatsCalculator.Summary summary) {
        StatsCalculator.PreviousPeriods previous = summary.previous();
        return new StatsSummaryResponse(
                summary.today(),
                summary.dailyAverage(),
                summary.thisWeek(),
                summary.thisMonth(),
                summary.thisYear(),
                summary.total(),
                new StatsComparisons(
                        StatsComparison.of(summary.today(), previous.today()),
                        StatsComparison.of(summary.dailyAverage(), previous.dailyAverage()),
                        StatsComparison.of(summary.thisWeek(), previous.thisWeek()),
                        StatsComparison.of(summary.thisMonth(), previous.thisMonth()),
                        StatsComparison.of(summary.thisYear(), previous.thisYear())));
    }

    /**
     * Computes the daily heatmap over the inclusive date range.
     *
     * @param userId the owning user
     * @param zone aggregation timezone
     * @param start first date (inclusive)
     * @param end last date (inclusive)
     * @param filter optional origin-device or IDE filter; {@code null} aggregates all devices
     * @return daily points in date order
     */
    @Transactional(readOnly = true)
    @StatsCached
    public HeatmapResponse heatmap(
            UUID userId, ZoneOffset zone, LocalDate start, LocalDate end, SessionFilter filter) {
        if (canUseMaterializedDays(userId, zone, filter)) {
            // UTC path: per-day totals, dense over the range (zero days included), matching the
            // live aggregation contract.
            Map<LocalDate, Long> secondsByDay =
                    dailyStatsRepository
                            .findByUserIdAndUtcDateBetweenOrderByUtcDateAsc(userId, start, end)
                            .stream()
                            .collect(
                                    Collectors.toMap(
                                            DailyStats::getUtcDate, DailyStats::getMergedSeconds));
            List<DailyStatPoint> points = new ArrayList<>();
            for (LocalDate date = start; !date.isAfter(end); date = date.plusDays(1)) {
                points.add(new DailyStatPoint(date, secondsByDay.getOrDefault(date, 0L)));
            }
            return new HeatmapResponse(points);
        }
        List<DailyStatPoint> points =
                StatsCalculator.heatmap(sessionsOf(userId, filter), zone, start, end).stream()
                        .map(point -> new DailyStatPoint(point.date(), point.seconds()))
                        .toList();
        return new HeatmapResponse(points);
    }

    /**
     * Computes current and longest consecutive coding streaks.
     *
     * @param userId the owning user
     * @param zone aggregation timezone
     * @param filter optional origin-device or IDE filter; {@code null} aggregates all sessions
     * @return streak lengths
     */
    @Transactional(readOnly = true)
    @StatsCached
    public StreakStatsResponse streaks(UUID userId, ZoneOffset zone, SessionFilter filter) {
        if (!canUseMaterializedDays(userId, zone, filter)) {
            StatsCalculator.Streaks streaks =
                    StatsCalculator.streaks(sessionsOf(userId, filter), zone, LocalDate.now(zone));
            return new StreakStatsResponse(streaks.current(), streaks.max());
        }
        // UTC path: streaks derive from the set of days with coding, which the materialized
        // rows (mergedSeconds > 0) encode exactly.
        List<DailyStats> days =
                dailyStatsRepository.findByUserIdOrderByUtcDateAsc(userId).stream()
                        .filter(day -> day.getMergedSeconds() > 0)
                        .toList();
        long current = currentStreak(days);
        long max = maxStreak(days);
        return new StreakStatsResponse((int) current, (int) max);
    }

    private static long currentStreak(List<DailyStats> activeDays) {
        if (activeDays.isEmpty()) {
            return 0;
        }
        LocalDate today = LocalDate.now(ZoneOffset.UTC);
        LocalDate latest = activeDays.getLast().getUtcDate();
        LocalDate cursor;
        // today without coding yet keeps yesterday's streak alive
        if (latest.equals(today)) {
            cursor = today;
        } else if (latest.equals(today.minusDays(1))) {
            cursor = today.minusDays(1);
        } else {
            return 0;
        }
        long run = 0;
        for (int i = activeDays.size() - 1; i >= 0; i--) {
            LocalDate day = activeDays.get(i).getUtcDate();
            if (day.equals(cursor)) {
                run++;
                cursor = cursor.minusDays(1);
            } else if (day.isBefore(cursor)) {
                break;
            }
        }
        return run;
    }

    private static long maxStreak(List<DailyStats> activeDays) {
        long max = 0;
        long run = 0;
        LocalDate previous = null;
        for (DailyStats row : activeDays) {
            LocalDate day = row.getUtcDate();
            run = previous != null && day.equals(previous.plusDays(1)) ? run + 1 : 1;
            max = Math.max(max, run);
            previous = day;
        }
        return max;
    }

    /**
     * Computes a duration distribution by the requested dimension, optionally clipped to a date
     * range (open bounds aggregate the full history).
     *
     * @param userId the owning user
     * @param zone aggregation timezone
     * @param type the distribution dimension
     * @param start window start date (inclusive), or {@code null} for the full history
     * @param end window end date (inclusive), or {@code null} for the full history
     * @param filter optional origin-device or IDE filter; {@code null} aggregates all devices
     * @return buckets ordered by duration descending
     */
    @Transactional(readOnly = true)
    @StatsCached
    public DistributionResponse distribution(
            UUID userId,
            ZoneOffset zone,
            DistributionType type,
            LocalDate start,
            LocalDate end,
            SessionFilter filter) {
        if (start != null && end != null && end.isBefore(start)) {
            throw new ValidationException(ErrorCode.COMMON_003, "end must not be before start");
        }
        List<CodingSession> sessions =
                StatsCalculator.clipSessions(sessionsOf(userId, filter), zone, start, end);
        List<StatsCalculator.DistributionEntry> entries =
                switch (type) {
                    case LANGUAGES ->
                            StatsCalculator.languageDistribution(
                                    sessions, zone, languageVocabulary);
                    case PROJECTS ->
                            StatsCalculator.accumulateBy(
                                    sessions, zone, CodingSession::getProjectName);
                    case TIME_OF_DAY -> StatsCalculator.timeOfDayDistribution(sessions, zone);
                    case WEEKDAY -> StatsCalculator.weekdayDistribution(sessions, zone);
                    case DEVICES -> devicesDistribution(userId, sessions);
                    case IDES -> idesDistribution(userId, sessions);
                };
        List<DistributionEntryDto> dtoEntries =
                entries.stream()
                        .map(entry -> new DistributionEntryDto(entry.name(), entry.seconds()))
                        .toList();
        return new DistributionResponse(type, dtoEntries);
    }

    /**
     * Computes per-hour average usage across active days, optionally clipped to a date range (open
     * bounds aggregate the full history).
     *
     * @param userId the owning user
     * @param zone aggregation timezone
     * @param start window start date (inclusive), or {@code null} for the full history
     * @param end window end date (inclusive), or {@code null} for the full history
     * @param filter optional origin-device or IDE filter; {@code null} aggregates all devices
     * @return per-hour averages and the active-day denominator within the window
     */
    @Transactional(readOnly = true)
    @StatsCached
    public HourlyDistributionResponse hourly(
            UUID userId, ZoneOffset zone, LocalDate start, LocalDate end, SessionFilter filter) {
        if (start != null && end != null && end.isBefore(start)) {
            throw new ValidationException(ErrorCode.COMMON_003, "end must not be before start");
        }
        List<StatsCalculator.HourlyPoint> hourly =
                StatsCalculator.hourlyDistribution(sessionsOf(userId, filter), zone, start, end);
        List<HourlyStatPoint> points =
                hourly.stream()
                        .map(point -> new HourlyStatPoint(point.hour(), point.averageSeconds()))
                        .toList();
        int activeDays = hourly.isEmpty() ? 0 : hourly.getFirst().activeDays();
        return new HourlyDistributionResponse(points, activeDays);
    }

    /**
     * Per-day hourly coding seconds for a window.
     *
     * <p>Shares its accumulation with {@link #hourly}: summing the returned days hour by hour and
     * dividing by {@code activeDays} reproduces the average curve, and the denominator is read from
     * that same computation so the two endpoints cannot disagree about it.
     *
     * @param userId the owning user
     * @param zone aggregation timezone
     * @param start optional window start date (inclusive)
     * @param end optional window end date (inclusive)
     * @param filter optional device/IDE filter
     * @return active days (at most the 31 most recent) plus the window's active-day count
     * @throws ValidationException when {@code end} precedes {@code start}
     */
    @StatsCached
    public HourlyDaysResponse hourlyDays(
            UUID userId, ZoneOffset zone, LocalDate start, LocalDate end, SessionFilter filter) {
        if (start != null && end != null && end.isBefore(start)) {
            throw new ValidationException(ErrorCode.COMMON_003, "end must not be before start");
        }
        List<CodingSession> sessions = sessionsOf(userId, filter);
        StatsCalculator.DayHourlyWindow window =
                StatsCalculator.hourlySecondsByDay(sessions, zone, start, end);
        List<HourlyDayPoint> days =
                window.days().stream()
                        .map(
                                day ->
                                        new HourlyDayPoint(
                                                day.date(),
                                                Arrays.stream(day.hourlySeconds())
                                                        .boxed()
                                                        .toList()))
                        .toList();
        return new HourlyDaysResponse(days, window.activeDays());
    }

    /**
     * Computes the weekly coding heatmap: average seconds per weekday-hour cell in the requested
     * timezone, optionally clipped to a date range (open bounds aggregate the full history).
     *
     * @param userId the owning user
     * @param zone aggregation timezone
     * @param start window start date (inclusive), or {@code null} for the full history
     * @param end window end date (inclusive), or {@code null} for the full history
     * @param filter optional origin-device or IDE filter; {@code null} aggregates all devices
     * @return exercised weekday-hour cells with per-weekday day-count denominators
     */
    @Transactional(readOnly = true)
    @StatsCached
    public WeekHourDistributionResponse weekHour(
            UUID userId, ZoneOffset zone, LocalDate start, LocalDate end, SessionFilter filter) {
        if (start != null && end != null && end.isBefore(start)) {
            throw new ValidationException(ErrorCode.COMMON_003, "end must not be before start");
        }
        StatsCalculator.WeekHourDistribution distribution =
                StatsCalculator.weekHourDistribution(sessionsOf(userId, filter), zone, start, end);
        List<WeekHourStatPoint> points =
                distribution.points().stream()
                        .map(
                                point ->
                                        new WeekHourStatPoint(
                                                point.dayOfWeek(),
                                                point.hour(),
                                                point.averageSeconds()))
                        .toList();
        return new WeekHourDistributionResponse(points, distribution.weekdayCounts());
    }

    /**
     * Lists the most recent sessions, ordered by start time descending.
     *
     * @param userId the owning user
     * @param limit maximum number of sessions
     * @param filter optional origin-device or IDE filter; {@code null} lists all devices
     * @return recent sessions
     */
    @Transactional(readOnly = true)
    @StatsCached
    public List<RecentSessionResponse> recent(UUID userId, int limit, SessionFilter filter) {
        if (sessionLoader != null) {
            List<CodingSession> sessions;
            if (filter == null) {
                sessions = sessionLoader.loadRecent(userId, limit, null, null);
            } else if (filter.deviceId() != null) {
                requireOwnedDevice(userId, filter.deviceId());
                sessions = sessionLoader.loadRecent(userId, limit, filter.deviceId(), null);
            } else if (filter.ideName() != null) {
                sessions = sessionLoader.loadRecent(userId, limit, null, filter.ideName());
                if (sessions.isEmpty() && !anyDeviceCarriesIde(userId, filter.ideName())) {
                    throw new NotFoundException(
                            ErrorCode.COMMON_002,
                            "No session or device registered for IDE: " + filter.ideName());
                }
            } else {
                sessions = sessionLoader.loadRecent(userId, limit, null, null);
            }
            return sessions.stream().map(this::toRecentSession).toList();
        }
        return sessionsOf(userId, filter).stream()
                .sorted(Comparator.comparing(CodingSession::getStartTime).reversed())
                .limit(limit)
                .map(this::toRecentSession)
                .toList();
    }

    /**
     * Reports whether the per-user per-UTC-day materialized rows can serve the request exactly.
     *
     * <p>Three disqualifiers: a timezone-shifted aggregation (a session crossing local midnight
     * lives on one UTC day but contributes to two local days), a per-device filter (materialization
     * aggregates across devices), or a user whose history has not been bootstrapped yet.
     *
     * @param userId the owning user
     * @param zone aggregation timezone
     * @param filter optional origin-device or IDE filter; {@code null} aggregates all sessions
     * @return {@code true} when the materialized read path is exact for the request
     */
    private boolean canUseMaterializedDays(UUID userId, ZoneOffset zone, SessionFilter filter) {
        return ZoneOffset.UTC.equals(zone)
                && (filter == null || filter.deviceId() == null && filter.ideName() == null)
                && dailyStatsMaterializer.bootstrapIfNeeded(userId);
    }

    private List<CodingSession> sessionsOf(UUID userId, SessionFilter filter) {
        if (filter == null) {
            return sessionLoader != null
                    ? sessionLoader.loadLive(userId)
                    : codingSessionRepository.findAllByUserIdAndIsDeletedFalse(userId);
        }
        if (filter.deviceId() != null) {
            requireOwnedDevice(userId, filter.deviceId());
            return sessionLoader != null
                    ? sessionLoader.loadLiveByDevice(userId, filter.deviceId())
                    : codingSessionRepository.findAllByUserIdAndOriginDeviceIdAndIsDeletedFalse(
                            userId, filter.deviceId());
        }
        if (filter.ideName() != null) {
            return sessionsOfIde(userId, filter.ideName());
        }
        return sessionLoader != null
                ? sessionLoader.loadLive(userId)
                : codingSessionRepository.findAllByUserIdAndIsDeletedFalse(userId);
    }

    /**
     * Loads the live sessions attributed to one IDE.
     *
     * <p>Sessions carry the IDE that produced them; rows pushed by older clients carry none and are
     * attributed to the IDE their origin device registered. The repository applies both branches,
     * so this filter cannot disagree with {@link #idesDistribution}, which labels the same way.
     *
     * <p>An IDE name with neither a matching session nor a matching registered device is unknown
     * and answers 404. A name that a device carries but that produced no live session is a known
     * IDE with an empty result, not an error.
     *
     * @param userId the owning user
     * @param ideName the exact IDE name to match
     * @return the matching live sessions
     * @throws NotFoundException if no session and no registered device carries that IDE name
     */
    private List<CodingSession> sessionsOfIde(UUID userId, String ideName) {
        List<CodingSession> sessions =
                sessionLoader != null
                        ? sessionLoader.loadLiveByIde(userId, ideName)
                        : codingSessionRepository.findLiveByUserIdAndIdeName(userId, ideName);
        if (sessions.isEmpty() && !anyDeviceCarriesIde(userId, ideName)) {
            throw new NotFoundException(
                    ErrorCode.COMMON_002, "No session or device registered for IDE: " + ideName);
        }
        return sessions;
    }

    private boolean anyDeviceCarriesIde(UUID userId, String ideName) {
        return deviceRepository.findByUserIdOrderByLastSeenAtDesc(userId).stream()
                .anyMatch(device -> ideName.equals(device.getIdeName()));
    }

    /**
     * Lists the calendar years that contain at least one non-zero coding day in the requested
     * timezone, newest first.
     *
     * <p>Shares {@link #activeYearMonths} with the month list, so the two option lists cannot
     * disagree; see that method for the source selection and the existence rule.
     *
     * @param userId the owning user
     * @param zone aggregation timezone
     * @return years with coding activity, descending
     */
    @Transactional(readOnly = true)
    @StatsCached
    public List<Integer> heatmapYears(UUID userId, ZoneOffset zone) {
        return activeYearMonths(userId, zone).stream()
                .map(YearMonth::getYear)
                .distinct()
                .sorted(Comparator.reverseOrder())
                .toList();
    }

    /**
     * Lists the calendar months that contain at least one non-zero coding day in the requested
     * timezone, newest first.
     *
     * <p>Matches the heatmap rendering contract (see {@link #heatmap}): a month qualifies when a
     * local day inside it has positive seconds, so sessions crossing a month or year boundary
     * contribute to both sides and the list never advertises an empty month.
     *
     * @param userId the owning user
     * @param zone aggregation timezone
     * @return {@code yyyy-MM} labels in descending order
     */
    @Transactional(readOnly = true)
    @StatsCached
    public List<String> heatmapMonths(UUID userId, ZoneOffset zone) {
        return activeYearMonths(userId, zone).stream().map(YearMonth::toString).toList();
    }

    /**
     * Resolves the months with coding activity from the same source the heatmap reads: the
     * materialized per-UTC-day rows when the request is UTC and bootstrapped, live sessions
     * otherwise. Year and month option lists share this method so they cannot disagree.
     *
     * @param userId the owning user
     * @param zone aggregation timezone
     * @return the active months in descending order
     */
    private List<YearMonth> activeYearMonths(UUID userId, ZoneOffset zone) {
        if (canUseMaterializedDays(userId, zone, null)) {
            return dailyStatsRepository.findByUserIdOrderByUtcDateAsc(userId).stream()
                    .filter(day -> day.getMergedSeconds() > 0)
                    .map(day -> YearMonth.from(day.getUtcDate()))
                    .distinct()
                    .sorted(Comparator.reverseOrder())
                    .toList();
        }
        return StatsCalculator.activeYearMonths(sessionsOf(userId, null), zone);
    }

    /**
     * Lists the IDE names a caller can filter by, sorted.
     *
     * <p>The source is the union of the device registry and the sessions: a name is selectable when
     * either a device registered it or a session reported it. The session half is what makes an IDE
     * selectable after the user switched products on one installation (the device row keeps only
     * the last registration); the device half keeps legacy names selectable before any session
     * reports one. Revoked devices stay included so historical attribution remains filterable.
     * Blank values are absent rather than names, and the "Unknown IDE" fallback bucket is never
     * exposed — it is not a value any client sent.
     *
     * @param userId the owning user
     * @return distinct IDE names, sorted
     */
    @StatsCached
    public List<String> ideFilters(UUID userId) {
        Stream<String> registered =
                deviceRepository.findByUserIdOrderByLastSeenAtDesc(userId).stream()
                        .map(Device::getIdeName);
        Stream<String> reported =
                codingSessionRepository.findDistinctIdeNamesByUserId(userId).stream();
        return Stream.concat(registered, reported)
                .filter(name -> name != null && !name.isBlank())
                .distinct()
                .sorted()
                .toList();
    }

    /**
     * Enforces ownership for a per-device view. Revoked devices still resolve so historical
     * sessions remain attributable.
     *
     * @param userId the owning user
     * @param deviceId the requested device
     * @throws NotFoundException if the device does not exist or belongs to another user
     */
    private void requireOwnedDevice(UUID userId, UUID deviceId) {
        deviceRepository
                .findByIdAndUserId(deviceId, userId)
                .orElseThrow(
                        () ->
                                new NotFoundException(
                                        ErrorCode.COMMON_002, "Device not found or access denied"));
    }

    /**
     * Aggregates session seconds per originating device, labeled by device name.
     *
     * <p>Devices are resolved from the user's device registry; sessions whose origin device was
     * deleted (or never stamped, for legacy rows) fall back to an "Unknown device" bucket.
     *
     * @param userId the owning user
     * @param sessions the user's live sessions (already device-filtered when applicable)
     * @return per-device buckets ordered by duration descending
     */
    private List<StatsCalculator.DistributionEntry> devicesDistribution(
            UUID userId, List<CodingSession> sessions) {
        Map<UUID, String> deviceNames =
                deviceLabelMap(userId, Device::getDeviceName, "Unknown device");
        return aggregateByLabel(
                sessions,
                session -> deviceNames.getOrDefault(session.getOriginDeviceId(), "Unknown device"));
    }

    /**
     * Aggregates session seconds per IDE product.
     *
     * <p>A session's own {@code ide_name} decides its bucket, because a device id is
     * installation-scoped: every IDE on one machine shares it, so the device registration can only
     * describe the IDE that registered last. Sessions pushed by older clients carry no IDE and fall
     * back to their origin device's registration; a session whose device is gone (or registered
     * without an IDE) lands in the "Unknown IDE" bucket.
     *
     * @param userId the owning user
     * @param sessions the user's live sessions (already device-filtered when applicable)
     * @return per-IDE buckets ordered by duration descending
     */
    private List<StatsCalculator.DistributionEntry> idesDistribution(
            UUID userId, List<CodingSession> sessions) {
        Map<UUID, String> registeredIdeNames =
                deviceLabelMap(userId, Device::getIdeName, "Unknown IDE");
        return aggregateByLabel(
                sessions,
                session -> {
                    String reported = session.getIdeName();
                    if (reported != null && !reported.isBlank()) {
                        return reported;
                    }
                    return registeredIdeNames.getOrDefault(
                            session.getOriginDeviceId(), "Unknown IDE");
                });
    }

    /**
     * Builds a device-id-to-label map from the user's device registry, mapping null registry values
     * to the given fallback label.
     *
     * @param userId the owning user
     * @param labelExtractor reads the registry field that names the bucket
     * @param fallback label used when a device's field is absent
     * @return device id to label, for every registered device
     */
    private Map<UUID, String> deviceLabelMap(
            UUID userId, Function<Device, String> labelExtractor, String fallback) {
        return deviceRepository.findByUserIdOrderByLastSeenAtDesc(userId).stream()
                .collect(
                        Collectors.toMap(
                                Device::getId,
                                device -> {
                                    String label = labelExtractor.apply(device);
                                    return label != null && !label.isBlank() ? label : fallback;
                                }));
    }

    /**
     * Groups raw session durations under the given label function and orders buckets by duration
     * descending. Shared shape of the registry-backed distributions (devices / IDEs).
     *
     * @param sessions the sessions to aggregate
     * @param labeler maps a session to its bucket label
     * @return buckets ordered by duration descending
     */
    private static List<StatsCalculator.DistributionEntry> aggregateByLabel(
            List<CodingSession> sessions, Function<CodingSession, String> labeler) {
        // Full-precision accumulation: flooring per session would lose each session's
        // sub-second tail (the plugin writes milliseconds) and deflate bucket totals
        // relative to summary.total; truncate once per bucket instead.
        Map<String, Duration> secondsByLabel =
                sessions.stream()
                        .collect(
                                Collectors.groupingBy(
                                        labeler,
                                        Collectors.reducing(
                                                Duration.ZERO,
                                                session ->
                                                        Duration.between(
                                                                session.getStartTime(),
                                                                session.getEndTime()),
                                                Duration::plus)));
        return StatsCalculator.apportion(secondsByLabel);
    }

    private RecentSessionResponse toRecentSession(CodingSession session) {
        return new RecentSessionResponse(
                session.getId(),
                session.getSessionUuid(),
                session.getProjectName(),
                session.getLanguage(),
                session.getStartTime(),
                session.getEndTime(),
                Duration.between(session.getStartTime(), session.getEndTime()).toSeconds());
    }

    /**
     * Session-set filter for a statistics request.
     *
     * @param deviceId origin-device filter; {@code null} means all devices
     * @param ideName exact IDE-name filter (session-level, device registration as fallback); {@code
     *     null} means all IDEs; at most one of the two may be set
     */
    public record SessionFilter(UUID deviceId, String ideName) {
        public SessionFilter {
            if (deviceId != null && ideName != null) {
                throw new ValidationException(
                        ErrorCode.COMMON_003, "deviceId and ideName cannot both be set");
            }
        }
    }
}
