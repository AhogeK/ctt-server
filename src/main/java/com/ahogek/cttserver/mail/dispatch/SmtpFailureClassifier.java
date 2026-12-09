package com.ahogek.cttserver.mail.dispatch;

import jakarta.mail.MessagingException;
import jakarta.mail.SendFailedException;

import org.springframework.mail.MailAuthenticationException;
import org.springframework.mail.MailSendException;

import java.io.UnsupportedEncodingException;
import java.lang.reflect.Method;
import java.util.ArrayDeque;
import java.util.Collections;
import java.util.Deque;
import java.util.IdentityHashMap;
import java.util.OptionalInt;
import java.util.Set;
import java.util.function.Predicate;

/**
 * Maps a mail delivery exception to a retry decision and a loggable provider status code.
 *
 * <p>RFC 5321 section 4.2.1 defines 4yz replies as transient ("the SMTP client SHOULD try again")
 * and 5yz replies as permanent ("the SMTP client SHOULD NOT repeat the exact request"). See
 * https://www.rfc-editor.org/rfc/rfc5321.html#section-4.2.1. Resend's SMTP endpoint uses the SMTP
 * protocol; its HTTP status classes are not involved in this path.
 *
 * <p>Spring wraps provider exceptions in {@link MailSendException}, and Jakarta Mail keeps SMTP
 * exceptions in both the cause chain and {@link MessagingException#getNextException()}. The SMTP
 * return code is read reflectively from the public {@code getReturnCode()} method so this code does
 * not compile against a provider-only class such as Angus Mail.
 */
public final class SmtpFailureClassifier {

    private static final int MAX_CHAIN_NODES = 64;

    private SmtpFailureClassifier() {}

    public static MailDeliveryFailure classify(Throwable failure) {
        OptionalInt returnCode = findReturnCode(failure);
        if (returnCode.isPresent()) {
            int code = returnCode.getAsInt();
            return new MailDeliveryFailure(Integer.toString(code), code >= 500);
        }
        if (contains(failure, MailAuthenticationException.class)) {
            return new MailDeliveryFailure("AUTH", true);
        }
        if (failure instanceof SendFailedException) {
            return new MailDeliveryFailure(MailDeliveryFailure.UNKNOWN_CODE, false);
        }
        if (failure instanceof MessagingException
                || failure instanceof UnsupportedEncodingException) {
            return new MailDeliveryFailure("LOCAL", true);
        }
        return new MailDeliveryFailure(MailDeliveryFailure.UNKNOWN_CODE, false);
    }

    private static OptionalInt findReturnCode(Throwable failure) {
        final OptionalInt[] result = {OptionalInt.empty()};
        walk(
                failure,
                node -> {
                    OptionalInt code = readReturnCode(node);
                    if (code.isEmpty()) {
                        return false;
                    }
                    result[0] = code;
                    return true;
                });
        return result[0];
    }

    private static OptionalInt readReturnCode(Throwable node) {
        try {
            Method method = node.getClass().getMethod("getReturnCode");
            if (method.getReturnType() != int.class || !method.trySetAccessible()) {
                return OptionalInt.empty();
            }
            Object value = method.invoke(node);
            if (value instanceof Integer code && code >= 400 && code <= 599) {
                return OptionalInt.of(code);
            }
        } catch (ReflectiveOperationException | RuntimeException ignored) {
            // A provider that does not expose an SMTP return code is handled as an unknown failure.
        }
        return OptionalInt.empty();
    }

    private static boolean contains(Throwable failure, Class<? extends Throwable> type) {
        return walk(failure, type::isInstance);
    }

    private static boolean walk(Throwable root, Predicate<Throwable> visitor) {
        Deque<Throwable> pending = new ArrayDeque<>();
        Set<Throwable> visited = Collections.newSetFromMap(new IdentityHashMap<>());
        pending.add(root);
        int examined = 0;
        while (!pending.isEmpty() && examined++ < MAX_CHAIN_NODES) {
            Throwable node = pending.removeFirst();
            if (node == null || !visited.add(node)) {
                continue;
            }
            if (visitor.test(node)) {
                return true;
            }
            if (node instanceof MailSendException mailSendException) {
                for (Exception messageException : mailSendException.getMessageExceptions()) {
                    pending.add(messageException);
                }
            }
            if (node instanceof MessagingException messagingException) {
                Throwable next = messagingException.getNextException();
                if (next != null) {
                    pending.add(next);
                }
            }
            Throwable cause = node.getCause();
            if (cause != null) {
                pending.add(cause);
            }
        }
        return false;
    }
}
