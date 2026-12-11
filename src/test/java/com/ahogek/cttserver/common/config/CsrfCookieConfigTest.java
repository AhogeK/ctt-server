package com.ahogek.cttserver.common.config;

import jakarta.servlet.http.Cookie;

import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.mock.web.MockHttpServletRequest;
import org.springframework.mock.web.MockHttpServletResponse;
import org.springframework.security.web.csrf.CookieCsrfTokenRepository;
import org.springframework.security.web.csrf.DeferredCsrfToken;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * Configuration tests for the double-submit CSRF cookie shared with the root frontend.
 *
 * @author AhogeK [ahogek@gmail.com]
 * @since 2026-12-11
 */
@DisplayName("SecurityConfig - XSRF Cookie")
class CsrfCookieConfigTest {

    @Test
    @DisplayName("Should write a root-readable Secure SameSite XSRF cookie")
    void shouldWriteRootReadableSecureSameSiteCookie_whenTheHandlerResolvesTheToken() {
        CookieCsrfTokenRepository repository = SecurityConfig.csrfTokenRepository();
        MockHttpServletRequest request = new MockHttpServletRequest();
        MockHttpServletResponse response = new MockHttpServletResponse();
        DeferredCsrfToken deferredToken = repository.loadDeferredToken(request, response);

        new SecurityConfig.EagerCsrfTokenRequestHandler().handle(request, response, deferredToken);

        Cookie cookie = response.getCookie("XSRF-TOKEN");
        assertThat(cookie).isNotNull();
        assertThat(cookie.getValue()).isNotBlank();
        assertThat(cookie.getPath()).isEqualTo("/");
        assertThat(cookie.getSecure()).isTrue();
        assertThat(cookie.isHttpOnly()).isFalse();
        assertThat(cookie.getAttribute("SameSite")).isEqualTo("Strict");
    }
}
