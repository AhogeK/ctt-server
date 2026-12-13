-- Withdraw terms consent that OAuth registration recorded without any user action.
--
-- Before this migration, OAuth registration wrote the current terms version into the new account.
-- That made the callback report termsExpired=false, so the user never saw the consent dialog.
-- Only accounts whose OAuth binding was created together with the account, whose acceptance
-- timestamp matches creation and which have no TERMS_ACCEPTED record are affected. Password
-- registrations bind OAuth later, so they are preserved without relying on pruned audit rows.
-- Active API keys of affected users are revoked as well: they were minted while consent was
-- implicit and are intentionally exempt from the JWT terms filter.

WITH affected AS (
    SELECT DISTINCT u.id, u.terms_version AS previous_terms_version
    FROM users u
    JOIN user_oauth_accounts oa
      ON oa.user_id = u.id
     AND oa.created_at BETWEEN u.created_at - interval '5 seconds'
                           AND u.created_at + interval '5 seconds'
    WHERE u.terms_accepted_at IS NOT NULL
      AND u.terms_version IS NOT NULL
      AND u.terms_accepted_at BETWEEN u.created_at - interval '5 seconds'
                                   AND u.created_at + interval '5 seconds'
      AND NOT EXISTS (
          SELECT 1
          FROM audit_logs a
          WHERE a.user_id = u.id
            AND a.action = 'TERMS_ACCEPTED'
      )
),
updated AS (
    UPDATE users u
    SET terms_accepted_at = NULL,
        terms_version = NULL,
        version = version + 1
    FROM affected a
    WHERE u.id = a.id
    RETURNING u.id
),
revoked_keys AS (
    UPDATE api_keys k
    SET revoked_at = now(),
        updated_at = now()
    FROM affected a
    WHERE k.user_id = a.id
      AND k.revoked_at IS NULL
    RETURNING k.id, k.user_id
),
terms_audit AS (
    INSERT INTO audit_logs (user_id, action, resource_type, resource_id, severity, details)
    SELECT a.id,
           'TERMS_CONSENT_REVOKED',
           'USER',
           a.id::text,
           'WARNING',
           jsonb_build_object(
               'reason', 'oauth_registration_recorded_terms_without_user_action',
               'ext', jsonb_build_object(
                   'previousTermsVersion', a.previous_terms_version,
                   'source', 'V20261213120000'
               )
           )
    FROM affected a
    JOIN updated up ON up.id = a.id
    RETURNING id
),
api_key_audit AS (
    INSERT INTO audit_logs (user_id, action, resource_type, resource_id, severity, details)
    SELECT k.user_id,
           'API_KEY_REVOKED',
           'API_KEY',
           k.id::text,
           'WARNING',
           jsonb_build_object(
               'reason', 'owner_terms_consent_was_implicit',
               'ext', jsonb_build_object('source', 'V20261213120000')
           )
    FROM revoked_keys k
    RETURNING id
)
SELECT (SELECT count(*) FROM terms_audit) AS revoked_consents,
       (SELECT count(*) FROM api_key_audit) AS revoked_api_keys;
