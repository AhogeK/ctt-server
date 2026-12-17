package com.ahogek.cttserver.stats.service;

import com.ahogek.cttserver.sync.entity.CodingSession;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.time.OffsetDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;

/**
 * Lightweight read model for statistics queries.
 *
 * <p>The statistics endpoints only need eight session fields, while a JPA entity load keeps a
 * Hibernate persistence context and snapshot for every row. A user with tens of thousands of
 * sessions makes twelve dashboard requests load twelve full entity graphs at once, which exhausts
 * the heap before any aggregation runs. Reading the small projection directly through JDBC keeps
 * each request proportional to the columns actually used.
 */
@Component
public class StatsSessionLoader {

    private static final String BASE_SELECT =
            """
            SELECT id, session_uuid, project_name, language, start_time, end_time,
                   origin_device_id, ide_name
            FROM coding_sessions
            WHERE user_id = ? AND is_deleted = false
            """;

    private final JdbcTemplate jdbcTemplate;

    public StatsSessionLoader(JdbcTemplate jdbcTemplate) {
        this.jdbcTemplate = jdbcTemplate;
    }

    /** Loads the live sessions of a user without opening a Hibernate persistence context. */
    public List<CodingSession> loadLive(UUID userId) {
        return jdbcTemplate.query(BASE_SELECT, (rs, rowNum) -> mapRow(rs), userId);
    }

    /** Loads the live sessions of a user originating from one device. */
    public List<CodingSession> loadLiveByDevice(UUID userId, UUID deviceId) {
        return jdbcTemplate.query(
                BASE_SELECT + " AND origin_device_id = ?",
                (rs, rowNum) -> mapRow(rs),
                userId,
                deviceId);
    }

    /** Loads the most recent live sessions without loading the full history. */
    public List<CodingSession> loadRecent(UUID userId, int limit, UUID deviceId, String ideName) {
        StringBuilder sql = new StringBuilder(BASE_SELECT);
        List<Object> args = new ArrayList<>();
        args.add(userId);
        if (deviceId != null) {
            sql.append(" AND origin_device_id = ?");
            args.add(deviceId);
        }
        if (ideName != null) {
            sql.append(
                    " AND (ide_name = ? OR (ide_name IS NULL AND origin_device_id IN "
                            + "(SELECT id FROM devices WHERE user_id = ? AND ide_name = ?)))");
            args.add(ideName);
            args.add(userId);
            args.add(ideName);
        }
        sql.append(" ORDER BY start_time DESC LIMIT ?");
        args.add(limit);
        return jdbcTemplate.query(
                sql.toString(), (rs, rowNum) -> mapRow(rs), args.toArray(new Object[0]));
    }

    /**
     * Loads the live sessions attributed to one IDE, including legacy rows that fall back to the
     * origin device's registered IDE.
     */
    public List<CodingSession> loadLiveByIde(UUID userId, String ideName) {
        String sql =
                BASE_SELECT
                        + " AND (ide_name = ? OR (ide_name IS NULL AND origin_device_id IN "
                        + "      (SELECT id FROM devices WHERE user_id = ? AND ide_name = ?)))";
        return jdbcTemplate.query(
                sql, (rs, rowNum) -> mapRow(rs), userId, ideName, userId, ideName);
    }

    /**
     * Warms the JDBC row mapper with synthetic rows during production startup. The query has the
     * same column shape and row count as a large account but does not touch any user data.
     */
    void warmMapping() {
        String sql =
                """
                SELECT gen_random_uuid() AS id,
                       gen_random_uuid() AS session_uuid,
                       'project' AS project_name,
                       'Java' AS language,
                       now() - (i || ' minutes')::interval AS start_time,
                       now() AS end_time,
                       NULL::uuid AS origin_device_id,
                       'IntelliJ IDEA' AS ide_name
                FROM generate_series(1, 22000) AS s(i)
                """;
        jdbcTemplate.query(sql, (rs, rowNum) -> mapRow(rs), new Object[0]);
        loadLive(UUID.randomUUID());
    }

    private static CodingSession mapRow(java.sql.ResultSet rs) throws java.sql.SQLException {
        CodingSession session = new CodingSession();
        session.setId(rs.getObject("id", UUID.class));
        session.setSessionUuid(rs.getObject("session_uuid", UUID.class));
        session.setProjectName(rs.getString("project_name"));
        session.setLanguage(rs.getString("language"));
        session.setStartTime(rs.getObject("start_time", OffsetDateTime.class).toInstant());
        session.setEndTime(rs.getObject("end_time", OffsetDateTime.class).toInstant());
        session.setOriginDeviceId(rs.getObject("origin_device_id", UUID.class));
        session.setIdeName(rs.getString("ide_name"));
        return session;
    }
}
