
-- name: ListProducts :many
SELECT p.id, p.name
FROM public.facility_memberships AS m
LEFT JOIN public.products AS p ON p.facility_id = m.facility_id
WHERE m.facility_id = sqlc.arg(facility_id) AND m.user_id = sqlc.arg(subject_id)
  AND m.status = 'active' AND m.role IN ('owner', 'manager', 'staff')
  AND (sqlc.arg(unbound)::boolean OR EXISTS (
    SELECT 1 FROM public.auth_sessions AS s
    JOIN public.passkey_credentials AS c ON c.id=s.credential_id AND c.user_id=s.user_id
    WHERE s.token_hash=sqlc.narg(session_hash) AND s.origin=sqlc.narg(session_origin)
      AND s.user_id=sqlc.arg(subject_id) AND s.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp()
      AND c.revoked_at IS NULL
  ))
ORDER BY p.id LIMIT sqlc.arg('limit');

-- name: Product :many
SELECT p.id, p.name FROM public.products AS p
WHERE p.facility_id = sqlc.arg(facility_id) AND p.id = sqlc.arg(id)
  AND EXISTS (
    SELECT 1 FROM public.facility_memberships AS m
    WHERE m.facility_id = p.facility_id AND m.user_id = sqlc.arg(subject_id)
      AND m.status = 'active' AND m.role IN ('owner', 'manager', 'staff')
  )
  AND (sqlc.arg(unbound)::boolean OR EXISTS (
    SELECT 1 FROM public.auth_sessions AS s
    JOIN public.passkey_credentials AS c ON c.id=s.credential_id AND c.user_id=s.user_id
    WHERE s.token_hash=sqlc.narg(session_hash) AND s.origin=sqlc.narg(session_origin)
      AND s.user_id=sqlc.arg(subject_id) AND s.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp()
      AND c.revoked_at IS NULL
  ));

-- name: RenameProduct :many
UPDATE public.products AS p SET name = sqlc.arg(name)
WHERE p.facility_id = sqlc.arg(facility_id) AND p.id = sqlc.arg(id)
  AND EXISTS (
    SELECT 1 FROM public.facility_memberships AS m
    WHERE m.facility_id = p.facility_id AND m.user_id = sqlc.arg(subject_id)
      AND m.status = 'active' AND m.role IN ('owner', 'manager')
  )
  AND (sqlc.arg(unbound)::boolean OR EXISTS (
    SELECT 1 FROM public.auth_sessions AS s
    JOIN public.passkey_credentials AS c ON c.id=s.credential_id AND c.user_id=s.user_id
    WHERE s.token_hash=sqlc.narg(session_hash) AND s.origin=sqlc.narg(session_origin)
      AND s.user_id=sqlc.arg(subject_id) AND s.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp()
      AND c.revoked_at IS NULL
  ))
RETURNING p.id, p.name;

-- name: StaffFacilities :many
-- sqlc-swift-nullable: id,name,role
-- The session row remains when the person belongs to no facility (sauna-api#101).
SELECT m.facility_id AS id,m.name,m.role
FROM public.auth_sessions AS s
JOIN public.passkey_credentials AS c ON c.id=s.credential_id AND c.user_id=s.user_id
LEFT JOIN LATERAL (
    SELECT member.facility_id,f.name,member.role
    FROM public.facility_memberships AS member
    JOIN public.facilities AS f ON f.id=member.facility_id
    WHERE member.user_id=s.user_id AND member.status='active' AND member.role IN ('owner','manager','staff')
      AND (sqlc.narg(after)::uuid IS NULL OR member.facility_id>sqlc.narg(after)::uuid)
    ORDER BY member.facility_id LIMIT sqlc.arg('limit')
) AS m ON true
WHERE s.token_hash=sqlc.arg(session_hash) AND s.origin=sqlc.arg(session_origin)
  AND s.user_id=sqlc.arg(subject_id) AND s.revoked_at IS NULL
  AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp() AND c.revoked_at IS NULL
ORDER BY m.facility_id;
