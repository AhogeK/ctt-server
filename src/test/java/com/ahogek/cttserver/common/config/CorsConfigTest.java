package com.ahogek.cttserver.common.config;

import com.ahogek.cttserver.common.config.properties.SecurityProperties;

import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.mock.web.MockHttpServletRequest;
import org.springframework.web.cors.CorsConfiguration;
import org.springframework.web.cors.CorsConfigurationSource;

import java.util.List;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * Exact-origin CORS policy tests for the shared frontend and API origin.
 *
 * @author AhogeK [ahogek@gmail.com]
 * @since 2026-12-11
 */
@DisplayName("CorsConfig - Exact Origin Policy")
class CorsConfigTest {

    private static final String SITE = "https://ctt.ahogek.com";

    private static CorsConfiguration corsConfiguration() {
        SecurityProperties.Cors cors =
                new SecurityProperties.Cors(
                        List.of(SITE),
                        List.of(SITE),
                        List.of("GET", "POST"),
                        List.of("Content-Type", "X-XSRF-TOKEN"),
                        List.of("Authorization"),
                        true,
                        3600);
        SecurityProperties properties =
                new SecurityProperties(null, null, null, cors, null, null, null);
        CorsConfigurationSource source = new CorsConfig(properties).corsConfigurationSource();
        CorsConfiguration configuration =
                source.getCorsConfiguration(
                        new MockHttpServletRequest("GET", "/api/v1/config/public"));
        assertThat(configuration).isNotNull();
        return configuration;
    }

    @Test
    @DisplayName("Should allow only the exact deployed origin")
    void shouldAllowOnlyTheExactOrigin_whenTheFrontendCallsTheApi() {
        CorsConfiguration configuration = corsConfiguration();

        assertThat(configuration.checkOrigin(SITE)).isEqualTo(SITE);
        // Spring normalises one trailing slash; browsers never send one. The path, suffix,
        // subdomain and scheme variants below are different origins and stay rejected.
        assertThat(configuration.checkOrigin("https://ctt.ahogek.com/"))
                .isEqualTo("https://ctt.ahogek.com/");
        assertThat(configuration.checkOrigin("https://ctt.ahogek.com/ctt-server")).isNull();
        assertThat(configuration.checkOrigin("https://ctt.ahogek.com/ctt-server/")).isNull();
        assertThat(configuration.checkOrigin("https://ctt.ahogek.com.evil.example")).isNull();
        assertThat(configuration.checkOrigin("https://sub.ctt.ahogek.com")).isNull();
        assertThat(configuration.checkOrigin("http://ctt.ahogek.com")).isNull();
        assertThat(configuration.checkOrigin(null)).isNull();
        assertThat(configuration.checkHeaders(List.of("X-XSRF-TOKEN")))
                .containsExactly("X-XSRF-TOKEN");
    }
}
