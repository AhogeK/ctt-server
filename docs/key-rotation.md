# Key Rotation

This runbook rotates the secrets used by login sessions, two-factor secrets, and GitHub OAuth. It
covers the code as shipped: new JWT access tokens are signed with `JWT_SECRET_KEY`, old ones are
still verified through `JWT_PREVIOUS_SECRET_KEY`, and TOTP secrets are decrypted with
`TOTP_PREVIOUS_ENCRYPTION_KEY` when that overlap key is configured.

Secrets are edited in the SOPS payload and rendered as files; they never enter the Compose
environment. Commands below run on the deployment host unless a step says otherwise. Replace the
angle-bracket placeholders; do not paste real key material into a shell history or a log.

## Keys and overlap windows

| Rotation | New key | Overlap key | Retain overlap for |
| --- | --- | --- | --- |
| JWT signing | `JWT_SECRET_KEY` | `JWT_PREVIOUS_SECRET_KEY` | At least one access-token lifetime after the last token was issued with the old key. The configured lifetime is 15 minutes. An expired token is still rejected by normal timestamp validation. |
| TOTP secret encryption | `TOTP_ENCRYPTION_KEY` | `TOTP_PREVIOUS_ENCRYPTION_KEY` | Until no stored ciphertext uses the old key. A TOTP code's 30-second period is not the lifetime of the encrypted secret. |
| GitHub OAuth client secret | `GITHUB_CLIENT_SECRET` | none in the application | Only until in-flight authorization callbacks have finished. Active JWT and refresh sessions are unaffected. |
| GitHub token encryption (separate rotation) | `OAUTH_TOKEN_ENCRYPTION_KEY` | none in the application | Re-encrypt all stored OAuth tokens with `TokenKeyRotationService` before retiring the old key. |

Absent or blank overlap values are ignored; they are the normal steady state. A configured
nonblank value must pass validation: a JWT key shorter than 32 characters, a TOTP value that is
not base64 or does not decode to 32 bytes, and any development literal are rejected at startup
(and by the production guard under the `prod` profile).

## Before starting

```bash
cd <checkout>
./gradlew test \
  --tests 'com.ahogek.cttserver.auth.config.JwtKeyRotationTest' \
  --tests 'com.ahogek.cttserver.auth.twofactor.service.TotpKeyRotationTest' \
  --tests 'com.ahogek.cttserver.common.config.ProductionConfigurationGuardTest'
./gradlew spotlessCheck
```

Take the current values from the encrypted payload, not from a running container, and keep them in
the operator's secure store for rollback. Generate fresh values with:

```bash
openssl rand -base64 32   # JWT signing key (44 characters)
openssl rand -base64 32   # base64-encoded 32-byte AES key for TOTP
```

## JWT signing key

1. Edit the production payload: `sops deploy/secrets/secrets.prod.enc.yaml`.
2. Set `JWT_SECRET_KEY` to the new value and `JWT_PREVIOUS_SECRET_KEY` to the exact value that was
   in `JWT_SECRET_KEY` before this change. Keep both in the payload for the first release.
3. Render and deploy the signed image as usual:

   ```bash
   ./deploy/secrets/render.sh --env prod
   deploy/verify-image.sh "$IMAGE"
   ./deploy/prod/release.sh --next --image "$IMAGE" --observe 300
   ```

4. Verify that a token issued before the cutover still reaches a protected endpoint while the
   overlap key is configured:

   ```bash
   curl -sS -o /dev/null -w '%{http_code}\n' \
     -H "Authorization: Bearer $OLD_ACCESS_TOKEN" \
     https://<host>/ctt-server/api/v1/users/me
   ```

   Expect `200`. A fresh login must also return `200`. Do not write the token to a file or log.

5. Wait one full access-token lifetime (15 minutes) from the last use of the old signing key.
6. Edit the payload again, remove `JWT_PREVIOUS_SECRET_KEY`, render, and release a new signed image.
   After this second release an old token is rejected with `401`; a new token still returns `200`.
   A token that expired during the wait is rejected even while the overlap key is present.

No session is revoked by the signing-key change: refresh tokens are opaque database rows and are
not signed with `JWT_SECRET_KEY`.

## TOTP encryption key

The application encrypts new TOTP secrets with `TOTP_ENCRYPTION_KEY` and, when configured, decrypts
old ciphertexts with `TOTP_PREVIOUS_ENCRYPTION_KEY`. It does not rewrite old rows automatically.

1. Edit the payload: `sops deploy/secrets/secrets.prod.enc.yaml`.
2. Set `TOTP_ENCRYPTION_KEY` to the new base64 key and `TOTP_PREVIOUS_ENCRYPTION_KEY` to the exact
   previous value.
3. Render and release as for the JWT rotation. Do not remove the old key in the same release.
4. Verify on the deployed stack by completing a 2FA login for an account enrolled before the
   cutover. A successful challenge proves that an old ciphertext decrypts. Verify a fresh TOTP
   enrollment as well; it must produce and decrypt a `v1:` ciphertext with the new key.
5. Re-enroll every affected account, or migrate the stored ciphertexts, before retiring the old
   key. Until then, keep `TOTP_PREVIOUS_ENCRYPTION_KEY` in the payload. Treat the offsite backup
   lifetime (four weekly copies, about 28 days) as the lower bound for retaining the old key:
   restored copies still contain old ciphertexts.
6. Remove `TOTP_PREVIOUS_ENCRYPTION_KEY` only after every retained copy and every active account is
   known to use the new key, then render and release again. Removing it earlier makes affected
   accounts fail 2FA rather than silently choosing another key.

## GitHub OAuth client secret

`GitHubOAuthClient` sends `GITHUB_CLIENT_SECRET` only in the authorization-code exchange. It does
not sign access tokens and is not consulted when an existing request is authenticated, so no code
or overlap key is needed to keep active sessions valid.

1. Create the new secret with the OAuth provider. If the provider permits two active secrets,
   register the new one before retiring the old one; otherwise do the switch at a quiet time.
2. Set `GITHUB_CLIENT_SECRET` in `sops deploy/secrets/secrets.prod.enc.yaml`, render, and release.
3. Run one new GitHub login end to end. A callback already in flight at cutover cannot be replayed:
   the state parameter is consumed before the code exchange, so that user must restart the login
   flow. Existing users do not have to log in again.

`OAUTH_TOKEN_ENCRYPTION_KEY` is different: it encrypts stored GitHub tokens and has no runtime
fallback. To rotate it, construct an `AesGcmTokenEncryptor` for each key and call
`TokenKeyRotationService.rotateKeys(oldEncryptor, newEncryptor)` before switching the deployed
configuration to the new key. A failure aborts the transaction; check the reported account count
and the service log before removing the old key.

## Rollback

Secrets are files mounted by both colours from the same rendered directory. Always restore the
payload and re-render before switching traffic back:

```bash
# restore the saved payload values in sops deploy/secrets/secrets.prod.enc.yaml
./deploy/secrets/render.sh --env prod
./deploy/prod/release.sh --rollback
```

For JWT, restoring both the original current key and the overlap key keeps tokens from both sides
of the cutover valid. For TOTP, restore the old encryption key as current and keep the newer key as
the overlap value if any ciphertext was written with it. For the OAuth client secret, restore the
provider secret and the payload value; in-flight callbacks need a retry, but existing sessions stay
valid. Do not roll back by switching traffic alone while the rendered files still hold the failed
keys.

## Verification checklist

```bash
for container in ctt-prod-app-blue ctt-prod-app-green; do
  # no secret value appears in a container environment (empty output expected)
  docker inspect "$container" --format '{{json .Config.Env}}' |
    grep -E 'JWT_SECRET_KEY|JWT_PREVIOUS_SECRET_KEY|TOTP_ENCRYPTION_KEY|TOTP_PREVIOUS_ENCRYPTION_KEY|GITHUB_CLIENT_SECRET' || true

  # overlap files exist and keep the rendered mode
  docker exec "$container" ls -l /run/secrets/JWT_PREVIOUS_SECRET_KEY /run/secrets/TOTP_PREVIOUS_ENCRYPTION_KEY
done

# the production guard accepted the rendered configuration
journalctl -u <service> | grep 'Production configuration accepted'

# readiness on both loopback management ports; after --next the active colour can be blue or green
for port in 8081 8082; do
  curl -fsS "http://127.0.0.1:${port}/actuator/health/readiness"
done
```

The rotation is complete only when the protected endpoint returns `200` for both a pre-cutover
token during the JWT overlap and a fresh login, a pre-cutover TOTP account completes 2FA, and a new
GitHub login succeeds.
