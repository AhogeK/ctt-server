package com.ahogek.cttserver.auth.twofactor.service;

import com.ahogek.cttserver.common.config.properties.TwoFactorProperties;

import org.springframework.stereotype.Component;

import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.SecureRandom;
import java.util.Base64;

import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * Encrypts TOTP secrets at rest with AES-256-GCM.
 *
 * <p>Ciphertext format: {@code v1:<base64 iv>:<base64 ciphertext>}. During rotation a previous key
 * is also tried on decryption, so stored secrets stay readable until they are re-encrypted.
 *
 * @author AhogeK [ahogek@gmail.com]
 * @since 2026-10-30
 */
@Component
public class TotpSecretCipher {

    private static final String VERSION = "v1";
    private static final int IV_BYTES = 12;
    private static final int TAG_BITS = 128;
    private static final SecureRandom RANDOM = new SecureRandom();

    private final SecretKeySpec key;
    private final SecretKeySpec previousKey;

    public TotpSecretCipher(TwoFactorProperties properties) {
        this.key = decodeKey(properties.encryptionKey());
        String previous = properties.previousEncryptionKey();
        this.previousKey = previous == null || previous.isBlank() ? null : decodeKey(previous);
    }

    private static SecretKeySpec decodeKey(String value) {
        return new SecretKeySpec(Base64.getDecoder().decode(value), "AES");
    }

    /**
     * Encrypts a plaintext secret with the current key.
     *
     * @param plaintext the TOTP secret
     * @return versioned ciphertext
     */
    public String encrypt(String plaintext) {
        byte[] iv = new byte[IV_BYTES];
        RANDOM.nextBytes(iv);
        try {
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.ENCRYPT_MODE, key, new GCMParameterSpec(TAG_BITS, iv));
            byte[] ciphertext = cipher.doFinal(plaintext.getBytes(StandardCharsets.UTF_8));
            return VERSION
                    + ":"
                    + Base64.getEncoder().encodeToString(iv)
                    + ":"
                    + Base64.getEncoder().encodeToString(ciphertext);
        } catch (GeneralSecurityException e) {
            throw new IllegalStateException("Unable to encrypt the TOTP secret", e);
        }
    }

    /**
     * Decrypts a versioned ciphertext with the current key, then with the previous key during a
     * rotation.
     *
     * @param ciphertext the stored value
     * @return the plaintext secret
     * @throws IllegalArgumentException when the value is malformed, tampered with, uses an
     *     unsupported version, or neither configured key can decrypt it
     */
    public String decrypt(String ciphertext) {
        String[] parts = ciphertext == null ? new String[0] : ciphertext.split(":", 3);
        if (parts.length != 3 || !VERSION.equals(parts[0])) {
            throw new IllegalArgumentException("Unsupported TOTP ciphertext");
        }
        byte[] iv;
        byte[] encrypted;
        try {
            iv = Base64.getDecoder().decode(parts[1]);
            encrypted = Base64.getDecoder().decode(parts[2]);
        } catch (IllegalArgumentException e) {
            throw new IllegalArgumentException("Invalid TOTP ciphertext", e);
        }
        try {
            return decryptWith(key, iv, encrypted);
        } catch (GeneralSecurityException | IllegalArgumentException currentFailure) {
            if (previousKey == null) {
                throw new IllegalArgumentException("Invalid TOTP ciphertext", currentFailure);
            }
            try {
                return decryptWith(previousKey, iv, encrypted);
            } catch (GeneralSecurityException | IllegalArgumentException previousFailure) {
                throw new IllegalArgumentException("Invalid TOTP ciphertext", previousFailure);
            }
        }
    }

    private String decryptWith(SecretKeySpec key, byte[] iv, byte[] encrypted)
            throws GeneralSecurityException {
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(TAG_BITS, iv));
        return new String(cipher.doFinal(encrypted), StandardCharsets.UTF_8);
    }
}
