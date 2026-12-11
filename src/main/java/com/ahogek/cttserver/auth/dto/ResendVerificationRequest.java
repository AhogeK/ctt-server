package com.ahogek.cttserver.auth.dto;

import com.ahogek.cttserver.common.validation.ValidationConstants;

import jakarta.validation.constraints.Email;
import jakarta.validation.constraints.NotBlank;

import io.swagger.v3.oas.annotations.media.Schema;

/**
 * Resend verification email request DTO.
 *
 * <p>Immutable record with Jakarta Validation annotations for input validation.
 *
 * @param email the email address to resend verification to
 * @param captchaToken optional hCaptcha verification token; required when hCaptcha is configured
 * @author AhogeK [ahogek@gmail.com]
 * @since 2026-03-22
 */
@Schema(description = "Resend verification email request")
public record ResendVerificationRequest(
        @Schema(
                        description = "Email address to resend verification to",
                        example = "unverified@example.com")
                @NotBlank(message = ValidationConstants.MSG_NOT_BLANK)
                @Email(message = ValidationConstants.MSG_EMAIL_INVALID)
                String email,
        @Schema(
                        description =
                                "hCaptcha verification token; required when hCaptcha is configured",
                        example = "10000000-ffff-ffff-ffff-000000000001")
                String captchaToken) {

    /**
     * Compact constructor for normalization.
     *
     * <p>Normalizes email to lowercase and trims whitespace during deserialization.
     *
     * @param email the email address
     */
    public ResendVerificationRequest {
        email = (email == null) ? null : email.trim().toLowerCase();
    }
}
