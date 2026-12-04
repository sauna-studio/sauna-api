
-- name: CreateResource :many
INSERT INTO public.inventory_resources(facility_id,id,kind,name,capacity)
SELECT sqlc.arg(facility_id),sqlc.arg(id),sqlc.arg(kind),sqlc.arg(name),sqlc.arg(capacity)
FROM public.facility_memberships AS m
WHERE m.facility_id=sqlc.arg(facility_id) AND m.user_id=sqlc.arg(subject_id)
  AND m.status='active' AND m.role IN ('owner','manager')
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS c
    ON c.id=s.credential_id AND c.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND c.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
RETURNING facility_id,id,kind,name,capacity,enabled;

-- name: Resource :many
SELECT r.facility_id,r.id,r.kind,r.name,r.capacity,r.enabled FROM public.inventory_resources AS r
WHERE r.facility_id=sqlc.arg(facility_id) AND r.id=sqlc.arg(id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=r.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS c
    ON c.id=s.credential_id AND c.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND c.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp());

-- name: LockResource :many
SELECT r.facility_id,r.id,r.kind,r.name,r.capacity,r.enabled FROM public.inventory_resources AS r
WHERE r.facility_id=sqlc.arg(facility_id) AND r.id=sqlc.arg(id) AND (NOT sqlc.arg(require_enabled)::boolean OR r.enabled)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=r.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS c
    ON c.id=s.credential_id AND c.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND c.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
FOR UPDATE OF r;

-- name: SetEnabled :many
UPDATE public.inventory_resources AS r SET enabled=sqlc.arg(enabled)
WHERE r.facility_id=sqlc.arg(facility_id) AND r.id=sqlc.arg(id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=r.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS c
    ON c.id=s.credential_id AND c.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND c.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
RETURNING r.facility_id,r.id,r.kind,r.name,r.capacity,r.enabled;

-- name: LinkProduct :many
INSERT INTO public.inventory_product_resources(facility_id,product_id,product_kind,resource_id,resource_kind)
SELECT r.facility_id,p.product_id,p.kind,r.id,r.kind
FROM public.inventory_resources AS r JOIN public.product_offerings AS p ON p.facility_id=r.facility_id
WHERE r.facility_id=sqlc.arg(facility_id) AND r.id=sqlc.arg(resource_id) AND p.product_id=sqlc.arg(product_id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=r.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS c
    ON c.id=s.credential_id AND c.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND c.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
RETURNING product_id;

-- name: Allocate :many
-- sqlc-swift-nullable: seat_lower,seat_upper
-- Unbounded resource ranges return NULL; sqlc1.31.1 misses this (sauna-api#101).
INSERT INTO public.inventory_claims(facility_id,product_id,product_kind,resource_id,resource_capacity,starts_at,ends_at,seat_slots)
SELECT r.facility_id,p.product_id,p.product_kind,r.id,r.capacity,sqlc.arg(starts_at),sqlc.arg(ends_at),
    CASE WHEN sqlc.narg(slot)::integer IS NULL THEN int4range(NULL,NULL,'()')
         ELSE int4range(sqlc.narg(slot)::integer,sqlc.narg(slot_upper)::integer,'[)') END
FROM public.inventory_resources AS r JOIN public.inventory_product_resources AS p
  ON p.facility_id=r.facility_id AND p.resource_id=r.id AND p.resource_kind=r.kind
WHERE r.facility_id=sqlc.arg(facility_id) AND r.id=sqlc.arg(resource_id) AND p.product_id=sqlc.arg(product_id) AND r.enabled
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=r.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS c
    ON c.id=s.credential_id AND c.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND c.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
RETURNING facility_id,id,product_id,product_kind,resource_id,resource_capacity,starts_at,ends_at,
          lower(seat_slots)::integer AS seat_lower,upper(seat_slots)::integer AS seat_upper,released_at;

-- name: Claim :many
-- sqlc-swift-nullable: seat_lower,seat_upper
-- Unbounded resource ranges return NULL; sqlc1.31.1 misses this (sauna-api#101).
SELECT c.facility_id,c.id,c.product_id,c.product_kind,c.resource_id,c.resource_capacity,c.starts_at,c.ends_at,
       lower(c.seat_slots)::integer AS seat_lower,upper(c.seat_slots)::integer AS seat_upper,c.released_at FROM public.inventory_claims AS c
WHERE c.facility_id=sqlc.arg(facility_id) AND c.id=sqlc.arg(id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=c.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp());

-- name: Release :many
-- sqlc-swift-nullable: seat_lower,seat_upper
-- Unbounded resource ranges return NULL; sqlc1.31.1 misses this (sauna-api#101).
UPDATE public.inventory_claims AS c SET released_at=clock_timestamp()
WHERE c.facility_id=sqlc.arg(facility_id) AND c.id=sqlc.arg(id) AND c.resource_id=sqlc.arg(resource_id)
  AND c.released_at IS NULL
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=c.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
RETURNING c.facility_id,c.id,c.product_id,c.product_kind,c.resource_id,c.resource_capacity,c.starts_at,c.ends_at,
          lower(c.seat_slots)::integer AS seat_lower,upper(c.seat_slots)::integer AS seat_upper,c.released_at;
