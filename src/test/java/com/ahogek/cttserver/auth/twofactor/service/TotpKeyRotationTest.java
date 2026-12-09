package com.ahogek.cttserver.auth.twofactor.service;

import com.ahogek.cttserver.common.config.properties.TwoFactorProperties;

import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.boot.context.properties.bind.Binder;
import org.springframework.mock.env.MockEnvironment;

import java.nio.charset.StandardCharsets;
import java.util.Base64;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

@DisplayName("TOTP key rotation")
class TotpKeyRotationTest {

    private static final String CURRENT_KEY = key("0123456789abcdef0123456789abcdef");
    private static final String PREVIOUS_KEY = key("fedcba9876543210fedcba9876543210");
    private static final String SECRET =
            "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"; // gitleaks:allow synthetic TOTP fixture

    @Test
    @DisplayName("Should decrypt a secret encrypted with the current key")
    void shouldDecryptWithCurrentKey_whenPreviousKeyConfigured() {
        TotpSecretCipher cipher = cipher(CURRENT_KEY, PREVIOUS_KEY);

        assertThat(cipher.decrypt(cipher.encrypt(SECRET))).isEqualTo(SECRET);
    }

    @Test
    @DisplayName("Should decrypt a secret encrypted with the previous key during overlap")
    void shouldDecryptWithPreviousKey_whenOverlapIsConfigured() {
        String stored = cipher(PREVIOUS_KEY, null).encrypt(SECRET);

        assertThat(cipher(CURRENT_KEY, PREVIOUS_KEY).decrypt(stored)).isEqualTo(SECRET);
    }

    @Test
    @DisplayName("Should reject a previous-key secret when no overlap key is configured")
    void shouldRejectPreviousKeySecret_whenNoPreviousKeyConfigured() {
        String stored = cipher(PREVIOUS_KEY, null).encrypt(SECRET);

        assertThatThrownBy(() -> cipher(CURRENT_KEY, null).decrypt(stored))
                .isInstanceOf(IllegalArgumentException.class);
    }

    @Test
    @DisplayName("Should accept a missing previous key as the steady state")
    void shouldAcceptMissingPreviousKey_whenConfigurationIsBound() {
        assertThat(properties(CURRENT_KEY, null)).isNotNull();
    }

    @Test
    @DisplayName("Should reject a malformed previous key at configuration time")
    void shouldRejectMalformedPreviousKey_whenConfigurationIsBound() {
        assertThatThrownBy(() -> properties(CURRENT_KEY, "not-base64"))
                .hasStackTraceContaining("previous TOTP encryption key must be valid base64");
    }

    @Test
    @DisplayName("Should ignore a blank previous encryption key")
    void shouldIgnoreBlankPreviousKey_whenConfigurationIsBound() {
        assertThat(properties(CURRENT_KEY, "   ")).isNotNull();

        String stored = cipher(PREVIOUS_KEY, null).encrypt(SECRET);

        assertThatThrownBy(() -> cipher(CURRENT_KEY, "   ").decrypt(stored))
                .isInstanceOf(IllegalArgumentException.class);
    }

    @Test
    @DisplayName("Should reject a short previous key at configuration time")
    void shouldRejectShortPreviousKey_whenConfigurationIsBound() {
        assertThatThrownBy(() -> properties(CURRENT_KEY, key("short")))
                .hasStackTraceContaining("previous TOTP encryption key must decode to 32 bytes");
    }

    private static String key(String value) {
        return Base64.getEncoder().encodeToString(value.getBytes(StandardCharsets.UTF_8));
    }

    private TotpSecretCipher cipher(String encryptionKey, String previousEncryptionKey) {
        return new TotpSecretCipher(properties(encryptionKey, previousEncryptionKey));
    }

    private TwoFactorProperties properties(String encryptionKey, String previousEncryptionKey) {
        MockEnvironment environment = new MockEnvironment();
        environment.setProperty("ctt.security.two-factor.issuer", "Code Time Tracker");
        environment.setProperty("ctt.security.two-factor.encryption-key", encryptionKey);
        environment.setProperty("ctt.security.two-factor.digits", "6");
        environment.setProperty("ctt.security.two-factor.period-seconds", "30");
        environment.setProperty("ctt.security.two-factor.window-steps", "1");
        environment.setProperty("ctt.security.two-factor.pending-setup-ttl", "10m");
        environment.setProperty("ctt.security.two-factor.challenge-ttl", "5m");
        environment.setProperty("ctt.security.two-factor.recent-authentication-window", "10m");
        environment.setProperty("ctt.security.two-factor.recovery-code-count", "10");
        if (previousEncryptionKey != null) {
            environment.setProperty(
                    "ctt.security.two-factor.previous-encryption-key", previousEncryptionKey);
        }
        return Binder.get(environment)
                .bind("ctt.security.two-factor", TwoFactorProperties.class)
                .orElseThrow(() -> new IllegalStateException("missing two-factor configuration"));
    }
}
