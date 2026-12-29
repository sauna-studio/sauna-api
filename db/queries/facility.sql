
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

-- name: StaffMembers :many
SELECT m.user_id AS person_id,m.role,n.name,COALESCE(n.revision,0)::integer AS name_revision
FROM public.facility_memberships AS m
LEFT JOIN public.facility_staff_names AS n ON n.facility_id=m.facility_id AND n.user_id=m.user_id
WHERE m.facility_id=sqlc.arg(facility_id) AND m.status='active' AND m.role IN ('owner','manager','staff')
  AND (sqlc.narg(person_id)::uuid IS NULL OR m.user_id=sqlc.narg(person_id)::uuid)
  AND (sqlc.narg(after)::uuid IS NULL OR m.user_id>sqlc.narg(after)::uuid)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=m.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ORDER BY m.user_id LIMIT sqlc.arg('limit');

-- name: AddStaffName :many
INSERT INTO public.facility_staff_names(facility_id,user_id,name,updated_by)
SELECT m.facility_id,m.user_id,sqlc.arg(name)::text,sqlc.arg(subject_id)
FROM public.facility_memberships AS m
WHERE m.facility_id=sqlc.arg(facility_id) AND m.user_id=sqlc.arg(person_id) AND m.status='active'
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=m.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ON CONFLICT DO NOTHING
RETURNING revision;

-- name: ChangeStaffName :many
UPDATE public.facility_staff_names AS n
SET name=sqlc.arg(name)::text,revision=n.revision+1,updated_by=sqlc.arg(subject_id),updated_at=clock_timestamp()
WHERE n.facility_id=sqlc.arg(facility_id) AND n.user_id=sqlc.arg(person_id) AND n.revision=sqlc.arg(expected_revision)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=n.facility_id AND m.user_id=n.user_id
    AND m.status='active')
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=n.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
RETURNING n.revision;

-- name: LockStaffEntries :many
-- Writers of one person's entries take turns. Waiting for each other's rows could deadlock.
SELECT 1::integer AS locked
FROM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    sqlc.arg(facility_id)::uuid::text || ':' || sqlc.arg(person_id)::uuid::text,320));

-- name: StaffShiftRequest :many
SELECT c.shift_id,c.user_id AS registered_by,e.user_id AS person_id,e.kind,c.starts_at,c.ends_at,c.leave_category
FROM public.staff_shift_changes AS c
JOIN public.staff_shifts AS e ON e.facility_id=c.facility_id AND e.id=c.shift_id
WHERE c.facility_id=sqlc.arg(facility_id) AND c.request_id=sqlc.arg(request_id)::uuid
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=c.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp());

-- name: RegisterStaffShift :many
WITH added AS (
    INSERT INTO public.staff_shifts(facility_id,id,user_id,kind,starts_at,ends_at,leave_category)
    SELECT m.facility_id,sqlc.arg(shift_id),m.user_id,sqlc.arg(kind),sqlc.arg(starts_at),sqlc.arg(ends_at),
           sqlc.narg(leave_category)::text
    FROM public.facility_memberships AS m
    WHERE m.facility_id=sqlc.arg(facility_id) AND m.user_id=sqlc.arg(person_id) AND m.status='active'
      AND sqlc.arg(ends_at)::timestamptz>clock_timestamp()
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=m.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
    RETURNING facility_id,id,starts_at,ends_at,leave_category
)
INSERT INTO public.staff_shift_changes(facility_id,shift_id,revision,request_id,user_id,starts_at,ends_at,leave_category,cancelled)
SELECT added.facility_id,added.id,1,sqlc.arg(request_id)::uuid,sqlc.arg(subject_id),added.starts_at,added.ends_at,
       added.leave_category,false
FROM added
RETURNING revision;

-- name: ChangeStaffShift :many
WITH changed AS (
    UPDATE public.staff_shifts AS e
    SET starts_at=sqlc.arg(starts_at),ends_at=sqlc.arg(ends_at),leave_category=sqlc.narg(leave_category)::text
    WHERE e.facility_id=sqlc.arg(facility_id) AND e.id=sqlc.arg(shift_id) AND e.cancelled_at IS NULL
      AND e.ends_at>clock_timestamp() AND sqlc.arg(ends_at)::timestamptz>clock_timestamp()
      AND (e.starts_at>clock_timestamp() OR e.starts_at=sqlc.arg(starts_at)::timestamptz)
      AND sqlc.arg(expected_revision)::integer=(SELECT max(c.revision) FROM public.staff_shift_changes AS c
        WHERE c.facility_id=e.facility_id AND c.shift_id=e.id)
      AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=e.facility_id AND m.user_id=e.user_id
        AND m.status='active')
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=e.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
    RETURNING e.facility_id,e.id,e.starts_at,e.ends_at,e.leave_category
)
INSERT INTO public.staff_shift_changes(facility_id,shift_id,revision,user_id,starts_at,ends_at,leave_category,cancelled)
SELECT changed.facility_id,changed.id,sqlc.arg(expected_revision)::integer+1,sqlc.arg(subject_id),changed.starts_at,
       changed.ends_at,changed.leave_category,false
FROM changed
RETURNING revision;

-- name: CancelStaffShift :many
WITH changed AS (
    UPDATE public.staff_shifts AS e SET cancelled_at=clock_timestamp()
    WHERE e.facility_id=sqlc.arg(facility_id) AND e.id=sqlc.arg(shift_id) AND e.cancelled_at IS NULL
      AND e.ends_at>clock_timestamp()
      AND sqlc.arg(expected_revision)::integer=(SELECT max(c.revision) FROM public.staff_shift_changes AS c
        WHERE c.facility_id=e.facility_id AND c.shift_id=e.id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=e.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
    RETURNING e.facility_id,e.id,e.starts_at,e.ends_at,e.leave_category
)
INSERT INTO public.staff_shift_changes(facility_id,shift_id,revision,user_id,starts_at,ends_at,leave_category,cancelled)
SELECT changed.facility_id,changed.id,sqlc.arg(expected_revision)::integer+1,sqlc.arg(subject_id),changed.starts_at,
       changed.ends_at,changed.leave_category,true
FROM changed
RETURNING revision;

-- name: StaffShifts :many
-- sqlc-swift-nullable: leave_category,revision
-- With shift_id reads that entry even after its cancellation, otherwise the entries that
-- overlap the period. Staff see neither a colleague's leave category nor departed members,
-- nor the revision, which would reveal a changed category.
-- The cursor carries its own position, because the entry it names can move between pages.
SELECT e.id,e.user_id AS person_id,n.name,(m.status='active')::boolean AS member,e.kind,e.starts_at,e.ends_at,
       (CASE WHEN viewer.role IN ('owner','manager') OR e.user_id=viewer.user_id THEN e.leave_category END)::text AS leave_category,
       (e.cancelled_at IS NOT NULL)::boolean AS cancelled,
       (CASE WHEN viewer.role IN ('owner','manager') THEN (SELECT COALESCE(max(c.revision),0) FROM public.staff_shift_changes AS c
        WHERE c.facility_id=e.facility_id AND c.shift_id=e.id) END)::integer AS revision
FROM public.facility_memberships AS viewer
JOIN public.staff_shifts AS e ON e.facility_id=viewer.facility_id
JOIN public.facility_memberships AS m ON m.facility_id=e.facility_id AND m.user_id=e.user_id
LEFT JOIN public.facility_staff_names AS n ON n.facility_id=e.facility_id AND n.user_id=e.user_id
WHERE viewer.facility_id=sqlc.arg(facility_id) AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active'
  AND viewer.role IN ('owner','manager','staff') AND (viewer.role IN ('owner','manager') OR m.status='active')
  AND CASE WHEN sqlc.narg(shift_id)::uuid IS NOT NULL THEN e.id=sqlc.narg(shift_id)::uuid
      ELSE e.cancelled_at IS NULL AND e.starts_at<sqlc.narg(ends_at)::timestamptz
        AND e.ends_at>sqlc.narg(starts_at)::timestamptz END
  AND (sqlc.narg(after_id)::uuid IS NULL
    OR (e.starts_at,e.id)>(sqlc.narg(after_starts_at)::timestamptz,sqlc.narg(after_id)::uuid))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ORDER BY e.starts_at,e.id LIMIT sqlc.arg('limit');

-- name: StaffShiftChanges :many
SELECT c.revision,c.user_id AS changed_by,n.name AS changed_by_name,c.starts_at,c.ends_at,c.leave_category,c.cancelled,c.recorded_at
FROM public.staff_shift_changes AS c
LEFT JOIN public.facility_staff_names AS n ON n.facility_id=c.facility_id AND n.user_id=c.user_id
WHERE c.facility_id=sqlc.arg(facility_id) AND c.shift_id=sqlc.arg(shift_id)
  AND (sqlc.narg(before)::integer IS NULL OR c.revision<sqlc.narg(before)::integer)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=c.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ORDER BY c.revision DESC LIMIT sqlc.arg('limit');
