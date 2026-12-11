package com.ahogek.cttserver.auth.captcha;

import com.ahogek.cttserver.auth.AuthController;
import com.ahogek.cttserver.auth.dto.PasswordResetRequest;
import com.ahogek.cttserver.auth.dto.UserRegisterRequest;
import com.ahogek.cttserver.auth.service.LogoutService;
import com.ahogek.cttserver.auth.service.PasswordResetService;
import com.ahogek.cttserver.auth.service.TokenRefreshService;
import com.ahogek.cttserver.auth.service.UserLoginService;
import com.ahogek.cttserver.auth.twofactor.service.LoginTwoFactorService;
import com.ahogek.cttserver.common.config.properties.HcaptchaProperties;
import com.ahogek.cttserver.common.config.properties.SecurityProperties;
import com.ahogek.cttserver.common.exception.GlobalExceptionHandler;
import com.ahogek.cttserver.common.ratelimit.RateLimit;
import com.ahogek.cttserver.common.ratelimit.RateLimitType;
import com.ahogek.cttserver.user.service.UserService;

import jakarta.servlet.http.HttpServletRequest;

import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.mockito.Mock;
import org.mockito.junit.jupiter.MockitoExtension;
import org.springframework.context.ApplicationEventPublisher;
import org.springframework.http.MediaType;
import org.springframework.http.converter.json.JacksonJsonHttpMessageConverter;
import org.springframework.test.util.ReflectionTestUtils;
import org.springframework.test.web.client.MockRestServiceServer;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.setup.MockMvcBuilders;
import org.springframework.web.client.RestClient;

import java.lang.reflect.Method;
import java.time.Duration;
import java.util.Arrays;
import java.util.List;

import io.micrometer.observation.ObservationRegistry;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.verifyNoInteractions;
import static org.springframework.test.web.client.match.MockRestRequestMatchers.requestTo;
import static org.springframework.test.web.client.response.MockRestResponseCreators.withSuccess;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * Proves the captcha gate in front of registration and password reset.
 *
 * <p>Runs the real {@link CaptchaService} so the token check is the deployed one: a request without
 * a token fails with {@code SECURITY_006} before the user or reset service is touched, while a
 * token the verification API accepts proceeds.
 */
@ExtendWith(MockitoExtension.class)
@DisplayName("Captcha gate")
class CaptchaGateMockMvcTest {

    private static final String SITE_KEY = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
    private static final String SECRET_KEY = "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    private static final String VERIFY_URL = "https://api.hcaptcha.com/siteverify";

    private static final String REGISTER_WITHOUT_TOKEN =
            """
            {
              "email": "new@example.com",
              "displayName": "NewUser",
              "password": "Test@1234",
              "termsVersion": "1.0.0"
            }
            """;

    private static final String REGISTER_WITH_TOKEN =
            """
            {
              "email": "new@example.com",
              "displayName": "NewUser",
              "password": "Test@1234",
              "termsVersion": "1.0.0",
              "captchaToken": "valid-captcha-token"
            }
            """;

    private static final String FORGOT_PASSWORD_WITHOUT_TOKEN =
            """
            {
              "email": "new@example.com"
            }
            """;

    private static final String LOGIN_WITHOUT_TOKEN =
            """
            {
              "email": "new@example.com",
              "password": "Test@1234",
              "deviceId": "test-device"
            }
            """;

    private static final String LEGACY_RESET_WITHOUT_TOKEN =
            """
            {
              "email": "new@example.com"
            }
            """;

    @Mock private UserService userService;

    @Mock private UserLoginService userLoginService;
    @Mock private LoginTwoFactorService loginTwoFactorService;
    @Mock private TokenRefreshService tokenRefreshService;
    @Mock private LogoutService logoutService;
    @Mock private PasswordResetService passwordResetService;
    @Mock private SecurityProperties securityProperties;
    @Mock private ApplicationEventPublisher eventPublisher;

    private MockRestServiceServer siteVerify;
    private MockMvc mockMvc;

    @BeforeEach
    void setUp() {
        CaptchaService captchaService =
                new CaptchaService(
                        new HcaptchaProperties(
                                SITE_KEY, SECRET_KEY, VERIFY_URL, Duration.ofSeconds(5)),
                        ObservationRegistry.create());

        RestClient.Builder builder = RestClient.builder().baseUrl(VERIFY_URL);
        siteVerify = MockRestServiceServer.bindTo(builder).build();
        ReflectionTestUtils.setField(captchaService, "restClient", builder.build());

        AuthController controller =
                new AuthController(
                        userService,
                        userLoginService,
                        tokenRefreshService,
                        logoutService,
                        passwordResetService,
                        captchaService,
                        loginTwoFactorService,
                        securityProperties);

        mockMvc =
                MockMvcBuilders.standaloneSetup(controller)
                        .setControllerAdvice(new GlobalExceptionHandler(eventPublisher))
                        .setMessageConverters(new JacksonJsonHttpMessageConverter())
                        .build();
    }

    @Test
    @DisplayName("Registration without a token is rejected before a user is created")
    void shouldRejectRegistration_whenCaptchaTokenIsMissing() throws Exception {
        mockMvc.perform(
                        post("/api/v1/auth/register")
                                .contentType(MediaType.APPLICATION_JSON)
                                .content(REGISTER_WITHOUT_TOKEN))
                .andExpect(status().isForbidden())
                .andExpect(jsonPath("$.code").value("SECURITY_006"));

        verifyNoInteractions(userService);
        siteVerify.verify();
    }

    @Test
    @DisplayName("Password reset without a token is rejected before a mail is queued")
    void shouldRejectPasswordReset_whenCaptchaTokenIsMissing() throws Exception {
        mockMvc.perform(
                        post("/api/v1/auth/forgot-password")
                                .contentType(MediaType.APPLICATION_JSON)
                                .content(FORGOT_PASSWORD_WITHOUT_TOKEN))
                .andExpect(status().isForbidden())
                .andExpect(jsonPath("$.code").value("SECURITY_006"));

        verifyNoInteractions(passwordResetService);
        siteVerify.verify();
    }

    @Test
    @DisplayName("Registration with a verified token proceeds")
    void shouldRegisterUser_whenCaptchaTokenPasses() throws Exception {
        siteVerify
                .expect(requestTo(VERIFY_URL))
                .andRespond(
                        withSuccess(
                                """
                                {"success": true, "error-codes": []}""",
                                MediaType.APPLICATION_JSON));

        mockMvc.perform(
                        post("/api/v1/auth/register")
                                .contentType(MediaType.APPLICATION_JSON)
                                .content(REGISTER_WITH_TOKEN))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.success").value(true));

        verify(userService).registerUser(any(UserRegisterRequest.class));
        siteVerify.verify();
    }

    @Test
    @DisplayName("Login without a token is rejected before credentials are checked")
    void shouldRejectLogin_whenCaptchaTokenIsMissing() throws Exception {
        mockMvc.perform(
                        post("/api/v1/auth/login")
                                .contentType(MediaType.APPLICATION_JSON)
                                .content(LOGIN_WITHOUT_TOKEN))
                .andExpect(status().isForbidden())
                .andExpect(jsonPath("$.code").value("SECURITY_006"));

        verifyNoInteractions(userLoginService);
        siteVerify.verify();
    }

    @Test
    @DisplayName("Legacy password reset without a token is rejected before a mail is queued")
    void shouldRejectLegacyPasswordReset_whenCaptchaTokenIsMissing() throws Exception {
        mockMvc.perform(
                        post("/api/v1/auth/password-reset/request")
                                .contentType(MediaType.APPLICATION_JSON)
                                .content(LEGACY_RESET_WITHOUT_TOKEN))
                .andExpect(status().isForbidden())
                .andExpect(jsonPath("$.code").value("SECURITY_006"));

        verifyNoInteractions(passwordResetService);
        siteVerify.verify();
    }

    @Test
    @DisplayName("Legacy password reset keeps the documented EMAIL and IP limits")
    void shouldKeepEmailAndIpLimitsOnLegacyPasswordReset() throws Exception {
        Method method =
                AuthController.class.getMethod(
                        "requestPasswordReset",
                        PasswordResetRequest.class,
                        HttpServletRequest.class);
        List<RateLimit> limits = Arrays.asList(method.getAnnotationsByType(RateLimit.class));

        assertThat(limits)
                .extracting(RateLimit::type)
                .containsExactlyInAnyOrder(RateLimitType.EMAIL, RateLimitType.IP);
        assertThat(limits)
                .filteredOn(limit -> limit.type() == RateLimitType.EMAIL)
                .singleElement()
                .satisfies(
                        limit -> {
                            assertThat(limit.keyExpression()).isEqualTo("#request.email");
                            assertThat(limit.limit()).isEqualTo(3);
                            assertThat(limit.windowSeconds()).isEqualTo(600);
                        });
        assertThat(limits)
                .filteredOn(limit -> limit.type() == RateLimitType.IP)
                .singleElement()
                .satisfies(
                        limit -> {
                            assertThat(limit.limit()).isEqualTo(30);
                            assertThat(limit.windowSeconds()).isEqualTo(3600);
                        });
    }
}
