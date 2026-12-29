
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

-- name: BookingAccess :many
-- Old drafts have no hold and no conversation. The relying party decides the side, not the account.
SELECT 1::integer AS allowed
FROM public.reservation_holds AS r
WHERE r.facility_id=sqlc.arg(facility_id) AND r.reservation_id=sqlc.arg(reservation_id)
  AND CASE WHEN sqlc.arg(as_customer)::boolean THEN r.user_id=sqlc.arg(subject_id)
      ELSE EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=r.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager','staff')) END
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp());

-- name: LockBookingSender :many
-- Counts across a customer's bookings are only exact when their messages take turns.
SELECT 1::integer AS locked
FROM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    sqlc.arg(facility_id)::uuid::text || ':' || sqlc.arg(subject_id)::uuid::text,610));

-- name: OpenConversation :exec
INSERT INTO public.booking_conversations(facility_id,reservation_id)
SELECT r.facility_id,r.reservation_id
FROM public.reservation_holds AS r
WHERE r.facility_id=sqlc.arg(facility_id) AND r.reservation_id=sqlc.arg(reservation_id)
  AND CASE WHEN sqlc.arg(as_customer)::boolean THEN r.user_id=sqlc.arg(subject_id)
      ELSE EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=r.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager','staff')) END
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ON CONFLICT DO NOTHING;

-- name: LockConversation :many
SELECT c.last_number,c.handled_number
FROM public.booking_conversations AS c
WHERE c.facility_id=sqlc.arg(facility_id) AND c.reservation_id=sqlc.arg(reservation_id)
  AND EXISTS (SELECT 1 FROM public.reservation_holds AS r WHERE r.facility_id=c.facility_id
    AND r.reservation_id=c.reservation_id AND CASE WHEN sqlc.arg(as_customer)::boolean THEN r.user_id=sqlc.arg(subject_id)
      ELSE EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=r.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager','staff')) END)
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
FOR UPDATE OF c;

-- name: BookingMessageRequest :many
SELECT m.number,m.sender_id,m.from_customer,m.body
FROM public.booking_messages AS m
WHERE m.facility_id=sqlc.arg(facility_id) AND m.reservation_id=sqlc.arg(reservation_id)
  AND m.request_id=sqlc.arg(request_id)
  AND EXISTS (SELECT 1 FROM public.reservation_holds AS r WHERE r.facility_id=m.facility_id
    AND r.reservation_id=m.reservation_id AND CASE WHEN sqlc.arg(as_customer)::boolean THEN r.user_id=sqlc.arg(subject_id)
      ELSE EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=r.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager','staff')) END)
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp());

-- name: RecentCustomerMessages :many
SELECT count(*)::bigint AS total
FROM public.booking_messages AS m
WHERE m.facility_id=sqlc.arg(facility_id) AND m.sender_id=sqlc.arg(subject_id) AND m.from_customer
  AND m.sent_at>clock_timestamp()-'1 hour'::interval
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp());

-- name: AddBookingMessage :many
-- The caller holds the conversation, so the number and the time follow the order of the messages.
WITH advanced AS (
    UPDATE public.booking_conversations AS c
    SET last_number=c.last_number+1,last_message_at=clock_timestamp(),
        last_customer_number=CASE WHEN sqlc.arg(as_customer)::boolean THEN c.last_number+1 ELSE c.last_customer_number END,
        handled_number=greatest(c.handled_number,sqlc.arg(seen_number)::integer)
    WHERE c.facility_id=sqlc.arg(facility_id) AND c.reservation_id=sqlc.arg(reservation_id)
      AND sqlc.arg(seen_number)::integer<=c.last_number
  AND EXISTS (SELECT 1 FROM public.reservation_holds AS r WHERE r.facility_id=c.facility_id
    AND r.reservation_id=c.reservation_id AND CASE WHEN sqlc.arg(as_customer)::boolean THEN r.user_id=sqlc.arg(subject_id)
      ELSE EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=r.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager','staff')) END)
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
    RETURNING c.facility_id,c.reservation_id,c.last_number,c.last_message_at
)
INSERT INTO public.booking_messages(facility_id,reservation_id,number,request_id,sender_id,from_customer,body,sent_at)
SELECT advanced.facility_id,advanced.reservation_id,advanced.last_number,sqlc.arg(request_id),sqlc.arg(subject_id),
       sqlc.arg(as_customer)::boolean,sqlc.arg(body),advanced.last_message_at
FROM advanced
RETURNING number;

-- name: DismissBookingMessages :many
UPDATE public.booking_conversations AS c
SET handled_number=sqlc.arg(seen_number)::integer,dismissed_by=sqlc.arg(subject_id)::uuid,dismissed_at=clock_timestamp()
WHERE c.facility_id=sqlc.arg(facility_id) AND c.reservation_id=sqlc.arg(reservation_id)
  AND sqlc.arg(seen_number)::integer>c.handled_number AND sqlc.arg(seen_number)::integer<=c.last_number
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=c.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
RETURNING c.handled_number;

-- name: CustomerBookingMessages :many
-- Customers never learn who answered for the facility.
SELECT m.number,m.from_customer,m.body,m.sent_at
FROM public.booking_messages AS m
JOIN public.reservation_holds AS r ON r.facility_id=m.facility_id AND r.reservation_id=m.reservation_id
WHERE m.facility_id=sqlc.arg(facility_id) AND m.reservation_id=sqlc.arg(reservation_id) AND r.user_id=sqlc.arg(subject_id)
  AND (sqlc.narg(before)::integer IS NULL OR m.number<sqlc.narg(before)::integer)
  AND (sqlc.narg(after)::integer IS NULL OR m.number>sqlc.narg(after)::integer)
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ORDER BY CASE WHEN sqlc.narg(after)::integer IS NOT NULL THEN m.number END,m.number DESC LIMIT sqlc.arg('limit');

-- name: StaffBookingMessages :many
-- sqlc-swift-nullable: sender_id
-- Names the colleague who answered, but not the customer.
SELECT m.number,m.from_customer,m.body,m.sent_at,
       (CASE WHEN NOT m.from_customer THEN m.sender_id END)::uuid AS sender_id,n.name AS sender_name
FROM public.booking_messages AS m
LEFT JOIN public.facility_staff_names AS n ON n.facility_id=m.facility_id AND n.user_id=m.sender_id AND NOT m.from_customer
WHERE m.facility_id=sqlc.arg(facility_id) AND m.reservation_id=sqlc.arg(reservation_id)
  AND (sqlc.narg(before)::integer IS NULL OR m.number<sqlc.narg(before)::integer)
  AND (sqlc.narg(after)::integer IS NULL OR m.number>sqlc.narg(after)::integer)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=m.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ORDER BY CASE WHEN sqlc.narg(after)::integer IS NOT NULL THEN m.number END,m.number DESC LIMIT sqlc.arg('limit');

-- name: StaffConversations :many
-- With reservation_id reads that booking even before its first message, otherwise the latest conversations.
-- The page is chosen from the summary first, so its cost does not grow with the history.
-- Once a checkout began, the deadline alone does not show that the booking expired.
WITH latest AS (
    SELECT c.facility_id,c.reservation_id
    FROM public.booking_conversations AS c
    WHERE sqlc.narg(reservation_id)::uuid IS NULL AND c.facility_id=sqlc.arg(facility_id)
      AND (NOT sqlc.arg(only_waiting)::boolean OR c.last_customer_number>c.handled_number)
      AND (sqlc.narg(after_id)::uuid IS NULL OR (c.last_message_at,c.reservation_id)<
           ('epoch'::timestamptz+sqlc.narg(after_microseconds)::bigint*'1 microsecond'::interval,sqlc.narg(after_id)::uuid))
    ORDER BY c.last_message_at DESC,c.reservation_id DESC LIMIT sqlc.arg('limit')
), chosen AS (
    SELECT latest.facility_id,latest.reservation_id FROM latest
    UNION ALL
    SELECT one.facility_id,one.reservation_id FROM public.reservation_holds AS one
    WHERE one.facility_id=sqlc.arg(facility_id) AND one.reservation_id=sqlc.narg(reservation_id)::uuid
)
SELECT r.reservation_id,COALESCE(c.last_number,0)::integer AS last_number,
       COALESCE(c.last_customer_number>c.handled_number,false)::boolean AS waiting,
       COALESCE((extract(epoch FROM c.last_message_at)*1000000)::bigint,0)::bigint AS last_message_microseconds,
       (CASE WHEN r.reservation_status='pending_payment' AND h.expires_at<=clock_timestamp()
          AND NOT EXISTS (SELECT 1 FROM public.checkout_attempts AS a
                          WHERE a.facility_id=r.facility_id AND a.reservation_id=r.reservation_id)
        THEN 'expired' ELSE r.reservation_status END)::text AS status,
       visit.starts_at::timestamptz AS starts_at,visit.ends_at::timestamptz AS ends_at,visit.products::text AS products
FROM chosen
JOIN public.reservation_holds AS r ON r.facility_id=chosen.facility_id AND r.reservation_id=chosen.reservation_id
JOIN public.inventory_holds AS h ON h.facility_id=r.facility_id AND h.id=r.hold_id AND h.user_id=r.user_id
CROSS JOIN LATERAL (
    SELECT min(i.starts_at) AS starts_at,max(i.ends_at) AS ends_at,
           json_agg(i.product_name_snapshot ORDER BY i.starts_at,i.id) AS products
    FROM public.reservation_items AS i WHERE i.facility_id=r.facility_id AND i.reservation_id=r.reservation_id
    HAVING count(*)>0
) AS visit
LEFT JOIN public.booking_conversations AS c ON c.facility_id=r.facility_id AND c.reservation_id=r.reservation_id
WHERE EXISTS (SELECT 1 FROM public.facility_memberships AS viewer WHERE viewer.facility_id=r.facility_id
    AND viewer.user_id=sqlc.arg(subject_id) AND viewer.status='active' AND viewer.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ORDER BY c.last_message_at DESC,r.reservation_id DESC;
