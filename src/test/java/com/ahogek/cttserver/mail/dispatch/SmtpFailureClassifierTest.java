package com.ahogek.cttserver.mail.dispatch;

import jakarta.mail.Address;
import jakarta.mail.MessagingException;
import jakarta.mail.SendFailedException;
import jakarta.mail.internet.InternetAddress;

import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;
import org.springframework.mail.MailAuthenticationException;
import org.springframework.mail.MailSendException;

import java.io.UnsupportedEncodingException;
import java.lang.reflect.Constructor;

import static org.assertj.core.api.Assertions.assertThat;

@DisplayName("SMTP failure classification")
class SmtpFailureClassifierTest {

    @Test
    @DisplayName("should classify 5xx replies as permanent")
    void shouldClassify5xxAsPermanent() {
        MailDeliveryFailure failure =
                SmtpFailureClassifier.classify(providerFailure(550, "550 mailbox unavailable"));

        assertThat(failure.statusCode()).isEqualTo("550");
        assertThat(failure.permanent()).isTrue();
        assertThat(failure.failureClass()).isEqualTo("permanent");
    }

    @Test
    @DisplayName("should classify the runtime SMTP provider exception")
    void shouldClassifyRuntimeProviderException() throws Exception {
        Class<?> type = Class.forName("org.eclipse.angus.mail.smtp.SMTPSendFailedException");
        Constructor<?> constructor =
                type.getConstructor(
                        String.class,
                        int.class,
                        String.class,
                        Exception.class,
                        Address[].class,
                        Address[].class,
                        Address[].class);
        Throwable provider =
                (Throwable)
                        constructor.newInstance(
                                "RCPT TO",
                                550,
                                "550 recipient rejected",
                                null,
                                new Address[0],
                                new Address[0],
                                new Address[0]);

        MailDeliveryFailure failure = SmtpFailureClassifier.classify(provider);

        assertThat(failure.statusCode()).isEqualTo("550");
        assertThat(failure.permanent()).isTrue();
    }

    @Test
    @DisplayName("should classify 4xx replies as temporary")
    void shouldClassify4xxAsTemporary() {
        MailDeliveryFailure failure =
                SmtpFailureClassifier.classify(providerFailure(451, "451 try again later"));

        assertThat(failure.statusCode()).isEqualTo("451");
        assertThat(failure.permanent()).isFalse();
        assertThat(failure.failureClass()).isEqualTo("temporary");
    }

    @Test
    @DisplayName("should find the SMTP code inside a Spring MailSendException")
    void shouldFindCodeInsideMailSendException() throws Exception {
        ProviderSmtpException provider =
                new ProviderSmtpException(
                        550,
                        "550 bad@example.com: user unknown",
                        new Address[] {new InternetAddress("bad@example.com")});
        MailSendException wrapper = new MailSendException("Failed to send", provider);

        MailDeliveryFailure failure = SmtpFailureClassifier.classify(wrapper);

        assertThat(failure.statusCode()).isEqualTo("550");
        assertThat(failure.permanent()).isTrue();
    }

    @Test
    @DisplayName("should treat transport failures without a reply code as temporary")
    void shouldTreatMissingCodeAsTemporary() {
        MailDeliveryFailure failure =
                SmtpFailureClassifier.classify(new MailSendException("Connection reset"));

        assertThat(failure.statusCode()).isEqualTo("NONE");
        assertThat(failure.permanent()).isFalse();
    }

    @Test
    @DisplayName("should keep a wrapped connection failure temporary")
    void shouldKeepWrappedConnectionFailureTemporary() {
        MailDeliveryFailure failure =
                SmtpFailureClassifier.classify(
                        new MailSendException(
                                "Mail server connection failed",
                                new MessagingException("Connection timed out")));

        assertThat(failure.statusCode()).isEqualTo("NONE");
        assertThat(failure.permanent()).isFalse();
    }

    @Test
    @DisplayName("should treat authentication failures as permanent")
    void shouldTreatAuthenticationFailureAsPermanent() {
        MailDeliveryFailure failure =
                SmtpFailureClassifier.classify(
                        new MailSendException(
                                "Authentication failed",
                                new MailAuthenticationException("535 auth")));

        assertThat(failure.statusCode()).isEqualTo("AUTH");
        assertThat(failure.permanent()).isTrue();
    }

    @Test
    @DisplayName("should treat local message construction failures as permanent")
    void shouldTreatLocalConstructionFailureAsPermanent() throws Exception {
        MailDeliveryFailure failure =
                SmtpFailureClassifier.classify(new MessagingException("Invalid header"));

        assertThat(failure.statusCode()).isEqualTo("LOCAL");
        assertThat(failure.permanent()).isTrue();

        assertThat(SmtpFailureClassifier.classify(new UnsupportedEncodingException("UTF-16")))
                .isEqualTo(new MailDeliveryFailure("LOCAL", true));
    }

    @ParameterizedTest
    @ValueSource(ints = {400, 499})
    @DisplayName("should classify lower 4xx boundary replies as temporary")
    void shouldClassifyLower4xxBoundaryAsTemporary(int code) {
        MailDeliveryFailure failure =
                SmtpFailureClassifier.classify(providerFailure(code, code + " reply"));

        assertThat(failure.statusCode()).isEqualTo(Integer.toString(code));
        assertThat(failure.permanent()).isFalse();
    }

    @ParameterizedTest
    @ValueSource(ints = {500, 599})
    @DisplayName("should classify upper 5xx boundary replies as permanent")
    void shouldClassifyUpper5xxBoundaryAsPermanent(int code) {
        MailDeliveryFailure failure =
                SmtpFailureClassifier.classify(providerFailure(code, code + " reply"));

        assertThat(failure.statusCode()).isEqualTo(Integer.toString(code));
        assertThat(failure.permanent()).isTrue();
    }

    @ParameterizedTest
    @ValueSource(ints = {600})
    @DisplayName("should ignore out-of-range provider codes")
    void shouldIgnoreOutOfRangeProviderCode(int code) {
        MailDeliveryFailure failure =
                SmtpFailureClassifier.classify(providerFailure(code, code + " reply"));

        assertThat(failure.statusCode()).isEqualTo(MailDeliveryFailure.UNKNOWN_CODE);
        assertThat(failure.permanent()).isFalse();
    }

    private static ProviderSmtpException providerFailure(int code, String message) {
        return new ProviderSmtpException(code, message, new Address[0]);
    }

    /**
     * Mimics the Angus SMTP exception contract without adding the runtime-only provider to the
     * compile classpath. The classifier reads the public getReturnCode method from the exception
     * chain so it does not depend on a provider class literal.
     */
    private static final class ProviderSmtpException extends SendFailedException {
        private final int returnCode;

        private ProviderSmtpException(int returnCode, String message, Address[] invalid) {
            super(message, null, null, null, invalid);
            this.returnCode = returnCode;
        }

        public int getReturnCode() {
            return returnCode;
        }
    }
}
