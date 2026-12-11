package com.ahogek.cttserver.auth.captcha;

import com.ahogek.cttserver.auth.EmailVerificationController;
import com.ahogek.cttserver.auth.dto.ResendVerificationRequest;
import com.ahogek.cttserver.auth.service.EmailVerificationService;
import com.ahogek.cttserver.common.config.properties.HcaptchaProperties;
import com.ahogek.cttserver.common.exception.GlobalExceptionHandler;
import com.ahogek.cttserver.common.ratelimit.RateLimit;
import com.ahogek.cttserver.common.ratelimit.RateLimitType;
import com.ahogek.cttserver.common.response.EmptyResponse;
import com.ahogek.cttserver.common.security.annotation.PublicApi;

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

import io.micrometer.observation.ObservationRegistry;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.verifyNoInteractions;
import static org.mockito.Mockito.when;
import static org.springframework.test.web.client.match.MockRestRequestMatchers.requestTo;
import static org.springframework.test.web.client.response.MockRestResponseCreators.withSuccess;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * Proves the captcha gate in front of the public resend-verification endpoint.
 *
 * <p>Runs the real {@link CaptchaService} so the deployed token check is exercised: a request
 * without a token fails with {@code SECURITY_006} before the verification service can queue mail or
 * write audit records, a token the verification API accepts proceeds, and the non-production blank
 * site key keeps the local fail-open path.
 */
@ExtendWith(MockitoExtension.class)
@DisplayName("Resend verification captcha gate")
class ResendVerificationCaptchaGateTest {

    private static final String SITE_KEY = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
    private static final String SECRET_KEY = "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    private static final String VERIFY_URL = "https://api.hcaptcha.com/siteverify";
    private static final String EMAIL = "pending@example.com";

    private static final String RESEND_WITHOUT_TOKEN =
            """
            {
              "email": "pending@example.com"
            }
            """;

    private static final String RESEND_WITH_BLANK_TOKEN =
            """
            {
              "email": "pending@example.com",
              "captchaToken": "   "
            }
            """;

    private static final String RESEND_WITH_TOKEN =
            """
            {
              "email": "pending@example.com",
              "captchaToken": "valid-captcha-token"
            }
            """;

    @Mock private EmailVerificationService verificationService;
    @Mock private ApplicationEventPublisher eventPublisher;

    private MockRestServiceServer siteVerify;
    private MockMvc mockMvc;

    @BeforeEach
    void setUp() {
        setUpWithSiteKey(SITE_KEY);
    }

    private void setUpWithSiteKey(String siteKey) {
        CaptchaService captchaService =
                new CaptchaService(
                        new HcaptchaProperties(
                                siteKey, SECRET_KEY, VERIFY_URL, Duration.ofSeconds(5)),
                        ObservationRegistry.create());

        RestClient.Builder builder = RestClient.builder().baseUrl(VERIFY_URL);
        siteVerify = MockRestServiceServer.bindTo(builder).build();
        ReflectionTestUtils.setField(captchaService, "restClient", builder.build());

        mockMvc =
                MockMvcBuilders.standaloneSetup(
                                new EmailVerificationController(
                                        verificationService, captchaService))
                        .setControllerAdvice(new GlobalExceptionHandler(eventPublisher))
                        .setMessageConverters(new JacksonJsonHttpMessageConverter())
                        .build();
    }

    @Test
    @DisplayName("Resend without a token is rejected before the verification service runs")
    void shouldRejectResend_whenCaptchaTokenIsMissing() throws Exception {
        mockMvc.perform(
                        post("/api/v1/auth/resend-verification")
                                .contentType(MediaType.APPLICATION_JSON)
                                .content(RESEND_WITHOUT_TOKEN))
                .andExpect(status().isForbidden())
                .andExpect(jsonPath("$.code").value("SECURITY_006"));

        verifyNoInteractions(verificationService);
        siteVerify.verify();
    }

    @Test
    @DisplayName("Resend with a blank token is rejected before the verification service runs")
    void shouldRejectResend_whenCaptchaTokenIsBlank() throws Exception {
        mockMvc.perform(
                        post("/api/v1/auth/resend-verification")
                                .contentType(MediaType.APPLICATION_JSON)
                                .content(RESEND_WITH_BLANK_TOKEN))
                .andExpect(status().isForbidden())
                .andExpect(jsonPath("$.code").value("SECURITY_006"));

        verifyNoInteractions(verificationService);
        siteVerify.verify();
    }

    @Test
    @DisplayName("Resend with a verified token proceeds")
    void shouldResendEmail_whenCaptchaTokenPasses() throws Exception {
        siteVerify
                .expect(requestTo(VERIFY_URL))
                .andRespond(
                        withSuccess(
                                """
                                {"success": true, "error-codes": []}""",
                                MediaType.APPLICATION_JSON));
        when(verificationService.resendVerificationEmail(EMAIL))
                .thenReturn(EmptyResponse.ok("Verification email sent"));

        mockMvc.perform(
                        post("/api/v1/auth/resend-verification")
                                .contentType(MediaType.APPLICATION_JSON)
                                .content(RESEND_WITH_TOKEN))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.success").value(true));

        verify(verificationService).resendVerificationEmail(EMAIL);
        siteVerify.verify();
    }

    @Test
    @DisplayName("Blank site key keeps the non-production fail-open path")
    void shouldResendEmail_whenCaptchaIsNotConfigured() throws Exception {
        setUpWithSiteKey("");
        when(verificationService.resendVerificationEmail(EMAIL))
                .thenReturn(EmptyResponse.ok("Verification email sent"));

        mockMvc.perform(
                        post("/api/v1/auth/resend-verification")
                                .contentType(MediaType.APPLICATION_JSON)
                                .content(RESEND_WITHOUT_TOKEN))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.success").value(true));

        verify(verificationService).resendVerificationEmail(EMAIL);
        siteVerify.verify();
    }

    @Test
    @DisplayName("Resend stays public and keeps its email rate limit")
    void shouldKeepPublicApiAndEmailRateLimit() throws Exception {
        Method method =
                EmailVerificationController.class.getMethod(
                        "resendVerification", ResendVerificationRequest.class);

        assertThat(method.isAnnotationPresent(PublicApi.class)).isTrue();
        RateLimit limit = method.getAnnotation(RateLimit.class);
        assertThat(limit.type()).isEqualTo(RateLimitType.EMAIL);
        assertThat(limit.keyExpression()).isEqualTo("#request.email");
        assertThat(limit.limit()).isEqualTo(3);
        assertThat(limit.windowSeconds()).isEqualTo(60);
    }
}
