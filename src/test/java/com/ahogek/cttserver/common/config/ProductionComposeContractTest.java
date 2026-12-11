package com.ahogek.cttserver.common.config;

import org.junit.jupiter.api.Test;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * Keeps the hCaptcha credential on the production file-secret path.
 *
 * <p>The site key is public and travels with the deployment facts; the secret key is mounted from
 * the rendered payload into both colours. A secret passed through {@code environment} or {@code
 * env_file} would appear in {@code docker inspect}, which is the rule this overlay exists to keep.
 */
class ProductionComposeContractTest {

    private static final Path COMPOSE = Path.of("deploy/prod/docker-compose.prod.yaml");
    private static final Path PROD_ENV_EXAMPLE = Path.of("deploy/prod/prod.env.example");

    @Test
    void shouldMountTheHcaptchaSecretInBothColours_whenTheOverlayRuns() throws IOException {
        String compose = Files.readString(COMPOSE);
        int blue = compose.indexOf("  app-blue:");
        int green = compose.indexOf("  app-green:");
        int edge = compose.indexOf("  # --- the edge");

        assertThat(compose).contains("SPRING_PROFILES_ACTIVE: prod");
        assertThat(compose)
                .contains("hcaptcha_secret_key:\n    file: deploy/secrets/run/HCAPTCHA_SECRET_KEY");
        assertThat(blue).isGreaterThan(0);
        assertThat(green).isGreaterThan(blue);
        assertThat(edge).isGreaterThan(green);
        assertThat(compose.substring(blue, green)).contains("target: HCAPTCHA_SECRET_KEY");
        assertThat(compose.substring(green, edge)).contains("target: HCAPTCHA_SECRET_KEY");
    }

    @Test
    void shouldKeepTheHcaptchaSecretOutOfTheEnvironment_whenTheOverlayRuns() throws IOException {
        String compose = Files.readString(COMPOSE);
        String envExample = Files.readString(PROD_ENV_EXAMPLE);

        assertThat(compose).doesNotContain("HCAPTCHA_SECRET_KEY:");
        assertThat(envExample).doesNotContain("HCAPTCHA_SECRET_KEY");
        assertThat(envExample).contains("HCAPTCHA_SITE_KEY=");
    }
}
