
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
  AND NOT EXISTS (SELECT 1 FROM public.inventory_hold_claims AS hc
                  WHERE hc.facility_id=c.facility_id AND hc.claim_id=c.id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=c.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
RETURNING c.facility_id,c.id,c.product_id,c.product_kind,c.resource_id,c.resource_capacity,c.starts_at,c.ends_at,
          lower(c.seat_slots)::integer AS seat_lower,upper(c.seat_slots)::integer AS seat_upper,c.released_at;

-- name: LockHoldFacility :one
SELECT f.id
FROM public.facilities AS f
JOIN public.cart_quotes AS q ON q.facility_id=f.id
WHERE f.id=sqlc.arg(facility_id) AND q.id=sqlc.arg(quote_id) AND q.user_id=sqlc.arg(user_id)
FOR UPDATE OF f;

-- name: FindCustomerHold :many
SELECT h.id,h.quote_id,h.request_id,h.created_at,h.expires_at,h.state
FROM public.inventory_holds AS h
WHERE h.facility_id=sqlc.arg(facility_id) AND h.user_id=sqlc.arg(user_id)
  AND (h.request_id=sqlc.arg(request_id) OR h.quote_id=sqlc.arg(quote_id))
ORDER BY h.id FOR UPDATE OF h;

-- name: LockHoldProducts :many
SELECT p.id FROM public.products AS p
WHERE p.facility_id=sqlc.arg(facility_id)
  AND EXISTS (SELECT 1 FROM public.cart_quote_items AS i
              WHERE i.facility_id=p.facility_id AND i.product_id=p.id AND i.quote_id=sqlc.arg(quote_id))
ORDER BY p.id FOR UPDATE OF p;

-- name: LockHoldResources :many
SELECT r.id FROM public.inventory_resources AS r
WHERE r.facility_id=sqlc.arg(facility_id)
  AND EXISTS (SELECT 1 FROM public.cart_quote_items AS i
              JOIN public.inventory_product_resources AS m ON m.facility_id=i.facility_id AND m.product_id=i.product_id
              WHERE i.facility_id=r.facility_id AND m.resource_id=r.id AND i.quote_id=sqlc.arg(quote_id))
ORDER BY r.id FOR UPDATE OF r;

-- name: ExpireUnpaidHolds :exec
WITH expired AS (
    UPDATE public.inventory_holds AS h SET state='expired'
    WHERE h.facility_id=sqlc.arg(facility_id) AND h.state='held' AND h.expires_at<=statement_timestamp()
    RETURNING h.facility_id,h.id
)
UPDATE public.inventory_claims AS c SET released_at=clock_timestamp()
WHERE c.facility_id=sqlc.arg(facility_id) AND c.released_at IS NULL AND (
    EXISTS (SELECT 1 FROM public.inventory_hold_claims AS hc
            JOIN expired AS e ON e.facility_id=hc.facility_id AND e.id=hc.hold_id
            WHERE hc.facility_id=c.facility_id AND hc.claim_id=c.id)
    OR EXISTS (
        SELECT 1 FROM public.inventory_hold_expirations AS x
        WHERE x.facility_id=c.facility_id AND x.claim_id=c.id AND x.expires_at<=statement_timestamp()
        AND NOT EXISTS (SELECT 1 FROM public.inventory_hold_claims AS mapped
                        WHERE mapped.facility_id=x.facility_id AND mapped.claim_id=x.claim_id)
    )
);

-- name: ActiveCustomerHold :one
SELECT id FROM public.inventory_holds
WHERE facility_id=sqlc.arg(facility_id) AND user_id=sqlc.arg(user_id)
  AND state IN ('held','pending_payment');

-- name: HoldCandidates :many
SELECT DISTINCT r.id,r.capacity,COALESCE(lower(c.seat_slots),-1)::integer AS occupied
FROM public.inventory_product_resources AS m
JOIN public.inventory_resources AS r ON r.facility_id=m.facility_id AND r.id=m.resource_id
LEFT JOIN public.inventory_claims AS c ON c.facility_id=r.facility_id AND c.resource_id=r.id
    AND c.released_at IS NULL AND c.starts_at<sqlc.arg(ends_at) AND c.ends_at>sqlc.arg(starts_at)
WHERE m.facility_id=sqlc.arg(facility_id) AND m.product_id=sqlc.arg(product_id) AND r.enabled
  AND NOT EXISTS (
    SELECT 1 FROM public.inventory_blocks AS b
    WHERE b.facility_id=r.facility_id AND (b.resource_id IS NULL OR b.resource_id=r.id)
      AND b.released_at IS NULL AND b.starts_at<sqlc.arg(ends_at) AND b.ends_at>sqlc.arg(starts_at)
  )
  AND NOT EXISTS (
    SELECT 1 FROM public.inventory_claims AS prior
    WHERE prior.facility_id=r.facility_id AND prior.resource_id=r.id AND prior.released_at IS NULL
      AND prior.starts_at<sqlc.arg(ends_at) AND prior.ends_at>sqlc.arg(starts_at)
      AND (m.product_kind<>'shared_sauna' OR prior.product_kind<>'shared_sauna')
  )
ORDER BY r.id,occupied LIMIT 8193;

-- name: InsertInventoryHold :exec
INSERT INTO public.inventory_holds (facility_id,id,user_id,quote_id,request_id,created_at,expires_at)
VALUES (sqlc.arg(facility_id),sqlc.arg(id),sqlc.arg(user_id),sqlc.arg(quote_id),
        sqlc.arg(request_id),sqlc.arg(created_at),sqlc.arg(expires_at));

-- name: AssignHoldClaim :one
INSERT INTO public.inventory_claims(facility_id,id,product_id,product_kind,resource_id,resource_capacity,
                                    starts_at,ends_at,seat_slots)
SELECT i.facility_id,sqlc.arg(claim_id)::uuid,i.product_id,i.kind,r.id,r.capacity,i.starts_at,i.ends_at,
       CASE WHEN sqlc.narg(seat)::integer IS NULL THEN int4range(NULL,NULL,'()')
            ELSE int4range(sqlc.narg(seat)::integer,sqlc.narg(seat)::integer+1,'[)') END
FROM public.cart_quote_items AS i
JOIN public.inventory_resources AS r ON r.facility_id=i.facility_id AND r.id=sqlc.arg(resource_id)
WHERE i.facility_id=sqlc.arg(facility_id) AND i.quote_id=sqlc.arg(quote_id)
  AND i.position=sqlc.arg(item_position) AND r.enabled
RETURNING id;

-- name: LinkHoldClaim :exec
INSERT INTO public.inventory_hold_claims(facility_id,hold_id,quote_id,position,claim_id)
VALUES (sqlc.arg(facility_id),sqlc.arg(hold_id),sqlc.arg(quote_id),sqlc.arg(item_position),sqlc.arg(claim_id));

-- name: SetHoldExpiry :exec
INSERT INTO public.inventory_hold_expirations(facility_id,claim_id,expires_at)
VALUES (sqlc.arg(facility_id),sqlc.arg(claim_id),sqlc.arg(expires_at));

-- name: LiveHoldOwner :one
WITH locked AS MATERIALIZED (
    SELECT h.id,h.state,h.expires_at AS hold_expiry,s.created_at,s.expires_at AS session_expiry
    FROM public.inventory_holds AS h
    JOIN public.auth_sessions AS s ON s.user_id=h.user_id
    JOIN public.passkey_credentials AS c ON c.id=s.credential_id AND c.user_id=s.user_id
    WHERE h.facility_id=sqlc.arg(facility_id) AND h.id=sqlc.arg(hold_id) AND h.user_id=sqlc.arg(user_id)
      AND s.token_hash=sqlc.arg(token_hash) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND c.revoked_at IS NULL
    FOR SHARE OF s,c
)
SELECT id FROM locked
WHERE created_at<=clock_timestamp() AND session_expiry>clock_timestamp()
  AND state='held' AND hold_expiry>clock_timestamp();
