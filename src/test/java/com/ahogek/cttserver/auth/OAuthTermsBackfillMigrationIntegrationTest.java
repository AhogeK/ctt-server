package com.ahogek.cttserver.auth;

import com.ahogek.cttserver.common.BaseIntegrationTest;

import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.core.io.ClassPathResource;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.simple.JdbcClient;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;

import static org.assertj.core.api.Assertions.assertThat;

/** Verifies the data migration that withdraws implicit OAuth terms consent. */
@BaseIntegrationTest
@DisplayName("OAuth Implicit Terms Consent Backfill")
class OAuthTermsBackfillMigrationIntegrationTest {

    private static final String MIGRATION =
            "db/migration/V20261213120000__revoke_implicit_oauth_terms_acceptance.sql";

    @Autowired private JdbcClient jdbcClient;
    @Autowired private JdbcTemplate jdbcTemplate;

    private final List<UUID> createdUserIds = new ArrayList<>();

    @AfterEach
    void tearDown() {
        for (UUID userId : createdUserIds) {
            jdbcClient.sql("DELETE FROM audit_logs WHERE user_id = ?").param(userId).update();
            jdbcClient.sql("DELETE FROM users WHERE id = ?").param(userId).update();
        }
        createdUserIds.clear();
    }

    @Test
    @DisplayName("Should revoke only implicit OAuth consent and its active API keys")
    void shouldRevokeOnlyImplicitOAuthConsent() throws IOException {
        OffsetDateTime created = OffsetDateTime.now(ZoneOffset.UTC).minusDays(1);
        UUID implicit = insertOAuthUser("implicit", null, created, created.plusSeconds(2), created);
        UUID explicitUser =
                insertOAuthUser("explicit", null, created, created.plusDays(1), created);
        UUID audited = insertOAuthUser("audited", null, created, created.plusSeconds(1), created);
        UUID passwordRegistered =
                insertOAuthUser(
                        "password-registered",
                        "hash",
                        created,
                        created.plusSeconds(1),
                        created.plusDays(1));
        UUID passwordSet =
                insertOAuthUser("password-set", "hash", created, created.plusSeconds(1), created);
        UUID passwordReset =
                insertOAuthUser("password-reset", "hash", created, created.plusSeconds(1), created);
        UUID lateOAuth =
                insertOAuthUser(
                        "late-oauth", "hash", created, created.plusSeconds(1), created.plusDays(1));
        UUID passwordNoAudit =
                insertOAuthUser(
                        "password-no-audit", "hash", created, created.plusSeconds(1), created);

        addAudit(audited, "TERMS_ACCEPTED", "USER", audited.toString());
        addAudit(passwordSet, "PASSWORD_SET", "USER", passwordSet.toString());
        addAudit(passwordReset, "PASSWORD_RESET_COMPLETED", "USER", passwordReset.toString());
        addAudit(lateOAuth, "PASSWORD_RESET_COMPLETED", "USER", lateOAuth.toString());
        UUID lateOAuthKey = insertApiKey(lateOAuth);

        UUID implicitKey = insertApiKey(implicit);

        jdbcTemplate.execute(
                new ClassPathResource(MIGRATION).getContentAsString(StandardCharsets.UTF_8));

        for (UUID affected : List.of(implicit, passwordSet, passwordReset, passwordNoAudit)) {
            assertThat(termsVersionOf(affected)).isNull();
            assertThat(termsAcceptedAtOf(affected)).isNull();
            assertThat(versionOf(affected)).isEqualTo(1);
        }
        for (UUID preserved : List.of(explicitUser, audited, passwordRegistered, lateOAuth)) {
            assertThat(termsVersionOf(preserved)).isEqualTo("1.0.0");
            assertThat(versionOf(preserved)).isZero();
        }

        assertThat(revokedAtOf(implicitKey)).isNotNull();
        assertThat(countAudit(implicit, "TERMS_CONSENT_REVOKED")).isEqualTo(1);
        assertThat(countAudit(implicit, "API_KEY_REVOKED")).isEqualTo(1);
        assertThat(countAudit(passwordSet, "TERMS_CONSENT_REVOKED")).isEqualTo(1);
        assertThat(countAudit(passwordReset, "TERMS_CONSENT_REVOKED")).isEqualTo(1);
        assertThat(countAudit(passwordNoAudit, "TERMS_CONSENT_REVOKED")).isEqualTo(1);
        assertThat(countAudit(explicitUser, "TERMS_CONSENT_REVOKED")).isZero();
        assertThat(countAudit(audited, "TERMS_CONSENT_REVOKED")).isZero();
        assertThat(countAudit(passwordRegistered, "TERMS_CONSENT_REVOKED")).isZero();
        assertThat(countAudit(lateOAuth, "TERMS_CONSENT_REVOKED")).isZero();
        assertThat(revokedAtOf(lateOAuthKey)).isNull();

        List<String> details =
                jdbcClient
                        .sql(
                                "SELECT details::text FROM audit_logs"
                                        + " WHERE user_id = ? AND action = 'TERMS_CONSENT_REVOKED'")
                        .param(implicit)
                        .query(String.class)
                        .list();
        assertThat(details).hasSize(1);
        assertThat(details.getFirst())
                .contains("oauth_registration_recorded_terms_without_user_action")
                .contains("1.0.0");
    }

    private UUID insertOAuthUser(
            String suffix,
            String passwordHash,
            OffsetDateTime createdAt,
            OffsetDateTime termsAcceptedAt,
            OffsetDateTime oauthCreatedAt) {
        UUID userId = UUID.randomUUID();
        createdUserIds.add(userId);
        String email = "terms-backfill-" + suffix + "-" + userId + "@test.example";

        jdbcClient
                .sql(
                        "INSERT INTO users (id, email, display_name, status, password_hash,"
                                + " created_at, updated_at, terms_accepted_at, terms_version)"
                                + " VALUES (?, ?, ?, 'ACTIVE', ?, ?, ?, ?, '1.0.0')")
                .param(userId)
                .param(email)
                .param("Backfill " + suffix)
                .param(passwordHash)
                .param(createdAt)
                .param(createdAt)
                .param(termsAcceptedAt)
                .update();
        jdbcClient
                .sql(
                        "INSERT INTO user_oauth_accounts (user_id, provider, provider_user_id, created_at)"
                                + " VALUES (?, 'GITHUB', ?, ?)")
                .param(userId)
                .param("gh-" + userId)
                .param(oauthCreatedAt)
                .update();
        return userId;
    }

    private UUID insertApiKey(UUID userId) {
        UUID keyId = UUID.randomUUID();
        jdbcClient
                .sql(
                        "INSERT INTO api_keys (id, user_id, key_prefix, key_hash)"
                                + " VALUES (?, ?, ?, ?)")
                .param(keyId)
                .param(userId)
                .param("ctt" + keyId.toString().substring(0, 12))
                .param(keyId.toString().replace("-", "").repeat(2))
                .update();
        return keyId;
    }

    private void addAudit(UUID userId, String action, String resourceType, String resourceId) {
        jdbcClient
                .sql(
                        "INSERT INTO audit_logs (user_id, action, resource_type, resource_id, severity)"
                                + " VALUES (?, ?, ?, ?, 'INFO')")
                .param(userId)
                .param(action)
                .param(resourceType)
                .param(resourceId)
                .update();
    }

    private String termsVersionOf(UUID userId) {
        return jdbcClient
                .sql("SELECT terms_version FROM users WHERE id = ?")
                .param(userId)
                .query(String.class)
                .optional()
                .orElse(null);
    }

    private Instant termsAcceptedAtOf(UUID userId) {
        return jdbcClient
                .sql("SELECT terms_accepted_at FROM users WHERE id = ?")
                .param(userId)
                .query(Instant.class)
                .optional()
                .orElse(null);
    }

    private Long versionOf(UUID userId) {
        return jdbcClient
                .sql("SELECT version FROM users WHERE id = ?")
                .param(userId)
                .query(Long.class)
                .single();
    }

    private Instant revokedAtOf(UUID keyId) {
        return jdbcClient
                .sql("SELECT revoked_at FROM api_keys WHERE id = ?")
                .param(keyId)
                .query(Instant.class)
                .optional()
                .orElse(null);
    }

    private long countAudit(UUID userId, String action) {
        return jdbcClient
                .sql("SELECT count(*) FROM audit_logs WHERE user_id = ? AND action = ?")
                .param(userId)
                .param(action)
                .query(Long.class)
                .single();
    }
}
