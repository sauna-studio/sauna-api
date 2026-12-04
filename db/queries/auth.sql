-- name: CredentialAvailability :one
SELECT count(id) AS credential_count
FROM public.passkey_credentials
WHERE id = sqlc.arg(id);

-- name: CredentialForAuthentication :many
SELECT user_id, user_handle, public_key_cose, sign_count, backup_eligible
FROM public.passkey_credentials
WHERE id = sqlc.arg(id) AND revoked_at IS NULL
FOR UPDATE;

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
