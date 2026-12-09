package com.ahogek.cttserver.mail.dispatch;

/**
 * Classified provider failure for one outbox delivery attempt.
 *
 * <p>{@code statusCode} is safe to log and persist: it is either an SMTP reply code, a small
 * classifier label, or {@code NONE} when the provider returned no reply code. Provider message text
 * is deliberately excluded because it can contain recipient addresses or credentials.
 *
 * @param statusCode SMTP reply code or classifier label
 * @param permanent whether retrying the same request can succeed
 */
public record MailDeliveryFailure(String statusCode, boolean permanent) {

    /** Stable value for structured logs when no SMTP reply code was available. */
    public static final String UNKNOWN_CODE = "NONE";

    public String failureClass() {
        return permanent ? "permanent" : "temporary";
    }
}
