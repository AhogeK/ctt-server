package com.ahogek.cttserver.auth.config;

import com.ahogek.cttserver.common.config.properties.SecurityProperties;

import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.boot.context.properties.bind.Binder;
import org.springframework.mock.env.MockEnvironment;
import org.springframework.security.oauth2.jose.jws.MacAlgorithm;
import org.springframework.security.oauth2.jwt.JwsHeader;
import org.springframework.security.oauth2.jwt.Jwt;
import org.springframework.security.oauth2.jwt.JwtClaimsSet;
import org.springframework.security.oauth2.jwt.JwtDecoder;
import org.springframework.security.oauth2.jwt.JwtEncoder;
import org.springframework.security.oauth2.jwt.JwtEncoderParameters;
import org.springframework.security.oauth2.jwt.JwtException;

import java.time.Duration;
import java.time.Instant;
import java.util.UUID;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.when;

@DisplayName("JWT key rotation")
class JwtKeyRotationTest {

    private static final String ISSUER = "ctt-identity-provider";
    private static final String CURRENT_KEY = "current-signing-key-with-at-least-32-bytes";
    private static final String PREVIOUS_KEY =
            "previous-signing-key-with-at-least-32-bytes"; // gitleaks:allow synthetic rotation
    // fixture
    private static final String SUBJECT = UUID.randomUUID().toString();

    @Test
    @DisplayName("Should accept a token signed with the current key during overlap")
    void shouldAcceptCurrentKeyToken_whenPreviousKeyConfigured() {
        String token = token(encoder(CURRENT_KEY), Instant.now().plus(Duration.ofMinutes(5)));

        Jwt decoded = decoder(CURRENT_KEY, PREVIOUS_KEY).decode(token);

        assertThat(decoded.getSubject()).isEqualTo(SUBJECT);
    }

    @Test
    @DisplayName("Should accept a token signed with the previous key during overlap")
    void shouldAcceptPreviousKeyToken_whenOverlapIsConfigured() {
        String token = token(encoder(PREVIOUS_KEY), Instant.now().plus(Duration.ofMinutes(5)));

        Jwt decoded = decoder(CURRENT_KEY, PREVIOUS_KEY).decode(token);

        assertThat(decoded.getSubject()).isEqualTo(SUBJECT);
    }

    @Test
    @DisplayName("Should reject a previous-key token when no overlap key is configured")
    void shouldRejectPreviousKeyToken_whenNoPreviousKeyConfigured() {
        String token = token(encoder(PREVIOUS_KEY), Instant.now().plus(Duration.ofMinutes(5)));

        assertThatThrownBy(() -> decoder(CURRENT_KEY, null).decode(token))
                .isInstanceOf(JwtException.class);
    }

    @Test
    @DisplayName("Should reject an expired previous-key token after the overlap window")
    void shouldRejectExpiredPreviousKeyToken_whenOverlapWindowElapsed() {
        String token = token(encoder(PREVIOUS_KEY), Instant.now().minus(Duration.ofMinutes(10)));

        assertThatThrownBy(() -> decoder(CURRENT_KEY, PREVIOUS_KEY).decode(token))
                .isInstanceOf(JwtException.class)
                .hasMessageContaining("expired");
    }

    @Test
    @DisplayName("Should reject a short previous signing key at configuration time")
    void shouldRejectShortPreviousKey_whenConfigurationIsBound() {
        assertThatThrownBy(() -> jwtProperties(CURRENT_KEY, "short"))
                .hasStackTraceContaining("previous JWT key must be at least 32 characters");
    }

    @Test
    @DisplayName("Should ignore a blank previous signing key")
    void shouldIgnoreBlankPreviousKey_whenConfigurationIsBound() {
        assertThat(jwtProperties(CURRENT_KEY, "   ").previousSecretKey()).isBlank();

        String token = token(encoder(PREVIOUS_KEY), Instant.now().plus(Duration.ofMinutes(5)));

        assertThatThrownBy(() -> decoder(CURRENT_KEY, "   ").decode(token))
                .isInstanceOf(JwtException.class);
    }

    private JwtEncoder encoder(String secretKey) {
        return new JwtConfig(properties(jwtProperties(secretKey, null))).jwtEncoder();
    }

    private JwtDecoder decoder(String secretKey, String previousSecretKey) {
        return new JwtConfig(properties(jwtProperties(secretKey, previousSecretKey))).jwtDecoder();
    }

    private SecurityProperties properties(SecurityProperties.JwtProperties jwt) {
        SecurityProperties properties = mock(SecurityProperties.class);
        when(properties.jwt()).thenReturn(jwt);
        return properties;
    }

    private SecurityProperties.JwtProperties jwtProperties(String secretKey, String previous) {
        MockEnvironment environment = new MockEnvironment();
        environment.setProperty("ctt.security.jwt.secret-key", secretKey);
        environment.setProperty("ctt.security.jwt.issuer", ISSUER);
        environment.setProperty("ctt.security.jwt.access-token-ttl", "15m");
        environment.setProperty("ctt.security.jwt.refresh-token-ttl-plugin", "14d");
        environment.setProperty("ctt.security.jwt.refresh-token-ttl-web", "30d");
        if (previous != null) {
            environment.setProperty("ctt.security.jwt.previous-secret-key", previous);
        }
        return Binder.get(environment)
                .bind("ctt.security.jwt", SecurityProperties.JwtProperties.class)
                .orElseThrow(() -> new IllegalStateException("missing JWT configuration"));
    }

    private String token(JwtEncoder encoder, Instant expiresAt) {
        JwtClaimsSet claims =
                JwtClaimsSet.builder()
                        .issuer(ISSUER)
                        .subject(SUBJECT)
                        .issuedAt(expiresAt.minus(Duration.ofMinutes(5)))
                        .expiresAt(expiresAt)
                        .build();
        JwsHeader header = JwsHeader.with(MacAlgorithm.HS256).build();
        return encoder.encode(JwtEncoderParameters.from(header, claims)).getTokenValue();
    }
}
