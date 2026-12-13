package com.ahogek.cttserver.auth.filter;

import com.ahogek.cttserver.auth.infrastructure.security.PublicApiEndpointRegistry;
import com.ahogek.cttserver.auth.model.CurrentUser;
import com.ahogek.cttserver.common.config.properties.TermsProperties;
import com.ahogek.cttserver.common.exception.ErrorCode;
import com.ahogek.cttserver.common.response.ErrorResponse;
import com.ahogek.cttserver.common.response.RestApiResponse;
import com.ahogek.cttserver.user.enums.UserStatus;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletOutputStream;
import jakarta.servlet.WriteListener;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import org.jspecify.annotations.NonNull;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.security.core.context.SecurityContextHolder;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.util.Collections;
import java.util.Set;
import java.util.UUID;

import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.datatype.jsr310.JavaTimeModule;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

/** Unit tests for {@link TermsCheckFilter}. */
@DisplayName("TermsCheckFilter Tests")
class TermsCheckFilterTest {

    private TermsCheckFilter filter;
    private ObjectMapper objectMapper;
    private HttpServletRequest request;
    private HttpServletResponse response;
    private FilterChain filterChain;
    private ByteArrayOutputStream outputStream;

    @BeforeEach
    void setUp() throws IOException {
        TermsProperties termsProperties = mock(TermsProperties.class);
        PublicApiEndpointRegistry publicApiEndpointRegistry = mock(PublicApiEndpointRegistry.class);
        objectMapper = new ObjectMapper();
        objectMapper.registerModule(new JavaTimeModule());
        filter = new TermsCheckFilter(termsProperties, objectMapper, publicApiEndpointRegistry);

        request = mock(HttpServletRequest.class);
        response = mock(HttpServletResponse.class);
        filterChain = mock(FilterChain.class);
        outputStream = new ByteArrayOutputStream();

        when(response.getOutputStream()).thenReturn(new MockServletOutputStream(outputStream));
        when(termsProperties.termsAcceptPath()).thenReturn("/api/v1/auth/terms/accept");
        when(termsProperties.currentVersion()).thenReturn("1.0.0");
        when(publicApiEndpointRegistry.getPublicUrlSet()).thenReturn(Set.of("/api/v1/auth/login"));
    }

    @AfterEach
    void tearDown() {
        SecurityContextHolder.clearContext();
    }

    @Test
    @DisplayName("Should pass when the authenticated terms version matches")
    void shouldPass_whenTermsVersionMatches() throws Exception {
        authenticate("1.0.0", CurrentUser.AuthenticationType.WEB_SESSION);
        when(request.getServletPath()).thenReturn("/api/v1/protected/resource");

        filter.doFilterInternal(request, response, filterChain);

        verify(filterChain).doFilter(request, response);
        verify(response, never()).setStatus(any(Integer.class));
    }

    @Test
    @DisplayName("Should block a missing terms claim even when the header has extra whitespace")
    void shouldBlock_whenTermsVersionMissing() throws Exception {
        authenticate(null, CurrentUser.AuthenticationType.WEB_SESSION);
        when(request.getServletPath()).thenReturn("/api/v1/protected/resource");
        when(request.getHeader("Authorization")).thenReturn("Bearer  valid.jwt.token");

        filter.doFilterInternal(request, response, filterChain);

        assertForbidden();
    }

    @Test
    @DisplayName("Should block a blank terms claim")
    void shouldBlock_whenTermsVersionBlank() throws Exception {
        authenticate("", CurrentUser.AuthenticationType.WEB_SESSION);
        when(request.getServletPath()).thenReturn("/api/v1/protected/resource");

        filter.doFilterInternal(request, response, filterChain);

        assertForbidden();
    }

    @Test
    @DisplayName("Should block an outdated terms version")
    void shouldBlock_whenTermsVersionOutdated() throws Exception {
        authenticate("0.9.0", CurrentUser.AuthenticationType.WEB_SESSION);
        when(request.getServletPath()).thenReturn("/api/v1/protected/resource");

        filter.doFilterInternal(request, response, filterChain);

        assertForbidden();
    }

    @Test
    @DisplayName("Should pass API-key principals without a JWT terms claim")
    void shouldPass_whenApiKeyPrincipal() throws Exception {
        authenticate(null, CurrentUser.AuthenticationType.API_KEY);
        when(request.getServletPath()).thenReturn("/api/v1/protected/resource");

        filter.doFilterInternal(request, response, filterChain);

        verify(filterChain).doFilter(request, response);
        verify(response, never()).setStatus(any(Integer.class));
    }

    @Test
    @DisplayName("Should pass when no authentication is present")
    void shouldPass_whenNoAuthentication() throws Exception {
        SecurityContextHolder.clearContext();
        when(request.getServletPath()).thenReturn("/api/v1/protected/resource");

        filter.doFilterInternal(request, response, filterChain);

        verify(filterChain).doFilter(request, response);
        verify(response, never()).setStatus(any(Integer.class));
    }

    @Test
    @DisplayName("Should skip the filter for the terms accept endpoint")
    void shouldSkip_whenTermsAcceptEndpoint() {
        when(request.getServletPath()).thenReturn("/api/v1/auth/terms/accept");

        assertThat(filter.shouldNotFilter(request)).isTrue();
    }

    @Test
    @DisplayName("Should skip the filter for operational endpoints")
    void shouldSkip_whenOperationalEndpoint() {
        assertThat(filter.shouldNotFilter(requestWithPath("/actuator/health"))).isTrue();
        assertThat(filter.shouldNotFilter(requestWithPath("/error"))).isTrue();
        assertThat(filter.shouldNotFilter(requestWithPath("/swagger-ui/index.html"))).isTrue();
        assertThat(filter.shouldNotFilter(requestWithPath("/v3/api-docs/swagger-config"))).isTrue();
    }

    @Test
    @DisplayName("Should not skip the filter for protected endpoints")
    void shouldNotSkip_whenProtectedEndpoint() {
        assertThat(filter.shouldNotFilter(requestWithPath("/api/v1/protected/resource"))).isFalse();
    }

    private HttpServletRequest requestWithPath(String path) {
        HttpServletRequest target = mock(HttpServletRequest.class);
        when(target.getServletPath()).thenReturn(path);
        return target;
    }

    private void authenticate(String termsVersion, CurrentUser.AuthenticationType authType) {
        CurrentUser user =
                new CurrentUser(
                        UUID.randomUUID(),
                        "user@test.example",
                        UserStatus.ACTIVE,
                        Collections.emptySet(),
                        authType,
                        null,
                        termsVersion);
        SecurityContextHolder.getContext()
                .setAuthentication(
                        new UsernamePasswordAuthenticationToken(
                                user, "raw-token-not-decoded", Collections.emptyList()));
    }

    private void assertForbidden() throws Exception {
        verify(response).setStatus(HttpServletResponse.SC_FORBIDDEN);
        verify(response).setContentType("application/json");
        verify(filterChain, never()).doFilter(request, response);

        RestApiResponse<ErrorResponse> apiResponse =
                objectMapper.readValue(
                        outputStream.toString(),
                        objectMapper
                                .getTypeFactory()
                                .constructParametricType(
                                        RestApiResponse.class, ErrorResponse.class));
        assertThat(apiResponse.success()).isFalse();
        assertThat(apiResponse.data().code()).isEqualTo(ErrorCode.AUTH_019.name());
        assertThat(apiResponse.data().httpStatus()).isEqualTo(403);
    }

    private static class MockServletOutputStream extends ServletOutputStream {

        private final ByteArrayOutputStream outputStream;

        MockServletOutputStream(ByteArrayOutputStream outputStream) {
            this.outputStream = outputStream;
        }

        @Override
        public void write(int b) {
            outputStream.write(b);
        }

        @Override
        public void write(byte @NonNull [] b) throws IOException {
            outputStream.write(b);
        }

        @Override
        public void write(byte @NonNull [] b, int off, int len) {
            outputStream.write(b, off, len);
        }

        @Override
        public boolean isReady() {
            return true;
        }

        @Override
        public void setWriteListener(WriteListener writeListener) {}
    }
}
