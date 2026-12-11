package com.ahogek.cttserver.auth;

import com.ahogek.cttserver.auth.captcha.CaptchaService;
import com.ahogek.cttserver.auth.dto.ForgotPasswordRequest;
import com.ahogek.cttserver.auth.dto.LoginChallengeResponse;
import com.ahogek.cttserver.auth.dto.LoginOutcome;
import com.ahogek.cttserver.auth.dto.LoginRequest;
import com.ahogek.cttserver.auth.dto.LoginResponse;
import com.ahogek.cttserver.auth.dto.LoginTwoFactorRequest;
import com.ahogek.cttserver.auth.dto.PasswordResetRequest;
import com.ahogek.cttserver.auth.dto.RefreshTokenRequest;
import com.ahogek.cttserver.auth.dto.ResetPasswordRequest;
import com.ahogek.cttserver.auth.dto.UserRegisterRequest;
import com.ahogek.cttserver.auth.model.CurrentUser;
import com.ahogek.cttserver.auth.service.LogoutService;
import com.ahogek.cttserver.auth.service.PasswordResetService;
import com.ahogek.cttserver.auth.service.TokenRefreshService;
import com.ahogek.cttserver.auth.service.UserLoginService;
import com.ahogek.cttserver.auth.twofactor.service.LoginTwoFactorService;
import com.ahogek.cttserver.auth.util.CookieHelper;
import com.ahogek.cttserver.common.config.properties.SecurityProperties;
import com.ahogek.cttserver.common.context.RequestContext;
import com.ahogek.cttserver.common.context.RequestInfo;
import com.ahogek.cttserver.common.exception.ConflictException;
import com.ahogek.cttserver.common.exception.ErrorCode;
import com.ahogek.cttserver.common.exception.UnauthorizedException;
import com.ahogek.cttserver.common.exception.ValidationException;
import com.ahogek.cttserver.common.ratelimit.RateLimit;
import com.ahogek.cttserver.common.ratelimit.RateLimitType;
import com.ahogek.cttserver.common.response.EmptyResponse;
import com.ahogek.cttserver.common.response.ErrorResponse;
import com.ahogek.cttserver.common.response.RestApiResponse;
import com.ahogek.cttserver.common.security.annotation.PublicApi;
import com.ahogek.cttserver.user.service.UserService;

import jakarta.servlet.http.Cookie;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import jakarta.validation.Valid;

import org.springframework.http.HttpHeaders;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.media.Content;
import io.swagger.v3.oas.annotations.media.ExampleObject;
import io.swagger.v3.oas.annotations.media.Schema;
import io.swagger.v3.oas.annotations.responses.ApiResponse;
import io.swagger.v3.oas.annotations.responses.ApiResponses;
import io.swagger.v3.oas.annotations.security.SecurityRequirement;
import io.swagger.v3.oas.annotations.tags.Tag;

/**
 * Authentication REST controller.
 *
 * <p>Thin controller responsible only for:
 *
 * <ul>
 *   <li>Protocol conversion (HTTP to Java objects)
 *   <li>DTO syntax validation via {@code @Valid}
 *   <li>Delegating to application service layer
 * </ul>
 *
 * <p>All business logic and domain rules are handled by application services.
 *
 * @author AhogeK [ahogek@gmail.com]
 * @since 2026-03-16
 */
@Tag(
        name = "Authentication",
        description = "User authentication endpoints for registration and login")
@RestController
@RequestMapping("/api/v1/auth")
public class AuthController {

    private final UserService userService;
    private final UserLoginService userLoginService;
    private final LoginTwoFactorService loginTwoFactorService;
    private final TokenRefreshService tokenRefreshService;
    private final LogoutService logoutService;
    private final PasswordResetService passwordResetService;
    private final CaptchaService captchaService;
    private final SecurityProperties securityProperties;

    public AuthController(
            UserService userService,
            UserLoginService userLoginService,
            TokenRefreshService tokenRefreshService,
            LogoutService logoutService,
            PasswordResetService passwordResetService,
            CaptchaService captchaService,
            LoginTwoFactorService loginTwoFactorService,
            SecurityProperties securityProperties) {
        this.userService = userService;
        this.userLoginService = userLoginService;
        this.tokenRefreshService = tokenRefreshService;
        this.logoutService = logoutService;
        this.passwordResetService = passwordResetService;
        this.captchaService = captchaService;
        this.loginTwoFactorService = loginTwoFactorService;
        this.securityProperties = securityProperties;
    }

    private String refreshTokenPath() {
        return securityProperties.cookie().refreshTokenPath();
    }

    /**
     * User registration endpoint.
     *
     * <p>Two-layer validation:
     *
     * <ol>
     *   <li>Syntax validation: {@code @Valid} triggers JSR-380 validation on DTO
     *   <li>Semantic validation: {@link UserService} validates domain rules
     * </ol>
     *
     * @param request the registration request (validated)
     * @return success response
     */
    @Operation(
            summary = "Register new user",
            description =
                    "User registration endpoint with two-layer validation: "
                            + "syntax validation via @Valid on DTO, and semantic validation by UserService for domain rules")
    @ApiResponses(
            value = {
                @ApiResponse(
                        responseCode = "200",
                        description = "User registered successfully",
                        content =
                                @Content(schema = @Schema(implementation = RestApiResponse.class))),
                @ApiResponse(
                        responseCode = "400",
                        description = "Validation error - COMMON_003: Invalid request parameters",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "validation-error",
                                                        summary = "Field validation failure",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "COMMON_003",
                                                                  "message": "Invalid request parameters",
                                                                  "details": [
                                                                    {
                                                                      "field": "email",
                                                                      "message": "Invalid email format"
                                                                    }
                                                                  ],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 400,
                                                                  "timestamp": "2026-04-10T03:23:12Z"
                                                                }"""))),
                @ApiResponse(
                        responseCode = "409",
                        description = "Email already exists - USER_001: Email already registered",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "email-already-exists",
                                                        summary = "Email already registered",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "USER_001",
                                                                  "message": "Email already registered",
                                                                  "details": [],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 409,
                                                                  "timestamp": "2026-04-10T03:23:12Z"
                                                                }""")))
            })
    @PublicApi(reason = "User registration endpoint - Tier 1 public API")
    @RateLimit(limit = 60, windowSeconds = 3600)
    @PostMapping("/register")
    public ResponseEntity<RestApiResponse<EmptyResponse>> register(
            @Valid @RequestBody UserRegisterRequest request) {

        captchaService.verifyCaptcha(request.captchaToken());
        userService.registerUser(request);

        return ResponseEntity.ok(
                RestApiResponse.ok(EmptyResponse.ok("User registered successfully")));
    }

    /**
     * User login endpoint.
     *
     * <p>Authenticates user credentials and returns JWT tokens for session management.
     *
     * <p>Security mechanisms:
     *
     * <ul>
     *   <li>Rate limiting: 30 requests per hour per IP address
     *   <li>Input validation: {@code @Valid} triggers JSR-380 validation on DTO
     *   <li>Audit logging: Login attempts automatically logged via AuditLogService
     *   <li>IP/User-Agent extraction: Automatically handled by RequestContext
     * </ul>
     *
     * @param request the login request containing email and password (validated)
     * @return response containing JWT access token and refresh token
     */
    @Operation(
            summary = "User login",
            description =
                    "User login endpoint that authenticates credentials and returns JWT tokens for session management. "
                            + "Security mechanisms include rate limiting (30/hour per IP), input validation, audit logging, "
                            + "and automatic IP/User-Agent extraction")
    @ApiResponses(
            value = {
                @ApiResponse(
                        responseCode = "200",
                        description =
                                "Login successful - returns JWT access token and refresh token",
                        content =
                                @Content(schema = @Schema(implementation = RestApiResponse.class))),
                @ApiResponse(
                        responseCode = "400",
                        description = "Validation error - COMMON_003: Invalid request parameters",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "validation-error",
                                                        summary = "Field validation failure",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "COMMON_003",
                                                                  "message": "Invalid request parameters",
                                                                  "details": [
                                                                    {
                                                                      "field": "email",
                                                                      "message": "Invalid email format"
                                                                    }
                                                                  ],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 400,
                                                                  "timestamp": "2026-04-10T03:23:12Z"
                                                                }"""))),
                @ApiResponse(
                        responseCode = "401",
                        description =
                                "Invalid credentials - AUTH_001: Authentication failed due to wrong email/password",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "invalid-credentials",
                                                        summary = "Wrong email or password",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "AUTH_001",
                                                                  "message": "Authentication failed",
                                                                  "details": [],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 401,
                                                                  "timestamp": "2026-04-10T03:23:12Z"
                                                                }""")))
            })
    @PublicApi(reason = "User login endpoint - Tier 1 public API")
    @RateLimit(limit = 30, windowSeconds = 3600)
    @PostMapping("/login")
    public ResponseEntity<RestApiResponse<?>> login(
            @Valid @RequestBody LoginRequest request, HttpServletResponse httpResponse) {

        captchaService.verifyCaptcha(request.captchaToken());
        LoginOutcome outcome = userLoginService.loginWithTwoFactor(request);

        if (outcome instanceof LoginOutcome.Challenge challenge) {
            LoginChallengeResponse body = challenge.challenge();
            return ResponseEntity.status(HttpStatus.ACCEPTED).body(RestApiResponse.ok(body));
        }

        LoginResponse response = ((LoginOutcome.Success) outcome).response();
        CookieHelper.addCookiesToResponse(
                httpResponse, response.accessToken(), response.refreshToken(), refreshTokenPath());

        return ResponseEntity.ok()
                .header(HttpHeaders.AUTHORIZATION, "Bearer " + response.accessToken())
                .body(RestApiResponse.ok(response));
    }

    @Operation(
            summary = "Complete a two-factor login",
            description = "Verifies a TOTP code or an unused recovery code and issues tokens.")
    @ApiResponses(
            value = {
                @ApiResponse(
                        responseCode = "200",
                        description = "Tokens issued",
                        content =
                                @Content(schema = @Schema(implementation = RestApiResponse.class))),
                @ApiResponse(
                        responseCode = "401",
                        description = "Invalid code or expired challenge - AUTH_026/AUTH_027",
                        content = @Content(schema = @Schema(implementation = ErrorResponse.class))),
                @ApiResponse(
                        responseCode = "429",
                        description = "Too many attempts - RATE_LIMIT_001",
                        content = @Content(schema = @Schema(implementation = ErrorResponse.class)))
            })
    @PublicApi(reason = "Second-factor login completion")
    @RateLimit(type = RateLimitType.IP, limit = 10, windowSeconds = 300)
    @PostMapping("/login/2fa")
    public ResponseEntity<RestApiResponse<LoginResponse>> loginTwoFactor(
            @Valid @RequestBody LoginTwoFactorRequest request, HttpServletResponse httpResponse) {
        LoginResponse response =
                loginTwoFactorService.complete(request.challengeToken(), request.code());
        CookieHelper.addCookiesToResponse(
                httpResponse, response.accessToken(), response.refreshToken(), refreshTokenPath());
        return ResponseEntity.ok()
                .header(HttpHeaders.AUTHORIZATION, "Bearer " + response.accessToken())
                .body(RestApiResponse.ok(response));
    }

    /**
     * Token refresh endpoint.
     *
     * <p>Refreshes access token using refresh token with rotation mechanism.
     *
     * <p>The refresh token is read from the httpOnly cookie first, then from the request body. When
     * the cookie carries a token, the body may be omitted entirely.
     *
     * <p>Security mechanisms:
     *
     * <ul>
     *   <li>Rate limiting: 120 requests per hour per IP address
     *   <li>Token rotation: Old refresh token invalidated, new one issued
     *   <li>IP/User-Agent extraction: Passed to service for audit logging
     * </ul>
     *
     * @param request the optional refresh token request
     * @param httpRequest the HTTP request for cookie, IP and User-Agent extraction
     * @return response containing new JWT access token and refresh token
     */
    @Operation(
            summary = "Refresh access token",
            description =
                    "Token refresh endpoint that rotates refresh tokens and issues new access tokens. "
                            + "The refresh token is read from the httpOnly cookie first and from the "
                            + "request body as a fallback; when the cookie is present the body may be "
                            + "omitted. Security mechanisms include rate limiting (120/hour per IP), "
                            + "token rotation, and automatic IP/User-Agent extraction for audit logging")
    @ApiResponses(
            value = {
                @ApiResponse(
                        responseCode = "200",
                        description =
                                "Token refresh successful - returns new JWT access token and refresh token",
                        content =
                                @Content(schema = @Schema(implementation = RestApiResponse.class))),
                @ApiResponse(
                        responseCode = "400",
                        description =
                                "COMMON_003: Neither the request body nor the refresh-token cookie supplied a token",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "missing-token",
                                                        summary =
                                                                "No refresh token in the body or cookie",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "COMMON_003",
                                                                  "message": "Refresh token is required",
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 400,
                                                                  "timestamp": "2026-04-10T03:23:12Z"
                                                                }"""))),
                @ApiResponse(
                        responseCode = "401",
                        description =
                                "Business validation error - AUTH_003: Token invalid/expired/revoked (checked in service layer)",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "token-invalid",
                                                        summary =
                                                                "Invalid or expired refresh token",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "AUTH_003",
                                                                  "message": "Token invalid or expired",
                                                                  "details": [],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 401,
                                                                  "timestamp": "2026-04-10T03:23:12Z"
                                                                }""")))
            })
    @PublicApi(reason = "Token refresh endpoint - Tier 1 public API")
    @RateLimit(limit = 120, windowSeconds = 3600)
    @PostMapping("/refresh")
    public ResponseEntity<RestApiResponse<LoginResponse>> refresh(
            @Valid @RequestBody(required = false) RefreshTokenRequest request,
            HttpServletRequest httpRequest,
            HttpServletResponse httpResponse) {

        String refreshToken = readRefreshToken(httpRequest, request);
        if (refreshToken == null || refreshToken.isBlank()) {
            throw new ValidationException(ErrorCode.COMMON_003, "Refresh token is required");
        }
        LoginResponse response = tokenRefreshService.refresh(refreshToken);

        CookieHelper.addCookiesToResponse(
                httpResponse, response.accessToken(), response.refreshToken(), refreshTokenPath());

        return ResponseEntity.ok()
                .header(HttpHeaders.AUTHORIZATION, "Bearer " + response.accessToken())
                .body(RestApiResponse.ok(response));
    }

    /**
     * Global logout (Kill Switch). Revokes all active sessions for current user.
     *
     * <p>Protected endpoint: requires valid JWT. Uses USER_ID rate limiting to prevent abuse.
     *
     * @param currentUser current authenticated user (auto-injected by Spring Security)
     * @return success response
     */
    @Operation(
            summary = "Global logout (Kill Switch)",
            description =
                    "Revokes all active sessions for the current authenticated user. "
                            + "Protected endpoint requiring valid JWT authentication. "
                            + "Uses USER_ID rate limiting (5/minute) to prevent abuse.")
    @ApiResponses(
            value = {
                @ApiResponse(
                        responseCode = "200",
                        description = "All sessions revoked successfully",
                        content =
                                @Content(schema = @Schema(implementation = RestApiResponse.class))),
                @ApiResponse(
                        responseCode = "401",
                        description = "Unauthorized - AUTH_002: Invalid or expired JWT token",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "invalid-jwt",
                                                        summary = "Invalid or expired JWT",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "AUTH_002",
                                                                  "message": "Invalid or expired JWT token",
                                                                  "details": [],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 401,
                                                                  "timestamp": "2026-04-10T03:23:12Z"
                                                                }"""))),
                @ApiResponse(
                        responseCode = "429",
                        description = "Rate limit exceeded - COMMON_002: Too many logout requests",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "rate-limited",
                                                        summary = "Too many requests",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "COMMON_002",
                                                                  "message": "Rate limit exceeded",
                                                                  "details": [],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 429,
                                                                  "timestamp": "2026-04-10T03:23:12Z",
                                                                  "retryAfter": "2026-04-10T03:33:12Z"
                                                                }""")))
            })
    @SecurityRequirement(name = "bearerAuth")
    @RateLimit(type = RateLimitType.USER, limit = 5, windowSeconds = 60)
    @PostMapping("/logout-all")
    public ResponseEntity<RestApiResponse<EmptyResponse>> logoutAll(
            @AuthenticationPrincipal CurrentUser currentUser) {

        logoutService.logoutAll(currentUser.id());

        return ResponseEntity.ok(RestApiResponse.ok());
    }

    /**
     * Password reset request endpoint.
     *
     * <p>Anti-enumeration protection: Always returns 200 OK regardless of whether the email exists
     * or the user is active. This prevents attackers from determining which emails are registered.
     *
     * <p>Security mechanisms:
     *
     * <ul>
     *   <li>Rate limiting: 3 requests per 10 minutes per email address and 30 per hour per IP
     *   <li>Bot protection: hCaptcha token verified before the email lookup
     *   <li>Input validation: {@code @Valid} triggers JSR-380 validation on DTO
     *   <li>Audit logging: All requests logged (PASSWORD_RESET_REQUESTED or
     *       PASSWORD_RESET_EMAIL_NOT_FOUND)
     *   <li>IP/User-Agent extraction: Automatically handled by RequestContext
     * </ul>
     *
     * @param request the password reset request containing email and captcha token (validated)
     * @param httpRequest the HTTP request for IP/User-Agent extraction
     * @return success response (always 200 OK for anti-enumeration)
     */
    @Operation(
            summary = "Request password reset",
            description =
                    "Password reset request endpoint with anti-enumeration protection. "
                            + "Always returns 200 OK regardless of email existence to prevent email enumeration attacks. "
                            + "Security mechanisms include rate limiting (3/10min per email, 30/hour per IP), "
                            + "hCaptcha verification, input validation, audit logging, "
                            + "and automatic IP/User-Agent extraction")
    @ApiResponses(
            value = {
                @ApiResponse(
                        responseCode = "200",
                        description =
                                "Password reset request processed - if email exists and user is active, a reset link will be sent",
                        content =
                                @Content(schema = @Schema(implementation = RestApiResponse.class))),
                @ApiResponse(
                        responseCode = "400",
                        description = "Validation error - COMMON_003: Invalid email format",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "invalid-email",
                                                        summary = "Invalid email format",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "COMMON_003",
                                                                  "message": "Invalid request parameters",
                                                                  "details": [
                                                                    {
                                                                      "field": "email",
                                                                      "message": "Invalid email format"
                                                                    }
                                                                  ],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 400,
                                                                  "timestamp": "2026-04-10T03:23:12Z"
                                                                }""")))
            })
    @PublicApi(reason = "Password reset request endpoint - Tier 1 public API")
    @RateLimit(
            type = RateLimitType.EMAIL,
            keyExpression = "#request.email",
            limit = 3,
            windowSeconds = 600)
    @RateLimit(type = RateLimitType.IP, limit = 30, windowSeconds = 3600)
    @PostMapping("/password-reset/request")
    public ResponseEntity<RestApiResponse<EmptyResponse>> requestPasswordReset(
            @Valid @RequestBody PasswordResetRequest request, HttpServletRequest httpRequest) {

        captchaService.verifyCaptcha(request.captchaToken());

        String ip = RequestContext.current().map(RequestInfo::clientIp).orElse(null);
        String userAgent = httpRequest.getHeader(HttpHeaders.USER_AGENT);

        EmptyResponse response = passwordResetService.requestReset(request.email(), ip, userAgent);

        return ResponseEntity.ok(RestApiResponse.ok(response));
    }

    /**
     * Forgot password request endpoint.
     *
     * <p>Security features:
     *
     * <ul>
     *   <li>Anti-enumeration: Same response for existing/non-existing emails
     *   <li>IP-based rate limiting: 30 requests per hour per IP
     * </ul>
     *
     * @param request the forgot password request containing email (validated)
     * @param httpRequest the HTTP request for IP/User-Agent extraction
     * @return success response (always 200 OK for anti-enumeration)
     */
    @Operation(
            summary = "Forgot password",
            description =
                    "Forgot password request endpoint with anti-enumeration protection. "
                            + "Always returns 200 OK regardless of email existence to prevent email enumeration attacks. "
                            + "Security mechanisms include IP-based rate limiting (30/hour per IP), input validation, audit logging, "
                            + "and automatic IP/User-Agent extraction")
    @ApiResponses(
            value = {
                @ApiResponse(
                        responseCode = "200",
                        description =
                                "Forgot password request processed - if email exists and user is active, a reset link will be sent",
                        content =
                                @Content(schema = @Schema(implementation = RestApiResponse.class))),
                @ApiResponse(
                        responseCode = "400",
                        description = "Validation error - COMMON_003: Invalid email format",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "invalid-email",
                                                        summary = "Invalid email format",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "COMMON_003",
                                                                  "message": "Invalid request parameters",
                                                                  "details": [
                                                                    {
                                                                      "field": "email",
                                                                      "message": "Invalid email format"
                                                                    }
                                                                  ],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 400,
                                                                  "timestamp": "2026-04-10T03:23:12Z"
                                                                }"""))),
                @ApiResponse(
                        responseCode = "429",
                        description =
                                "Rate limit exceeded - COMMON_002: Too many requests from this IP (30/hour)",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "rate-limited",
                                                        summary = "Rate limit exceeded",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "COMMON_002",
                                                                  "message": "Rate limit exceeded",
                                                                  "details": [],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 429,
                                                                  "timestamp": "2026-04-10T03:23:12Z",
                                                                  "retryAfter": "2026-04-10T03:33:12Z"
                                                                }""")))
            })
    @PublicApi(reason = "Forgot password request endpoint - Tier 1 public API")
    @RateLimit(
            type = RateLimitType.EMAIL,
            keyExpression = "#request.email",
            limit = 3,
            windowSeconds = 600)
    @RateLimit(type = RateLimitType.IP, limit = 30, windowSeconds = 3600)
    @PostMapping("/forgot-password")
    public ResponseEntity<RestApiResponse<EmptyResponse>> forgotPassword(
            @Valid @RequestBody ForgotPasswordRequest request, HttpServletRequest httpRequest) {

        captchaService.verifyCaptcha(request.captchaToken());
        String ip = RequestContext.current().map(RequestInfo::clientIp).orElse(null);
        String userAgent = httpRequest.getHeader(HttpHeaders.USER_AGENT);

        EmptyResponse response = passwordResetService.requestReset(request.email(), ip, userAgent);

        return ResponseEntity.ok(RestApiResponse.ok(response));
    }

    /**
     * Confirm and execute password reset.
     *
     * <p>Security: IP-based rate limiting to prevent CPU exhaustion attacks (BCrypt is expensive).
     *
     * @param request the reset password request containing token and new password (validated)
     * @param httpRequest the HTTP request for IP/User-Agent extraction
     * @return success response
     * @throws UnauthorizedException if token is invalid or expired
     * @throws ConflictException if new password is the same as current password
     */
    @Operation(
            summary = "Confirm password reset",
            description =
                    "Password reset confirmation endpoint that validates token and updates password. "
                            + "Security mechanisms include IP-based rate limiting (15/10min per IP), input validation, "
                            + "token validation, password strength validation, and automatic account unlock.")
    @ApiResponses(
            value = {
                @ApiResponse(
                        responseCode = "200",
                        description =
                                "Password reset successful - all existing sessions have been terminated",
                        content =
                                @Content(schema = @Schema(implementation = RestApiResponse.class))),
                @ApiResponse(
                        responseCode = "400",
                        description =
                                "Validation error - COMMON_003: Invalid token or weak password",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "validation-error",
                                                        summary = "Invalid token or weak password",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "COMMON_003",
                                                                  "message": "Invalid request parameters",
                                                                  "details": [
                                                                    {
                                                                      "field": "password",
                                                                      "message": "Password must be at least 8 characters"
                                                                    }
                                                                  ],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 400,
                                                                  "timestamp": "2026-04-10T03:23:12Z"
                                                                }"""))),
                @ApiResponse(
                        responseCode = "401",
                        description =
                                "Invalid or expired token - AUTH_003: Token validation failed",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "token-invalid",
                                                        summary = "Invalid or expired reset token",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "AUTH_003",
                                                                  "message": "Token invalid or expired",
                                                                  "details": [],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 401,
                                                                  "timestamp": "2026-04-10T03:23:12Z"
                                                                }"""))),
                @ApiResponse(
                        responseCode = "409",
                        description =
                                "Password conflict - PASSWORD_SAME_AS_OLD: New password cannot be the same as current password",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "same-password",
                                                        summary = "New password same as old",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "PASSWORD_SAME_AS_OLD",
                                                                  "message": "New password cannot be the same as current password",
                                                                  "details": [],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 409,
                                                                  "timestamp": "2026-04-10T03:23:12Z"
                                                                }"""))),
                @ApiResponse(
                        responseCode = "429",
                        description =
                                "Rate limit exceeded - RATE_LIMIT_001: Too many requests from this IP (15/10min)",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "rate-limited",
                                                        summary = "Rate limit exceeded",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "COMMON_002",
                                                                  "message": "Rate limit exceeded",
                                                                  "details": [],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 429,
                                                                  "timestamp": "2026-04-10T03:23:12Z",
                                                                  "retryAfter": "2026-04-10T03:33:12Z"
                                                                }""")))
            })
    @PublicApi(reason = "Password reset confirmation endpoint - Tier 1 public API")
    @RateLimit(type = RateLimitType.IP, limit = 15, windowSeconds = 600)
    @PostMapping("/password-reset/confirm")
    public ResponseEntity<RestApiResponse<EmptyResponse>> confirmPasswordReset(
            @Valid @RequestBody ResetPasswordRequest request, HttpServletRequest httpRequest) {

        String ip = RequestContext.current().map(RequestInfo::clientIp).orElse(null);
        String userAgent = httpRequest.getHeader(HttpHeaders.USER_AGENT);

        passwordResetService.resetPassword(request, ip, userAgent);

        return ResponseEntity.ok(
                RestApiResponse.ok(
                        EmptyResponse.ok(
                                "Password has been reset successfully. All existing sessions have been terminated.")));
    }

    /**
     * Accepts terms of service and issues new JWT tokens.
     *
     * <p>Delegates to UserService for atomic terms acceptance + token issuance + audit logging.
     *
     * @param currentUser current authenticated user
     * @return new JWT access token and refresh token
     */
    @Operation(
            summary = "Accept terms of service",
            description =
                    "Accepts the current terms of service version and issues new JWT tokens. "
                            + "Requires authentication. Returns new access and refresh tokens.")
    @ApiResponses(
            value = {
                @ApiResponse(
                        responseCode = "200",
                        description = "Terms accepted - returns new JWT tokens",
                        content =
                                @Content(schema = @Schema(implementation = RestApiResponse.class))),
                @ApiResponse(
                        responseCode = "401",
                        description = "Unauthorized - invalid or expired JWT",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "unauthorized",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "AUTH_002",
                                                                  "message": "Invalid or expired JWT token",
                                                                  "details": [],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 401,
                                                                  "timestamp": "2026-04-10T03:23:12Z"
                                                                }"""))),
                @ApiResponse(
                        responseCode = "404",
                        description = "User not found",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "user-not-found",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "USER_004",
                                                                  "message": "User not found",
                                                                  "details": [],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 404,
                                                                  "timestamp": "2026-04-10T03:23:12Z"
                                                                }"""))),
                @ApiResponse(
                        responseCode = "429",
                        description = "Rate limit exceeded",
                        content =
                                @Content(
                                        schema = @Schema(implementation = ErrorResponse.class),
                                        examples =
                                                @ExampleObject(
                                                        name = "rate-limited",
                                                        value =
                                                                """
                                                                {
                                                                  "code": "COMMON_002",
                                                                  "message": "Rate limit exceeded",
                                                                  "details": [],
                                                                  "traceId": "abc-123",
                                                                  "httpStatus": 429,
                                                                  "timestamp": "2026-04-10T03:23:12Z",
                                                                  "retryAfter": "2026-04-10T03:33:12Z"
                                                                }""")))
            })
    @SecurityRequirement(name = "bearerAuth")
    @RateLimit(type = RateLimitType.USER, limit = 5, windowSeconds = 60)
    @PostMapping("/terms/accept")
    public ResponseEntity<RestApiResponse<LoginResponse>> acceptTerms(
            @AuthenticationPrincipal CurrentUser currentUser, HttpServletResponse httpResponse) {
        LoginResponse response =
                userService.acceptTermsAndIssueTokens(currentUser.id(), currentUser.sessionId());

        CookieHelper.addCookiesToResponse(
                httpResponse, response.accessToken(), response.refreshToken(), refreshTokenPath());

        return ResponseEntity.ok()
                .header(HttpHeaders.AUTHORIZATION, "Bearer " + response.accessToken())
                .body(RestApiResponse.ok(response));
    }

    private String readRefreshToken(HttpServletRequest request, RefreshTokenRequest body) {
        if (request.getCookies() != null) {
            for (Cookie cookie : request.getCookies()) {
                if (CookieHelper.REFRESH_TOKEN_COOKIE.equals(cookie.getName())) {
                    String value = cookie.getValue();
                    if (value != null && !value.isBlank()) {
                        return value;
                    }
                }
            }
        }
        return body != null ? body.refreshToken() : null;
    }
}
