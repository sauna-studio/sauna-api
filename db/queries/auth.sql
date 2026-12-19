-- name: BoundPasskeyWindowLockWait :exec
SET LOCAL lock_timeout = '1s';

-- name: EnsurePasskeyWindow :exec
INSERT INTO public.passkey_request_windows (profile)
VALUES (sqlc.arg(profile)) ON CONFLICT (profile) DO NOTHING;

-- name: LockPasskeyWindow :one
SELECT attempts FROM public.passkey_request_windows
WHERE profile = sqlc.arg(profile) FOR UPDATE;

-- name: CountPasskeyRequest :many
WITH instant AS MATERIALIZED (SELECT clock_timestamp() AS observed_at)
UPDATE public.passkey_request_windows AS w
SET started_at = CASE WHEN w.attempts = 0 OR w.started_at <= instant.observed_at - interval '60 seconds'
                      THEN instant.observed_at ELSE w.started_at END,
    attempts = CASE WHEN w.started_at <= instant.observed_at - interval '60 seconds'
                    THEN 1 ELSE w.attempts + 1 END
FROM instant
WHERE w.profile = sqlc.arg(profile)
  AND (w.attempts < 240 OR w.started_at <= instant.observed_at - interval '60 seconds')
RETURNING w.attempts;

-- name: CredentialAvailability :one
SELECT count(id) AS credential_count
FROM public.passkey_credentials
WHERE id = sqlc.arg(id);

-- name: CredentialForAuthentication :many
SELECT c.user_id::uuid AS user_id, c.user_handle::bytea AS user_handle,
       c.public_key_cose::bytea AS public_key_cose, c.sign_count::bigint AS sign_count,
       c.backup_eligible::boolean AS backup_eligible
FROM passkey_assertion.lock_credential(sqlc.arg(user_id)::uuid, sqlc.arg(id)::bytea) AS c;

-- name: SessionLookup :many
SELECT s.user_id, s.expires_at
FROM public.auth_sessions AS s
WHERE s.token_hash = sqlc.arg(token_hash)
  AND s.origin = sqlc.arg(origin)
  AND s.revoked_at IS NULL
  AND s.created_at <= clock_timestamp()
  AND s.expires_at > clock_timestamp()
  AND EXISTS (
    SELECT 1 FROM public.passkey_credentials AS c
    WHERE c.user_id = s.user_id
      AND c.id = s.credential_id
      AND c.revoked_at IS NULL
  );

-- name: RevokeSession :exec
UPDATE public.auth_sessions SET revoked_at = clock_timestamp()
WHERE token_hash = sqlc.arg(token_hash)
  AND origin = sqlc.arg(origin)
  AND revoked_at IS NULL;

-- name: RevokeAllSessions :exec
UPDATE public.auth_sessions SET revoked_at = clock_timestamp()
WHERE user_id = sqlc.arg(user_id) AND revoked_at IS NULL;

-- name: CreateRegistrationIntent :exec
INSERT INTO public.passkey_registration_intents(challenge_id,user_id,user_handle) VALUES (sqlc.arg(id),sqlc.arg(user_id),sqlc.arg(handle));

-- name: LockRegistrationIntent :many
SELECT user_id,user_handle FROM public.passkey_registration_intents WHERE challenge_id=sqlc.arg(challenge_id) FOR UPDATE;

-- name: CreateUser :exec
INSERT INTO public.users(id) VALUES (sqlc.arg(user_id));

-- name: CreatePasskeyAccount :exec
INSERT INTO public.passkey_accounts(user_id,user_handle) VALUES (sqlc.arg(user_id),sqlc.arg(handle));

-- name: RegisterCredential :exec
INSERT INTO public.passkey_credentials(id,user_id,user_handle,public_key_cose,sign_count,backup_eligible,is_backed_up)
VALUES (sqlc.arg(credential_id),sqlc.arg(user_id),sqlc.arg(handle),sqlc.arg(public_key_cose),sqlc.arg(sign_count),sqlc.arg(backup_eligible),sqlc.arg(is_backed_up));

-- name: DeleteRegistrationIntent :exec
DELETE FROM public.passkey_registration_intents WHERE challenge_id=sqlc.arg(challenge_id);

-- name: CredentialOwner :many
SELECT user_id FROM public.passkey_credentials WHERE id=sqlc.arg(credential_id);

-- name: UpdateLoginCredential :exec
UPDATE public.passkey_credentials SET sign_count=sqlc.arg(new_sign_count),is_backed_up=sqlc.arg(is_backed_up),last_used_at=clock_timestamp() WHERE id=sqlc.arg(credential_id);

-- name: IssueChallenge :many
WITH instant AS MATERIALIZED (SELECT clock_timestamp() AS now)
INSERT INTO public.webauthn_challenges(id,challenge,binding_hash,rp_id,origin,purpose,created_at,expires_at)
SELECT sqlc.arg(id),sqlc.arg(nonce),sqlc.arg(binding_hash),sqlc.arg(rp_id),sqlc.arg(origin),sqlc.arg(purpose),instant.now,
       instant.now + sqlc.arg(ttl_milliseconds)::double precision * interval '1 millisecond'
FROM instant RETURNING id,challenge,expires_at;

-- name: ConsumeChallenge :many
WITH locked AS MATERIALIZED (
    SELECT challenge.id FROM public.webauthn_challenges AS challenge
    WHERE challenge.id=sqlc.arg(id) AND binding_hash=sqlc.arg(binding_hash)
    FOR UPDATE
), instant AS MATERIALIZED (
    SELECT locked.id, clock_timestamp() AS now FROM locked
)
UPDATE public.webauthn_challenges AS c SET consumed_at=instant.now
FROM instant
WHERE c.id=instant.id AND c.binding_hash=sqlc.arg(binding_hash)
  AND c.rp_id=sqlc.arg(rp_id) AND c.origin=sqlc.arg(origin)
  AND c.purpose=sqlc.arg(purpose) AND c.consumed_at IS NULL
  AND c.created_at <= instant.now AND c.expires_at > instant.now
RETURNING c.id,c.challenge,c.expires_at;

-- name: IssueSession :many
WITH instant AS MATERIALIZED (SELECT clock_timestamp() AS now)
INSERT INTO public.auth_sessions(token_hash,user_id,credential_id,origin,created_at,expires_at)
SELECT sqlc.arg(token_hash),sqlc.arg(user_id),sqlc.arg(credential_id),sqlc.arg(origin),instant.now,instant.now+sqlc.arg(ttl_seconds)::double precision*interval '1 second'
FROM instant RETURNING expires_at;

-- name: LockAuthenticationAccount :many
SELECT user_handle FROM public.passkey_accounts WHERE user_id=sqlc.arg(user_id) FOR UPDATE;

-- name: LockVerificationAccount :many
SELECT a.user_handle::bytea AS user_handle
FROM passkey_assertion.lock_account(sqlc.arg(user_id)::uuid) AS a;

-- name: CheckPasskeyConnection :many
SELECT 1::integer AS allowed
WHERE current_user = session_user AND current_user = sqlc.arg(login)::text
  AND current_setting('server_version_num')::integer BETWEEN 180000 AND 189999
  AND current_setting('transaction_isolation') = 'read committed'
  AND current_setting('transaction_read_only') = 'off'
  AND current_database() = sqlc.arg(database_name)::text
  AND ((current_database() = 'sauna_local' AND sqlc.arg(run_id)::text = '')
    OR (current_database() = 'sauna_atlas_replay'
        AND current_setting('sauna.disposable_integration', true) = 'on'
        AND sqlc.arg(run_id)::text <> ''
        AND current_setting('sauna.integration_run', true) = sqlc.arg(run_id)::text))
  AND NOT has_column_privilege('sauna_app','public.passkey_credentials','public_key_cose','SELECT')
  AND NOT has_column_privilege('sauna_assertion','public.passkey_credentials','public_key_cose','SELECT')
  AND NOT has_schema_privilege('sauna_app','passkey_assertion','USAGE')
  AND has_schema_privilege('sauna_assertion','passkey_assertion','USAGE')
  AND CASE WHEN current_user='sauna_assertion' THEN
      has_function_privilege('passkey_assertion.lock_account(uuid)','EXECUTE')
      AND has_function_privilege('passkey_assertion.lock_credential(uuid,bytea)','EXECUTE')
    ELSE true END;

-- name: ManagementIdentity :many
SELECT user_id FROM public.auth_sessions WHERE token_hash=sqlc.arg(token_hash) AND origin=sqlc.arg(origin);

-- name: LockManagementSession :many
WITH locked AS MATERIALIZED (
  SELECT credential_id,created_at,expires_at,revoked_at FROM public.auth_sessions
  WHERE token_hash=sqlc.arg(token_hash) AND user_id=sqlc.arg(user_id) AND origin=sqlc.arg(origin) FOR UPDATE
)
SELECT s.credential_id FROM locked AS s JOIN public.passkey_credentials AS c
  ON c.user_id=sqlc.arg(user_id) AND c.id=s.credential_id
WHERE s.revoked_at IS NULL AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp()
  AND c.revoked_at IS NULL;

-- name: LockAccountSessions :many
SELECT token_hash FROM public.auth_sessions WHERE user_id=sqlc.arg(user_id) ORDER BY token_hash FOR UPDATE;

-- name: ListManagedCredentials :many
SELECT id,created_at,last_used_at FROM public.passkey_credentials WHERE user_id=sqlc.arg(user_id) AND revoked_at IS NULL ORDER BY created_at,id;

-- name: CreateManagementIntent :exec
WITH instant AS MATERIALIZED (SELECT clock_timestamp() AS now)
INSERT INTO public.passkey_management_intents(id,user_id,session_hash,rp_id,origin,action,target_credential_id,challenge,created_at,expires_at)
SELECT sqlc.arg(id),sqlc.arg(user_id),sqlc.arg(token_hash),sqlc.arg(rp_id),sqlc.arg(origin),sqlc.arg(action),sqlc.narg(target),sqlc.arg(nonce),instant.now,instant.now+interval '5 minutes' FROM instant;

-- name: AuthorizeAddition :many
UPDATE public.passkey_management_intents SET authorization_credential_id=sqlc.arg(credential_id),authorized_at=clock_timestamp(),registration_challenge=sqlc.arg(nonce)
WHERE id=sqlc.arg(challenge_id) AND user_id=sqlc.arg(user_id) AND session_hash=sqlc.arg(token_hash) AND authorized_at IS NULL AND expires_at>clock_timestamp()
RETURNING id;

-- name: RegisterAdditionalCredential :exec
INSERT INTO public.passkey_credentials(id,user_id,user_handle,public_key_cose,sign_count,backup_eligible,is_backed_up)
VALUES (sqlc.arg(credential_id),sqlc.arg(user_id),sqlc.arg(handle),sqlc.arg(public_key_cose),sqlc.arg(sign_count),sqlc.arg(backup_eligible),sqlc.arg(is_backed_up));

-- name: LockRevocationTarget :many
SELECT id FROM public.passkey_credentials WHERE user_id=sqlc.arg(user_id) AND id=sqlc.arg(target) AND revoked_at IS NULL FOR UPDATE;

-- name: RevokeCredential :exec
UPDATE public.passkey_credentials SET revoked_at=clock_timestamp() WHERE user_id=sqlc.arg(user_id) AND id=sqlc.arg(target) AND revoked_at IS NULL;

-- name: RecordRevocationAuthorizer :exec
UPDATE public.passkey_management_intents SET authorization_credential_id=sqlc.arg(credential_id),authorized_at=clock_timestamp() WHERE id=sqlc.arg(challenge_id);

-- name: SpendRegistrationIntent :many
WITH locked AS MATERIALIZED (SELECT intent.id FROM public.passkey_management_intents AS intent WHERE intent.id=sqlc.arg(id) AND intent.user_id=sqlc.arg(user_id) AND intent.session_hash=sqlc.arg(token_hash) AND intent.action=sqlc.arg(action) AND intent.rp_id=sqlc.arg(rp_id) AND intent.origin=sqlc.arg(origin) FOR UPDATE),
instant AS MATERIALIZED (SELECT locked.id,clock_timestamp() AS now FROM locked)
UPDATE public.passkey_management_intents AS i SET registration_consumed_at=instant.now FROM instant
WHERE i.id=instant.id AND i.authorized_at IS NOT NULL AND i.registration_challenge IS NOT NULL AND i.registration_consumed_at IS NULL AND i.created_at<=instant.now AND i.expires_at>instant.now
  AND EXISTS(SELECT 1 FROM public.passkey_credentials AS c WHERE c.user_id=i.user_id AND c.id=i.authorization_credential_id AND c.revoked_at IS NULL)
RETURNING i.user_id,i.registration_challenge,i.target_credential_id,i.authorization_credential_id;

-- name: SpendAssertionIntent :many
WITH locked AS MATERIALIZED (SELECT intent.id FROM public.passkey_management_intents AS intent WHERE intent.id=sqlc.arg(id) AND intent.user_id=sqlc.arg(user_id) AND intent.session_hash=sqlc.arg(token_hash) AND intent.action=sqlc.arg(action) AND intent.rp_id=sqlc.arg(rp_id) AND intent.origin=sqlc.arg(origin) FOR UPDATE),
instant AS MATERIALIZED (SELECT locked.id,clock_timestamp() AS now FROM locked)
UPDATE public.passkey_management_intents AS i SET consumed_at=instant.now FROM instant
WHERE i.id=instant.id AND i.consumed_at IS NULL AND i.created_at<=instant.now AND i.expires_at>instant.now
RETURNING i.user_id,i.challenge,i.target_credential_id,i.authorization_credential_id;

-- name: AssertionCredential :many
SELECT c.user_handle::bytea AS user_handle, c.public_key_cose::bytea AS public_key_cose,
       c.sign_count::bigint AS sign_count, c.backup_eligible::boolean AS backup_eligible
FROM passkey_assertion.lock_credential(sqlc.arg(user_id)::uuid, sqlc.arg(id)::bytea) AS c;

-- name: UpdateAssertionCredential :exec
UPDATE public.passkey_credentials SET sign_count=sqlc.arg(new_sign_count),is_backed_up=sqlc.arg(is_backed_up),last_used_at=clock_timestamp() WHERE id=sqlc.arg(id) AND user_id=sqlc.arg(user_id);

-- name: ActiveCredentials :many
SELECT id FROM public.passkey_credentials WHERE user_id=sqlc.arg(user_id) AND revoked_at IS NULL ORDER BY id;

-- name: ValidateSpentIntent :many
WITH locked AS MATERIALIZED (SELECT id,expires_at FROM public.passkey_management_intents WHERE id=sqlc.arg(id) AND session_hash=sqlc.arg(token_hash) AND rp_id=sqlc.arg(rp_id) AND origin=sqlc.arg(origin) FOR UPDATE)
SELECT id FROM locked WHERE expires_at>clock_timestamp();

-- name: BeginTransaction :exec
BEGIN;

-- name: CommitTransaction :exec
COMMIT;

-- name: RollbackTransaction :exec
ROLLBACK;

-- name: BeginSnapshotTransaction :exec
BEGIN ISOLATION LEVEL REPEATABLE READ;

-- name: BoundChallengeCleanupLockWait :exec
SET LOCAL lock_timeout = '1s';

-- name: LockRetiredChallenges :many
WITH candidates AS MATERIALIZED (
    SELECT c.id FROM public.webauthn_challenges AS c
    WHERE c.expires_at <= transaction_timestamp() - interval '24 hours'
    ORDER BY c.expires_at, c.id
    LIMIT 32 FOR UPDATE OF c SKIP LOCKED
), available_intents AS MATERIALIZED (
    SELECT i.challenge_id FROM public.passkey_registration_intents AS i
    JOIN candidates ON candidates.id = i.challenge_id
    FOR UPDATE OF i SKIP LOCKED
)
SELECT candidates.id FROM candidates
WHERE NOT EXISTS (SELECT 1 FROM public.passkey_registration_intents AS r WHERE r.challenge_id = candidates.id)
   OR EXISTS (SELECT 1 FROM available_intents WHERE available_intents.challenge_id = candidates.id);

-- name: DeleteRetiredChallenge :many
DELETE FROM public.webauthn_challenges AS c
WHERE c.id = sqlc.arg(challenge_id)
  AND c.expires_at <= clock_timestamp() - interval '24 hours'
RETURNING c.id;

-- name: CheckChallengeCleanupDatabase :many
SELECT 1::integer AS allowed
WHERE current_setting('sauna.disposable_integration', true) = 'on'
  AND current_database() = 'sauna_atlas_replay'
  AND current_user = 'sauna_app';
