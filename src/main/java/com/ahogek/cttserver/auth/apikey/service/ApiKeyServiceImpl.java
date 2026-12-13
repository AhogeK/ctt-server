package com.ahogek.cttserver.auth.apikey.service;

import com.ahogek.cttserver.audit.enums.AuditAction;
import com.ahogek.cttserver.audit.enums.ResourceType;
import com.ahogek.cttserver.audit.service.AuditLogService;
import com.ahogek.cttserver.auth.apikey.crypto.ApiKeyHasher;
import com.ahogek.cttserver.auth.apikey.dto.ApiKeyResponse;
import com.ahogek.cttserver.auth.apikey.dto.CreateApiKeyRequest;
import com.ahogek.cttserver.auth.apikey.dto.CreateApiKeyResponse;
import com.ahogek.cttserver.auth.apikey.entity.ApiKey;
import com.ahogek.cttserver.auth.apikey.repository.ApiKeyRepository;
import com.ahogek.cttserver.common.config.properties.SecurityProperties;
import com.ahogek.cttserver.common.config.properties.TermsProperties;
import com.ahogek.cttserver.common.exception.ConflictException;
import com.ahogek.cttserver.common.exception.ErrorCode;
import com.ahogek.cttserver.common.exception.ForbiddenException;
import com.ahogek.cttserver.common.exception.NotFoundException;
import com.ahogek.cttserver.common.exception.UnauthorizedException;
import com.ahogek.cttserver.user.entity.User;
import com.ahogek.cttserver.user.enums.UserStatus;
import com.ahogek.cttserver.user.repository.UserRepository;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.time.Duration;
import java.time.Instant;
import java.util.UUID;

/**
 * Default implementation of {@link ApiKeyService}.
 *
 * <p>Issues new API keys (returning the raw secret exactly once) and revokes existing keys. All
 * operations enforce BOLA protection by verifying the key belongs to the requesting user.
 *
 * @author AhogeK [ahogek@gmail.com]
 * @since 2026-07-09
 */
@Service
public class ApiKeyServiceImpl implements ApiKeyService {

    private static final Logger log = LoggerFactory.getLogger(ApiKeyServiceImpl.class);

    /**
     * Minimum age of {@code last_used_at} before an authentication writes it again.
     *
     * <p>{@code last_used_at} is read as "is this key in use" and is exported for the account
     * owner; neither needs second-level precision. One hour turns a per-request UPDATE into at most
     * 24 writes a day per key, on a path that already does a hash lookup and a heartbeat write per
     * request.
     */
    private static final Duration LAST_USED_WRITE_INTERVAL = Duration.ofHours(1);

    private final ApiKeyRepository apiKeyRepository;
    private final UserRepository userRepository;
    private final ApiKeyHasher apiKeyHasher;
    private final AuditLogService auditLogService;
    private final TermsProperties termsProperties;
    private final int maxKeysPerUser;

    public ApiKeyServiceImpl(
            ApiKeyRepository apiKeyRepository,
            UserRepository userRepository,
            ApiKeyHasher apiKeyHasher,
            AuditLogService auditLogService,
            SecurityProperties securityProperties,
            TermsProperties termsProperties) {
        this.apiKeyRepository = apiKeyRepository;
        this.userRepository = userRepository;
        this.apiKeyHasher = apiKeyHasher;
        this.auditLogService = auditLogService;
        this.termsProperties = termsProperties;
        this.maxKeysPerUser = securityProperties.apiKey().maxKeysPerUser();
    }

    @Override
    @Transactional
    public CreateApiKeyResponse createApiKey(UUID userId, CreateApiKeyRequest request) {
        User user =
                userRepository
                        .findById(userId)
                        .orElseThrow(() -> new NotFoundException(ErrorCode.USER_004));

        // A deleted account must not be able to obtain a credential. The scope aspect only enforces
        // scopes for API-key callers, so a session token minted before the deletion reaches this
        // method, and without this check it would issue a key for an account that no longer exists.
        if (user.getStatus() != UserStatus.ACTIVE) {
            throw createUserInactiveException(user.getStatus());
        }

        // A web token minted before consent was revoked can still be valid for its TTL.
        // Checking the persisted version prevents that window from minting a durable API key that
        // bypasses the JWT terms gate forever.
        String currentTerms = termsProperties.currentVersion();
        if (currentTerms == null
                || currentTerms.isBlank()
                || !currentTerms.equals(user.getTermsVersion())) {
            throw new ForbiddenException(ErrorCode.AUTH_019, "Terms not accepted");
        }

        long activeCount = apiKeyRepository.countByUserIdAndRevokedAtIsNull(userId);
        if (activeCount >= maxKeysPerUser) {
            throw new ConflictException(ErrorCode.AUTH_024);
        }

        String rawKey = apiKeyHasher.generateRawKey();
        String keyHash = apiKeyHasher.hashKey(rawKey);
        String keyPrefix = extractPrefix(rawKey);

        ApiKey apiKey = new ApiKey();
        apiKey.setUser(user);
        apiKey.setKeyPrefix(keyPrefix);
        apiKey.setKeyHash(keyHash);
        apiKey.setName(request.name());
        apiKey.setScopes(request.scopes());
        if (request.expiresAt() != null) {
            apiKey.setExpiresAt(request.expiresAt().toInstant());
        }

        ApiKey saved = apiKeyRepository.saveAndFlush(apiKey);

        auditLogService.logSuccess(
                userId,
                AuditAction.API_KEY_CREATED,
                ResourceType.API_KEY,
                saved.getId().toString());

        log.debug("Created API key {} for user {}", saved.getId(), userId);

        return new CreateApiKeyResponse(rawKey, ApiKeyResponse.fromEntity(saved));
    }

    @Override
    @Transactional
    public void revokeApiKey(UUID userId, UUID id) {
        ApiKey apiKey =
                apiKeyRepository
                        .findByIdAndUserId(id, userId)
                        .orElseThrow(() -> new NotFoundException(ErrorCode.AUTH_010));

        if (apiKey.getRevokedAt() != null) {
            return;
        }

        apiKey.revoke(Instant.now());
        apiKeyRepository.save(apiKey);

        auditLogService.logSuccess(
                userId, AuditAction.API_KEY_REVOKED, ResourceType.API_KEY, id.toString());

        log.debug("Revoked API key {} for user {}", id, userId);
    }

    @Override
    @Transactional
    public void deleteApiKey(UUID userId, UUID id) {
        ApiKey apiKey =
                apiKeyRepository
                        .findByIdAndUserId(id, userId)
                        .orElseThrow(() -> new NotFoundException(ErrorCode.AUTH_010));

        if (apiKey.isActive()) {
            throw new ConflictException(ErrorCode.AUTH_023);
        }

        auditLogService.logSuccess(
                userId, AuditAction.API_KEY_DELETED, ResourceType.API_KEY, id.toString());

        apiKeyRepository.delete(apiKey);

        log.debug("Deleted API key {} for user {}", id, userId);
    }

    private static String extractPrefix(String rawKey) {
        return rawKey.substring(0, ApiKeyHasher.KEY_PREFIX_LENGTH);
    }

    /**
     * Maps user status to semantic error codes, matching the JWT auth path mapping in {@code
     * SpringSecurityCurrentUserProvider}.
     *
     * @param status the inactive user status
     * @return ForbiddenException with appropriate error code
     */
    private static ForbiddenException createUserInactiveException(UserStatus status) {
        return switch (status) {
            case PENDING_VERIFICATION ->
                    new ForbiddenException(ErrorCode.AUTH_006, "Email verification required");
            case LOCKED -> new ForbiddenException(ErrorCode.AUTH_004, "Account is locked");
            case SUSPENDED -> new ForbiddenException(ErrorCode.AUTH_005, "Account is suspended");
            case DELETED -> new ForbiddenException(ErrorCode.AUTH_022, "Account is deactivated");
            default ->
                    new ForbiddenException(ErrorCode.AUTH_022, "Account is not active: " + status);
        };
    }

    @Override
    @Transactional
    public ApiKey validateAndTouch(String rawKey) {
        String keyHash = apiKeyHasher.hashKey(rawKey);
        Instant now = Instant.now();

        ApiKey apiKey =
                apiKeyRepository
                        .findByKeyHash(keyHash)
                        .orElseThrow(() -> new NotFoundException(ErrorCode.AUTH_010));

        if (apiKey.getRevokedAt() != null) {
            throw new ForbiddenException(ErrorCode.AUTH_012);
        }

        if (apiKey.getExpiresAt() != null && !apiKey.getExpiresAt().isAfter(now)) {
            throw new UnauthorizedException(ErrorCode.AUTH_011);
        }

        User user = apiKey.getUser();
        if (user == null) {
            throw new NotFoundException(ErrorCode.AUTH_010);
        }
        if (user.getStatus() != UserStatus.ACTIVE) {
            throw createUserInactiveException(user.getStatus());
        }

        // Throttled: lastUsedAt answers "is this key in use", not "exactly when did it fire".
        // Every API-key request used to UPDATE this row (406-540 sync polls/day/device plus stats
        // reads), so an unchanged value is not written again inside the window.
        Instant lastUsedAt = apiKey.getLastUsedAt();
        if (lastUsedAt == null || lastUsedAt.isBefore(now.minus(LAST_USED_WRITE_INTERVAL))) {
            apiKey.touchLastUsed(now);
            apiKeyRepository.save(apiKey);
        }

        return apiKey;
    }
}
