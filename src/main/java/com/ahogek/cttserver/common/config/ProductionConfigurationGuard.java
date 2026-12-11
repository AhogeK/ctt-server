package com.ahogek.cttserver.common.config;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.InitializingBean;
import org.springframework.boot.context.properties.bind.Bindable;
import org.springframework.boot.context.properties.bind.Binder;
import org.springframework.context.annotation.Profile;
import org.springframework.core.env.Environment;
import org.springframework.stereotype.Component;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Pattern;

/**
 * Rejects a production configuration that would start with development values.
 *
 * <p>Seven mistakes are silent without it: the OpenAPI and Swagger endpoints stay exposed, CORS
 * keeps a placeholder origin, GitHub OAuth is advertised without credentials, a secret copied from
 * the repository keeps protecting a real deployment, hCaptcha runs without keys or with the public
 * test pair so no challenge protects registration, the management endpoints either share the
 * application port or listen beyond loopback, and tracing runs with the export off or with a zero
 * sampling ratio. Every violation is collected and reported in one message, so a single restart
 * lists everything that must be fixed.
 *
 * <p>The guard only runs under the {@code prod} profile; development and tests keep their defaults.
 *
 * @author AhogeK [ahogek@gmail.com]
 * @since 2026-11-10
 */
@Component
@Profile("prod")
public class ProductionConfigurationGuard implements InitializingBean {

    private static final Logger log = LoggerFactory.getLogger(ProductionConfigurationGuard.class);

    /** Hosts and words that only make sense in a sample, never in a deployed origin or URL. */
    private static final Pattern PLACEHOLDER =
            Pattern.compile(
                    "(?i)example\\.(com|org|net)|localhost|127\\.0\\.0\\.1|0\\.0\\.0\\.0"
                            + "|changeme|change-me|change_me|placeholder|dummy|sample|your[-_.]");

    /**
     * Delimited words that mark a value as development-only. A base64 secret only matches when '/',
     * '+' or '=' happen to surround one of the words; regenerating the value resolves it.
     */
    private static final Pattern DEVELOPMENT_WORD =
            Pattern.compile(
                    "(?i)(?:^|[^a-z0-9])(?:dev|test|local|dummy|sample|change)(?:[^a-z0-9]|$)");

    /** Literals written in this repository for development, including the public TOTP fallback. */
    private static final Set<String> DEVELOPMENT_SECRETS =
            Set.of(
                    "ctt_local_pass",
                    "ctt_redis_pass",
                    "te9dquxfrevwx1rpvfbfs0vzx05pvf9gt1jfufjprfg=",
                    "admin",
                    "password",
                    "postgres",
                    "redis",
                    "secret");

    /** Addresses that keep the management server off the network interfaces. */
    private static final Set<String> LOOPBACK_ADDRESSES =
            Set.of("127.0.0.1", "localhost", "::1", "[::1]");

    /**
     * The credentials hCaptcha publishes for tests. They are public values and always available, so
     * a deployment using them has no meaningful challenge.
     */
    private static final Set<String> HCAPTCHA_TEST_KEYS =
            Set.of(
                    "10000000-ffff-ffff-ffff-000000000001",
                    "10000000-ffff-ffff-ffff-000000000002",
                    "0x0000000000000000000000000000000000000000");

    /** The only verification endpoint production may use: another one can answer success itself. */
    private static final String HCAPTCHA_VERIFY_URL = "https://api.hcaptcha.com/siteverify";

    private final Environment environment;

    public ProductionConfigurationGuard(Environment environment) {
        this.environment = environment;
    }

    @Override
    public void afterPropertiesSet() {
        List<String> violations = violations(environment);
        if (!violations.isEmpty()) {
            throw new IllegalStateException(
                    "Production configuration rejected:\n - " + String.join("\n - ", violations));
        }
        log.info(
                "Production configuration accepted: docs off, CORS and OAuth constrained,"
                        + " hCaptcha keyed");
    }

    static List<String> violations(Environment environment) {
        List<String> violations = new ArrayList<>();
        if (enabled(environment, "springdoc.api-docs.enabled")) {
            violations.add("`springdoc.api-docs.enabled` must be false in production");
        }
        if (enabled(environment, "springdoc.swagger-ui.enabled")) {
            violations.add("`springdoc.swagger-ui.enabled` must be false in production");
        }
        checkCors(environment, violations);
        checkPublicUrl(environment, "ctt.security.oauth.frontend-url", violations);
        checkPublicUrl(environment, "ctt.mail.frontend.base-url", violations);
        checkGithub(environment, violations);
        checkHcaptcha(environment, violations);
        checkSecret(environment, "ctt.security.jwt.secret-key", 32, violations);
        checkSecret(environment, "ctt.security.oauth.token-encryption-key", 32, violations);
        checkSecret(environment, "spring.datasource.password", 16, violations);
        checkSecret(environment, "spring.data.redis.password", 0, violations);
        checkSecret(environment, "spring.mail.password", 0, violations);
        checkSecret(environment, "ctt.security.two-factor.encryption-key", 32, violations);
        checkOptionalSecret(environment, "ctt.security.jwt.previous-secret-key", 32, violations);
        checkOptionalSecret(
                environment, "ctt.security.two-factor.previous-encryption-key", 32, violations);
        checkManagementSurface(environment, violations);
        checkTracingSurface(environment, violations);
        return violations;
    }

    private static boolean enabled(Environment environment, String key) {
        return environment.getProperty(key, Boolean.class, true);
    }

    private static void checkCors(Environment environment, List<String> violations) {
        List<String> origins = list(environment, "ctt.security.cors.allowed-origins");
        List<String> patterns = list(environment, "ctt.security.cors.allowed-origin-patterns");
        if (origins.isEmpty() && patterns.isEmpty()) {
            violations.add(
                    "`ctt.security.cors.allowed-origins` and `allowed-origin-patterns` must not be"
                            + " empty");
            return;
        }
        List<String> configured = new ArrayList<>(origins);
        configured.addAll(patterns);
        for (String origin : configured) {
            if (!isPublicHttpsUrl(origin)) {
                violations.add("CORS origin must be an explicit https host, was: " + origin);
            }
        }
    }

    private static void checkPublicUrl(
            Environment environment, String key, List<String> violations) {
        String value = environment.getProperty(key);
        if (!isPublicHttpsUrl(value)) {
            violations.add("`" + key + "` must be a public https URL, was: " + value);
        }
    }

    private static void checkGithub(Environment environment, List<String> violations) {
        checkText(environment, "ctt.security.oauth.github.client-id", violations);
        checkText(environment, "ctt.security.oauth.github.client-secret", violations);
    }

    /**
     * Keeps bot protection switched on.
     *
     * <p>A blank pair is the development default and makes {@code CaptchaService} skip
     * verification; a published test credential is public and always available, which is the same
     * absence with a configured key. A deployed instance decides whether a challenge protects
     * registration, login and password reset, so neither state may start. The endpoint is pinned
     * because a replacement could answer every attempt with success.
     */
    private static void checkHcaptcha(Environment environment, List<String> violations) {
        checkHcaptchaKey(environment, "ctt.security.hcaptcha.site-key", violations);
        checkHcaptchaKey(environment, "ctt.security.hcaptcha.secret-key", violations);
        checkHcaptchaVerifyUrl(environment, violations);
    }

    private static void checkHcaptchaKey(
            Environment environment, String key, List<String> violations) {
        checkText(environment, key, violations);
        String value = environment.getProperty(key);
        if (value != null && HCAPTCHA_TEST_KEYS.contains(value.trim())) {
            violations.add("`" + key + "` still carries the published hCaptcha test key");
        }
    }

    private static void checkHcaptchaVerifyUrl(Environment environment, List<String> violations) {
        String value = environment.getProperty("ctt.security.hcaptcha.verify-url");
        if (value == null || !HCAPTCHA_VERIFY_URL.equals(value.trim())) {
            violations.add(
                    "`ctt.security.hcaptcha.verify-url` must be "
                            + HCAPTCHA_VERIFY_URL
                            + ", was: "
                            + value);
        }
    }

    private static void checkText(Environment environment, String key, List<String> violations) {
        String value = environment.getProperty(key);
        if (value == null || value.isBlank()) {
            violations.add("`" + key + "` must be set");
            return;
        }
        if (isPlaceholder(value) || DEVELOPMENT_SECRETS.contains(value.toLowerCase(Locale.ROOT))) {
            violations.add("`" + key + "` still carries a development value");
        }
    }

    private static void checkSecret(
            Environment environment, String key, int minimumLength, List<String> violations) {
        String value = environment.getProperty(key);
        if (value == null || value.isBlank()) {
            violations.add("`" + key + "` must be set");
            return;
        }
        if (value.length() < minimumLength) {
            violations.add(
                    "`"
                            + key
                            + "` must be at least "
                            + minimumLength
                            + " characters in production");
            return;
        }
        if (DEVELOPMENT_SECRETS.contains(value.toLowerCase(Locale.ROOT))
                || DEVELOPMENT_WORD.matcher(value).find()) {
            violations.add("`" + key + "` still carries a development value");
        }
    }

    /** An unset overlap key is the steady state; a configured one must still be a real secret. */
    private static void checkOptionalSecret(
            Environment environment, String key, int minimumLength, List<String> violations) {
        String value = environment.getProperty(key);
        if (value != null && !value.isBlank()) {
            checkSecret(environment, key, minimumLength, violations);
        }
    }

    /**
     * Keeps the management endpoints off the application port and off the network.
     *
     * <p>The metrics and probes are meant for the loopback scraper only: sharing the application
     * port would publish them to every client of the API, and a non-loopback address would publish
     * them to the network even on the separate port. A random port is rejected too, because a
     * scraper cannot be pointed at it.
     */
    private static void checkManagementSurface(Environment environment, List<String> violations) {
        Integer serverPort = environment.getProperty("server.port", Integer.class, 8080);
        Integer managementPort = environment.getProperty("management.server.port", Integer.class);
        if (managementPort == null || managementPort <= 0) {
            violations.add(
                    "`management.server.port` must be a fixed port so probes and scrapers can reach"
                            + " the management endpoints");
        } else if (managementPort.equals(serverPort)) {
            violations.add(
                    "`management.server.port` must differ from `server.port` so metrics never share"
                            + " the application port");
        }
        String address = environment.getProperty("management.server.address");
        if (address == null || !LOOPBACK_ADDRESSES.contains(address.trim())) {
            violations.add(
                    "`management.server.address` must be a loopback address so the management"
                            + " endpoints stay local, was: "
                            + address);
        }
    }

    /**
     * Keeps trace export on and sampling above zero.
     *
     * <p>Both settings are legitimate during development and both are silently destructive in
     * production: disabling the export leaves every dashboard empty, and a zero probability turns
     * tracing into a no-op that still costs a context per request. The ratio itself is a deployment
     * decision, so only its zero case is rejected here.
     */
    private static void checkTracingSurface(Environment environment, List<String> violations) {
        if (!environment.getProperty("management.tracing.enabled", Boolean.class, true)) {
            violations.add("`management.tracing.enabled` must stay on in production");
        }
        Boolean exportEnabled =
                environment.getProperty("management.tracing.export.enabled", Boolean.class, true);
        if (!Boolean.TRUE.equals(exportEnabled)) {
            violations.add(
                    "`management.tracing.export.enabled` must stay on in production so traces reach"
                            + " the collector");
        }
        Double probability =
                environment.getProperty("management.tracing.sampling.probability", Double.class);
        if (probability != null && probability <= 0d) {
            violations.add(
                    "`management.tracing.sampling.probability` must be greater than 0 in"
                            + " production, was: "
                            + probability);
        }
        List<String> produce = list(environment, "management.tracing.propagation.produce");
        if (!produce.isEmpty() && !produce.contains("W3C")) {
            violations.add(
                    "`management.tracing.propagation.produce` must include W3C, was: " + produce);
        }
    }

    private static boolean isPublicHttpsUrl(String value) {
        return value != null
                && value.startsWith("https://")
                && value.length() > "https://".length()
                && !value.contains("*")
                && !isPlaceholder(value);
    }

    private static boolean isPlaceholder(String value) {
        return PLACEHOLDER.matcher(value).find();
    }

    private static List<String> list(Environment environment, String key) {
        return Binder.get(environment).bind(key, Bindable.listOf(String.class)).orElseGet(List::of);
    }
}
