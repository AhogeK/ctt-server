package com.ahogek.cttserver.auth.filter;

import com.ahogek.cttserver.auth.infrastructure.security.PublicApiEndpointRegistry;
import com.ahogek.cttserver.auth.model.CurrentUser;
import com.ahogek.cttserver.common.config.properties.TermsProperties;
import com.ahogek.cttserver.common.context.TraceIds;
import com.ahogek.cttserver.common.exception.ErrorCode;
import com.ahogek.cttserver.common.response.ErrorResponse;
import com.ahogek.cttserver.common.response.RestApiResponse;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.http.MediaType;
import org.springframework.security.core.Authentication;
import org.springframework.security.core.context.SecurityContextHolder;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.Set;

import com.fasterxml.jackson.databind.ObjectMapper;

/**
 * Checks the accepted terms version carried by an authenticated web-session token.
 *
 * <p>The value is read from the authenticated {@link CurrentUser}, populated by the JWT converter.
 * Re-parsing the raw {@code Authorization} header would allow a whitespace variant that the bearer
 * resolver accepts but this filter fails to decode. API-key principals are intentionally exempt:
 * they were minted after consent and are revoked by the backfill when their owner's consent was
 * implicit.
 *
 * @author AhogeK
 * @since 2026-05-03
 */
@Component
public class TermsCheckFilter extends OncePerRequestFilter {

    private static final Logger log = LoggerFactory.getLogger(TermsCheckFilter.class);

    private static final Set<String> SKIP_PREFIXES =
            Set.of("/error", "/actuator/", "/swagger-ui/", "/v3/api-docs/");

    private final TermsProperties termsProperties;
    private final ObjectMapper objectMapper;
    private final PublicApiEndpointRegistry publicApiEndpointRegistry;

    public TermsCheckFilter(
            TermsProperties termsProperties,
            ObjectMapper objectMapper,
            PublicApiEndpointRegistry publicApiEndpointRegistry) {
        this.termsProperties = termsProperties;
        this.objectMapper = objectMapper;
        this.publicApiEndpointRegistry = publicApiEndpointRegistry;
    }

    @Override
    protected void doFilterInternal(
            HttpServletRequest request, HttpServletResponse response, FilterChain chain)
            throws ServletException, IOException {

        Authentication authentication = SecurityContextHolder.getContext().getAuthentication();

        if (authentication == null || !authentication.isAuthenticated()) {
            chain.doFilter(request, response);
            return;
        }

        String currentVersion = termsProperties.currentVersion();
        if (currentVersion == null || currentVersion.isBlank()) {
            chain.doFilter(request, response);
            return;
        }

        if (!(authentication.getPrincipal() instanceof CurrentUser user)
                || user.authType() != CurrentUser.AuthenticationType.WEB_SESSION) {
            chain.doFilter(request, response);
            return;
        }

        String termsVersion = user.termsVersion();
        if (termsVersion == null || termsVersion.isBlank()) {
            log.warn(
                    "Terms version missing for user {}: expected={}, uri={}",
                    user.id(),
                    currentVersion,
                    requestPath(request));
            writeForbiddenResponse(response);
            return;
        }

        if (!termsVersion.equals(currentVersion)) {
            log.warn(
                    "Terms version mismatch for user {}: expected={}, actual={}, uri={}",
                    user.id(),
                    currentVersion,
                    termsVersion,
                    requestPath(request));
            writeForbiddenResponse(response);
            return;
        }

        chain.doFilter(request, response);
    }

    @Override
    protected boolean shouldNotFilter(HttpServletRequest request) {
        String path = requestPath(request);

        if (path.equals(termsProperties.termsAcceptPath())) {
            return true;
        }

        for (String prefix : SKIP_PREFIXES) {
            if (path.startsWith(prefix)) {
                return true;
            }
        }

        return publicApiEndpointRegistry.getPublicUrlSet().stream()
                .anyMatch(
                        pattern -> {
                            String base = pattern.replace("/**", "");
                            return path.equals(base) || path.startsWith(base + "/");
                        });
    }

    private String requestPath(HttpServletRequest request) {
        String servletPath = request.getServletPath();
        if (servletPath != null && !servletPath.isBlank()) {
            return servletPath;
        }
        String uri = request.getRequestURI();
        String contextPath = request.getContextPath();
        if (contextPath != null && !contextPath.isBlank() && uri.startsWith(contextPath)) {
            return uri.substring(contextPath.length());
        }
        return uri;
    }

    private void writeForbiddenResponse(HttpServletResponse response) throws IOException {
        response.setStatus(HttpServletResponse.SC_FORBIDDEN);
        response.setContentType(MediaType.APPLICATION_JSON_VALUE);
        response.setCharacterEncoding(StandardCharsets.UTF_8.name());

        String traceId = TraceIds.current();
        ErrorResponse errorResponse = ErrorResponse.of(ErrorCode.AUTH_019).withTraceId(traceId);
        RestApiResponse<ErrorResponse> apiResponse =
                RestApiResponse.error(ErrorCode.AUTH_019.message(), errorResponse);

        objectMapper.writeValue(response.getOutputStream(), apiResponse);
    }
}
