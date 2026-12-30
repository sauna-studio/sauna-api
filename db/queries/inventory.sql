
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
  AND NOT EXISTS (SELECT 1 FROM public.inventory_blocks AS b
    WHERE b.facility_id=r.facility_id AND (b.resource_id IS NULL OR b.resource_id=r.id)
      AND b.released_at IS NULL AND b.starts_at<sqlc.arg(ends_at) AND b.ends_at>sqlc.arg(starts_at))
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
      AND NOT EXISTS (SELECT 1 FROM public.reservation_holds AS l
                      WHERE l.facility_id=h.facility_id AND l.hold_id=h.id)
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

-- name: LockReservationFacility :one
SELECT f.id FROM public.facilities AS f
JOIN public.inventory_holds AS h ON h.facility_id=f.id
WHERE f.id=sqlc.arg(facility_id) AND h.id=sqlc.arg(hold_id) AND h.user_id=sqlc.arg(user_id)
FOR UPDATE OF f;

-- name: LockReservationHold :one
SELECT h.state,h.expires_at,h.quote_id,q.currency,q.total_minor
FROM public.inventory_holds AS h
JOIN public.cart_quotes AS q ON q.facility_id=h.facility_id AND q.id=h.quote_id AND q.user_id=h.user_id
WHERE h.facility_id=sqlc.arg(facility_id) AND h.id=sqlc.arg(hold_id) AND h.user_id=sqlc.arg(user_id)
FOR UPDATE OF h;

-- name: LockLinkedReservation :one
SELECT r.id,r.status,r.currency,r.total_minor,l.payment_status,
       EXISTS (SELECT 1 FROM public.checkout_attempts AS a
               WHERE a.facility_id=l.facility_id AND a.reservation_id=l.reservation_id) AS checkout_started
FROM public.reservation_holds AS l
JOIN public.reservations AS r ON r.facility_id=l.facility_id AND r.id=l.reservation_id AND r.user_id=l.user_id
WHERE l.facility_id=sqlc.arg(facility_id) AND l.hold_id=sqlc.arg(hold_id) AND l.user_id=sqlc.arg(user_id)
FOR UPDATE OF r;

-- name: ReservedAllocations :many
WITH claims AS MATERIALIZED (
    SELECT hc.position,c.id,c.product_id,c.product_kind,c.starts_at,c.ends_at,c.released_at
    FROM public.inventory_hold_claims AS hc
    JOIN public.inventory_claims AS c ON c.facility_id=hc.facility_id AND c.id=hc.claim_id
    WHERE hc.facility_id=sqlc.arg(facility_id) AND hc.hold_id=sqlc.arg(hold_id)
    ORDER BY c.id FOR UPDATE OF c
)
SELECT i.position,i.total_minor,i.units,
       (CASE i.kind WHEN 'private_sauna' THEN 1 WHEN 'shared_sauna' THEN i.people ELSE i.tents END)::integer AS required_count,
       count(c.id)::bigint AS assigned_count,
       (count(c.id) FILTER (WHERE c.product_id=i.product_id AND c.product_kind=i.kind
          AND c.starts_at=i.starts_at AND c.ends_at=i.ends_at AND c.released_at IS NULL))::bigint AS active_count
FROM public.cart_quote_items AS i
LEFT JOIN claims AS c ON c.position=i.position
WHERE i.facility_id=sqlc.arg(facility_id) AND i.quote_id=sqlc.arg(quote_id)
GROUP BY i.facility_id,i.quote_id,i.position
ORDER BY i.position;

-- name: InsertPendingReservation :one
WITH booking AS (
    INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor,created_at)
    SELECT sqlc.arg(facility_id)::uuid,sqlc.arg(reservation_id)::uuid,sqlc.arg(user_id)::uuid,'pending_payment',
           sqlc.arg(currency)::text,sqlc.arg(total_minor)::bigint,statement_timestamp()
    WHERE current_setting('transaction_isolation')='read committed'
    RETURNING facility_id,id,user_id,created_at
)
INSERT INTO public.reservation_cancellation_terms(
    facility_id,reservation_id,user_id,policy_effective_at,customer_rule,closure_rule
)
SELECT b.facility_id,b.id,b.user_id,p.effective_at,p.customer_rule,p.closure_rule
FROM booking AS b
LEFT JOIN LATERAL (
    SELECT v.effective_at,v.customer_rule,v.closure_rule
    FROM public.facility_cancellation_policies AS v
    WHERE v.facility_id=b.facility_id AND v.effective_at<=b.created_at
    ORDER BY v.effective_at DESC
    LIMIT 1
) AS p ON true
RETURNING reservation_id;

-- name: LinkPendingReservation :exec
INSERT INTO public.reservation_holds(facility_id,reservation_id,user_id,hold_id,reservation_status)
VALUES (sqlc.arg(facility_id),sqlc.arg(reservation_id),sqlc.arg(user_id),sqlc.arg(hold_id),'pending_payment');

-- name: SnapshotReservationItems :many
WITH items AS MATERIALIZED (
    SELECT i.facility_id,i.position,gen_random_uuid() AS item_id,i.product_id,p.name,i.units,
           i.unit_price_minor,i.starts_at,i.ends_at
    FROM public.cart_quote_items AS i
    JOIN public.products AS p ON p.facility_id=i.facility_id AND p.id=i.product_id AND p.kind=i.kind
    WHERE i.facility_id=sqlc.arg(facility_id) AND i.quote_id=sqlc.arg(quote_id)
), saved AS (
    INSERT INTO public.reservation_items(facility_id,id,reservation_id,product_id,product_name_snapshot,
                                        quantity,unit_price_minor,starts_at,ends_at,created_at)
    SELECT i.facility_id,i.item_id,sqlc.arg(reservation_id)::uuid,i.product_id,i.name,
           i.units::integer,i.unit_price_minor,i.starts_at,i.ends_at,statement_timestamp()
    FROM items AS i
    RETURNING facility_id,reservation_id,id
)
INSERT INTO public.reservation_item_positions(facility_id,reservation_id,item_id,position)
SELECT s.facility_id,s.reservation_id,s.id,i.position FROM saved AS s
JOIN items AS i ON i.item_id=s.id AND i.facility_id=s.facility_id
RETURNING position;

-- name: TransitionReservationHold :one
UPDATE public.inventory_holds AS h SET state=sqlc.arg(next_state)
WHERE h.facility_id=sqlc.arg(facility_id) AND h.id=sqlc.arg(hold_id)
  AND h.user_id=sqlc.arg(user_id) AND h.state=sqlc.arg(previous_state)
RETURNING id;

-- name: CancelPendingReservation :one
UPDATE public.reservations AS r SET status='cancelled'
WHERE r.facility_id=sqlc.arg(facility_id) AND r.id=sqlc.arg(reservation_id) AND r.user_id=sqlc.arg(user_id)
  AND r.status='pending_payment'
  AND NOT EXISTS (SELECT 1 FROM public.checkout_attempts AS a
                  WHERE a.facility_id=r.facility_id AND a.reservation_id=r.id)
  AND EXISTS (SELECT 1 FROM public.reservation_holds AS l
              WHERE l.facility_id=r.facility_id AND l.reservation_id=r.id AND l.user_id=r.user_id
                AND l.hold_id=sqlc.arg(hold_id) AND l.payment_status='not_started')
RETURNING id;

-- name: ReleaseHoldClaims :many
UPDATE public.inventory_claims AS c SET released_at=statement_timestamp()
WHERE c.facility_id=sqlc.arg(facility_id) AND c.released_at IS NULL
  AND EXISTS (SELECT 1 FROM public.inventory_hold_claims AS hc
              WHERE hc.facility_id=c.facility_id AND hc.claim_id=c.id AND hc.hold_id=sqlc.arg(hold_id))
RETURNING id;

-- name: LiveReservationOwner :one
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
  AND (state='cancelled' OR (state='pending_payment' AND hold_expiry>clock_timestamp()));

-- name: TryLockExpiryFacility :one
SELECT id FROM public.facilities
WHERE id=sqlc.arg(facility_id)
FOR UPDATE SKIP LOCKED;

-- name: NextExpiringHold :one
SELECT h.id,h.user_id,h.state
FROM public.inventory_holds AS h
LEFT JOIN public.reservation_holds AS l ON l.facility_id=h.facility_id AND l.hold_id=h.id
WHERE h.facility_id=sqlc.arg(facility_id)
  AND h.expires_at<=COALESCE(sqlc.narg(as_of)::timestamptz,statement_timestamp())
  AND ((h.state='held' AND l.hold_id IS NULL)
       OR (h.state='pending_payment' AND l.user_id=h.user_id AND l.reservation_status='pending_payment'
           AND l.payment_status='not_started'
           AND NOT EXISTS (SELECT 1 FROM public.checkout_attempts AS a
                           WHERE a.facility_id=l.facility_id AND a.reservation_id=l.reservation_id)))
ORDER BY h.expires_at,h.id LIMIT 1 FOR UPDATE OF h SKIP LOCKED;

-- name: ExpirePendingReservation :one
UPDATE public.reservations AS r SET status='expired'
FROM public.reservation_holds AS l
JOIN public.inventory_holds AS h ON h.facility_id=l.facility_id AND h.id=l.hold_id AND h.user_id=l.user_id
WHERE r.facility_id=sqlc.arg(facility_id) AND r.id=sqlc.arg(reservation_id)
  AND r.user_id=sqlc.arg(user_id) AND r.status='pending_payment'
  AND l.facility_id=r.facility_id AND l.reservation_id=r.id AND l.user_id=r.user_id
  AND l.hold_id=sqlc.arg(hold_id) AND l.payment_status='not_started'
  AND NOT EXISTS (SELECT 1 FROM public.checkout_attempts AS a
                  WHERE a.facility_id=r.facility_id AND a.reservation_id=r.id)
  AND h.state='pending_payment' AND h.expires_at<=COALESCE(sqlc.narg(as_of)::timestamptz,statement_timestamp())
RETURNING r.id;

-- name: ExpireLockedHold :one
UPDATE public.inventory_holds AS h SET state='expired'
WHERE h.facility_id=sqlc.arg(facility_id) AND h.id=sqlc.arg(hold_id) AND h.user_id=sqlc.arg(user_id)
  AND h.state=sqlc.arg(expected_state)
  AND h.expires_at<=COALESCE(sqlc.narg(as_of)::timestamptz,statement_timestamp())
  AND ((h.state='held' AND NOT EXISTS (SELECT 1 FROM public.reservation_holds AS l
                                     WHERE l.facility_id=h.facility_id AND l.hold_id=h.id))
       OR (h.state='pending_payment' AND EXISTS (
             SELECT 1 FROM public.reservation_holds AS l
             WHERE l.facility_id=h.facility_id AND l.hold_id=h.id AND l.user_id=h.user_id
               AND l.reservation_status='expired' AND l.payment_status='not_started')))
RETURNING id;

-- name: ExpireStandaloneClaim :one
WITH due AS (
    SELECT c.id FROM public.inventory_claims AS c
    JOIN public.inventory_hold_expirations AS x ON x.facility_id=c.facility_id AND x.claim_id=c.id
    WHERE c.facility_id=sqlc.arg(facility_id) AND c.released_at IS NULL
      AND x.expires_at<=COALESCE(sqlc.narg(as_of)::timestamptz,statement_timestamp())
      AND NOT EXISTS (SELECT 1 FROM public.inventory_hold_claims AS hc
                      WHERE hc.facility_id=c.facility_id AND hc.claim_id=c.id)
    ORDER BY x.expires_at,c.id LIMIT 1 FOR UPDATE OF c SKIP LOCKED
)
UPDATE public.inventory_claims AS c SET released_at=clock_timestamp()
WHERE c.facility_id=sqlc.arg(facility_id) AND c.id IN (SELECT id FROM due) AND c.released_at IS NULL
RETURNING c.id;

-- name: BoundExpiryLockWait :exec
SET LOCAL lock_timeout = '1s';

-- name: CheckoutReconciliationCandidates :many
SELECT a.reservation_id
FROM public.checkout_attempts AS a
WHERE a.facility_id=sqlc.arg(facility_id) AND a.reservation_status='pending_payment'
  AND a.state IN ('creating','open','payment_unresolved','refunding','refund_pending')
  AND (sqlc.narg(after_id)::uuid IS NULL OR a.reservation_id>sqlc.narg(after_id))
ORDER BY a.reservation_id
LIMIT sqlc.arg(page_size)::integer;

-- name: MissingCheckoutReceipts :many
-- A paid receipt for a different payment requires investigation. An
-- earlier unpaid snapshot alone is not a reason to suppress recovery.
-- The locked recheck must compare the entire order even when the same
-- payment was received during the lookup.
SELECT a.facility_id,a.reservation_id,a.user_id,h.id AS hold_id,q.id AS quote_id,a.create_key,
       a.currency,a.total_minor,a.session_id::text AS session_id,a.payment_id::text AS payment_id,
       (extract(epoch FROM a.created_at)*1000000)::bigint AS created_microseconds,
       (extract(epoch FROM a.expires_at)*1000000)::bigint AS expires_microseconds,
       (extract(epoch FROM a.paid_at)*1000000)::bigint AS paid_microseconds
FROM public.checkout_attempts AS a
JOIN public.reservation_holds AS l
  ON l.facility_id=a.facility_id AND l.reservation_id=a.reservation_id AND l.user_id=a.user_id
JOIN public.reservations AS r
  ON r.facility_id=l.facility_id AND r.id=l.reservation_id AND r.user_id=l.user_id
JOIN public.inventory_holds AS h
  ON h.facility_id=l.facility_id AND h.id=l.hold_id AND h.user_id=l.user_id
JOIN public.cart_quotes AS q
  ON q.facility_id=h.facility_id AND q.id=h.quote_id AND q.user_id=h.user_id
WHERE a.facility_id=sqlc.arg(facility_id)
  AND (sqlc.narg(after_id)::uuid IS NULL OR a.reservation_id>sqlc.narg(after_id))
  AND (sqlc.narg(only_id)::uuid IS NULL OR a.reservation_id=sqlc.narg(only_id))
  AND a.reservation_status='pending_payment' AND a.state='paid_on_time'
  AND h.state='pending_payment' AND r.status='pending_payment'
  AND l.reservation_status='pending_payment' AND l.payment_status='not_started'
  AND r.total_minor=a.total_minor AND q.total_minor=a.total_minor
  AND r.currency=a.currency AND q.currency=a.currency AND h.expires_at=a.expires_at
  AND h.created_at<=r.created_at AND r.created_at<=a.created_at
  AND h.created_at>=date_trunc('second',q.issued_at) AND h.created_at<q.expires_at
  AND a.created_at>to_timestamp(0) AND a.created_at<=statement_timestamp()
  AND extract(epoch FROM a.expires_at)*1000000<=9223372036854775807
  AND a.paid_at>=date_trunc('second',a.created_at) AND a.paid_at<=statement_timestamp()
  AND a.paid_at<a.expires_at AND a.session_id IS NOT NULL AND a.payment_id IS NOT NULL
  AND NOT EXISTS (SELECT FROM public.checkout_event_receipts AS e
                  WHERE e.facility_id=a.facility_id AND e.reservation_id=a.reservation_id AND e.paid
                    AND (sqlc.narg(only_id)::uuid IS NULL OR e.payment_id IS DISTINCT FROM a.payment_id))
  AND NOT EXISTS (SELECT FROM public.checkout_refund_evidence AS x
                  WHERE x.facility_id=a.facility_id AND x.reservation_id=a.reservation_id)
ORDER BY a.reservation_id
LIMIT sqlc.arg(page_size)::integer;

-- name: LockCheckoutFacility :one
SELECT l.hold_id,l.user_id FROM public.facilities AS f
JOIN public.reservation_holds AS l ON l.facility_id=f.id
WHERE f.id=sqlc.arg(facility_id) AND l.reservation_id=sqlc.arg(reservation_id)
  AND (sqlc.narg(user_id)::uuid IS NULL OR l.user_id=sqlc.narg(user_id))
FOR UPDATE OF f;

-- name: LockCheckoutAttempt :one
SELECT a.create_key,a.refund_key,a.currency,a.total_minor,a.created_at,a.expires_at,a.state,
       a.session_id,a.payment_id,a.paid_at,a.refund_id,a.refund_started_at,
       EXISTS (SELECT 1 FROM public.checkout_completion_observations AS o
               WHERE o.facility_id=a.facility_id AND o.reservation_id=a.reservation_id) AS completion_observed,
       e.charge_digest,
       EXISTS (SELECT 1 FROM public.checkout_refund_evidence AS r
               WHERE r.facility_id=a.facility_id AND r.reservation_id=a.reservation_id AND r.kind='observed') AS refund_observed
FROM public.checkout_attempts AS a
LEFT JOIN public.checkout_refund_evidence AS e
  ON e.facility_id=a.facility_id AND e.reservation_id=a.reservation_id AND e.kind='charge'
WHERE a.facility_id=sqlc.arg(facility_id) AND a.reservation_id=sqlc.arg(reservation_id) AND a.user_id=sqlc.arg(user_id)
FOR UPDATE OF a;

-- name: BeginCheckout :one
INSERT INTO public.checkout_attempts (facility_id,reservation_id,user_id,reservation_status,
                                      create_key,refund_key,currency,total_minor,created_at,expires_at)
SELECT r.facility_id,r.id,r.user_id,r.status,sqlc.arg(create_key)::uuid,sqlc.arg(refund_key)::uuid,
       r.currency,r.total_minor,statement_timestamp(),h.expires_at
FROM public.reservations AS r
JOIN public.reservation_holds AS l ON l.facility_id=r.facility_id AND l.reservation_id=r.id AND l.user_id=r.user_id
JOIN public.inventory_holds AS h ON h.facility_id=l.facility_id AND h.id=l.hold_id AND h.user_id=l.user_id
WHERE r.facility_id=sqlc.arg(facility_id) AND r.id=sqlc.arg(reservation_id) AND r.user_id=sqlc.arg(user_id)
  AND h.expires_at>statement_timestamp() AND r.status='pending_payment' AND h.state='pending_payment'
  AND l.payment_status='not_started' AND r.total_minor>0
RETURNING create_key;

-- name: ObserveCheckoutCompletion :one
INSERT INTO public.checkout_completion_observations (facility_id,reservation_id)
SELECT a.facility_id,a.reservation_id FROM public.checkout_attempts AS a
WHERE a.facility_id=sqlc.arg(facility_id) AND a.reservation_id=sqlc.arg(reservation_id)
  AND a.create_key=sqlc.arg(create_key) AND a.user_id=sqlc.arg(user_id)
  AND a.state IN ('creating','open') AND a.reservation_status='pending_payment'
RETURNING reservation_id;

-- name: RecordCheckoutSession :one
UPDATE public.checkout_attempts AS a SET session_id=sqlc.arg(session_id),
    state=CASE WHEN EXISTS (SELECT 1 FROM public.checkout_completion_observations AS o
                            WHERE o.facility_id=a.facility_id AND o.reservation_id=a.reservation_id)
               THEN 'payment_unresolved' ELSE 'open' END
WHERE a.facility_id=sqlc.arg(facility_id) AND a.reservation_id=sqlc.arg(reservation_id)
  AND a.create_key=sqlc.arg(create_key) AND a.state='creating'
RETURNING create_key;

-- name: AppendCheckoutRefundHistory :one
INSERT INTO public.checkout_refund_history (facility_id,reservation_id,previous_state,state)
SELECT a.facility_id,a.reservation_id,a.state,sqlc.arg(next_state)::text
FROM public.checkout_attempts AS a
WHERE a.facility_id=sqlc.arg(facility_id) AND a.reservation_id=sqlc.arg(reservation_id)
  AND a.user_id=sqlc.arg(user_id) AND a.reservation_status='pending_payment'
  AND a.create_key=sqlc.arg(create_key) AND a.refund_key=sqlc.arg(refund_key)
RETURNING 1::integer AS recorded;

-- name: RecordCheckoutPayment :one
UPDATE public.checkout_attempts AS a
SET payment_id=sqlc.arg(payment_id),paid_at=sqlc.arg(paid_at),state=sqlc.arg(next_state),
    refund_started_at=sqlc.narg(refund_started_at)
WHERE a.facility_id=sqlc.arg(facility_id) AND a.reservation_id=sqlc.arg(reservation_id)
  AND a.create_key=sqlc.arg(create_key) AND a.session_id=sqlc.arg(session_id)
  AND a.state IN ('open','payment_unresolved')
  AND (a.payment_id IS NULL OR a.payment_id=sqlc.arg(payment_id))
RETURNING create_key;

-- name: PreserveUnresolvedPayment :one
UPDATE public.checkout_attempts AS a
SET payment_id=COALESCE(a.payment_id,sqlc.narg(payment_id)::text),state='payment_unresolved'
WHERE a.facility_id=sqlc.arg(facility_id) AND a.reservation_id=sqlc.arg(reservation_id)
  AND a.create_key=sqlc.arg(create_key) AND a.session_id=sqlc.arg(session_id)
  AND a.state IN ('open','payment_unresolved')
  AND (a.payment_id IS NULL OR sqlc.narg(payment_id)::text IS NULL OR a.payment_id=sqlc.narg(payment_id))
RETURNING create_key;

-- name: AddCheckoutRefundEvidence :one
INSERT INTO public.checkout_refund_evidence (facility_id,reservation_id,kind,charge_digest)
SELECT a.facility_id,a.reservation_id,sqlc.arg(kind)::text,sqlc.narg(charge_digest)::bytea
FROM public.checkout_attempts AS a
WHERE a.facility_id=sqlc.arg(facility_id) AND a.reservation_id=sqlc.arg(reservation_id)
  AND a.refund_key=sqlc.arg(refund_key) AND a.payment_id=sqlc.arg(payment_id)
  AND a.state IN ('refunding','refund_pending') AND a.reservation_status='pending_payment'
RETURNING reservation_id;

-- name: LockCheckoutRefundID :one
SELECT 1::integer AS acquired
FROM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(sqlc.arg(refund_id)::text,200))
WHERE current_setting('transaction_isolation')='read committed';

-- name: RecordCheckoutRefund :one
WITH target AS MATERIALIZED (
    SELECT sqlc.arg(next_state)::text AS next_state,sqlc.narg(refund_id)::text AS external_id,
           a.facility_id,a.reservation_id,a.payment_id,a.paid_at,a.expires_at
    FROM public.checkout_attempts AS a
    WHERE a.facility_id=sqlc.arg(facility_id) AND a.reservation_id=sqlc.arg(reservation_id)
      AND a.refund_key=sqlc.arg(refund_key) AND a.payment_id=sqlc.arg(payment_id)
      AND a.state IN ('refunding','refund_pending') AND a.reservation_status='pending_payment'
      AND (a.refund_id IS NULL OR a.refund_id=sqlc.narg(refund_id))
), bind AS (
    INSERT INTO public.refund_bindings(refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,late_refund_id)
    SELECT external_id,facility_id,reservation_id,payment_id,paid_at,expires_at,external_id
    FROM target WHERE external_id IS NOT NULL
    ON CONFLICT DO NOTHING
)
UPDATE public.checkout_attempts AS a SET state=t.next_state,refund_id=t.external_id
FROM target AS t WHERE a.facility_id=t.facility_id AND a.reservation_id=t.reservation_id
RETURNING a.create_key;

-- name: MarkCheckoutExpired :one
UPDATE public.checkout_attempts AS a SET state='expired'
WHERE a.facility_id=sqlc.arg(facility_id) AND a.reservation_id=sqlc.arg(reservation_id)
  AND a.create_key=sqlc.arg(create_key) AND a.session_id=sqlc.arg(session_id) AND a.state='open'
  AND NOT EXISTS (SELECT 1 FROM public.checkout_completion_observations AS o
                  WHERE o.facility_id=a.facility_id AND o.reservation_id=a.reservation_id)
RETURNING create_key;

-- name: ExpireCheckoutBooking :one
UPDATE public.reservations AS r SET status='expired'
WHERE r.facility_id=sqlc.arg(facility_id) AND r.id=sqlc.arg(reservation_id)
  AND r.user_id=sqlc.arg(user_id) AND r.status='pending_payment'
  AND EXISTS (SELECT 1 FROM public.checkout_attempts AS a WHERE a.facility_id=r.facility_id
              AND a.reservation_id=r.id AND a.user_id=r.user_id AND a.state IN ('expired','refunded'))
RETURNING id;

-- name: CheckoutEventTarget :one
-- A signed session ID is unique across facilities. Ignore routing hints in metadata.
SELECT a.facility_id,a.reservation_id FROM public.checkout_attempts AS a
WHERE a.session_id=sqlc.arg(session_id)::text;

-- name: InsertCheckoutReceipt :one
INSERT INTO public.checkout_event_receipts
    (event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
VALUES (sqlc.arg(event_id),sqlc.arg(facility_id),sqlc.arg(reservation_id),sqlc.arg(session_id),
        sqlc.arg(event_type),sqlc.arg(paid),sqlc.narg(payment_id))
ON CONFLICT (event_id) DO NOTHING
RETURNING event_id;

-- name: InsertRecoveredReceipt :one
-- A repeatable snapshot could miss a different event that committed
-- while we waited for the reservation locks.
INSERT INTO public.checkout_event_receipts
    (event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id,recovered)
SELECT sqlc.arg(event_id)::text, a.facility_id, a.reservation_id, a.session_id,
       sqlc.arg(event_type)::text, true, a.payment_id, true
FROM public.checkout_attempts AS a
WHERE current_setting('transaction_isolation')='read committed'
  AND a.facility_id=sqlc.arg(facility_id) AND a.reservation_id=sqlc.arg(reservation_id)
  AND a.session_id=sqlc.arg(session_id)::text AND a.payment_id=sqlc.arg(payment_id)::text
  AND a.state='paid_on_time' AND a.reservation_status='pending_payment'
  AND NOT EXISTS (SELECT FROM public.checkout_event_receipts AS e
                  WHERE e.facility_id=a.facility_id AND e.reservation_id=a.reservation_id AND e.paid)
ON CONFLICT (event_id) DO NOTHING
RETURNING event_id;

-- name: MatchCheckoutReceipt :one
-- A conflict may have waited for a transaction invisible to the INSERT snapshot.
SELECT event_id FROM public.checkout_event_receipts
WHERE event_id=sqlc.arg(event_id) AND facility_id=sqlc.arg(facility_id)
  AND reservation_id=sqlc.arg(reservation_id) AND session_id=sqlc.arg(session_id)
  AND event_type=sqlc.arg(event_type) AND paid=sqlc.arg(paid)
  AND payment_id IS NOT DISTINCT FROM sqlc.narg(payment_id)::text;

-- name: LockReservationReader :one
-- Check elapsed time again after reading the page. A revoke must not commit
-- between the last session check and completion of this short read transaction.
SELECT s.created_at,s.expires_at
FROM public.auth_sessions AS s
JOIN public.passkey_credentials AS c ON c.id=s.credential_id AND c.user_id=s.user_id
WHERE s.token_hash=sqlc.arg(token_hash) AND s.user_id=sqlc.arg(user_id) AND s.origin=sqlc.arg(origin)
  AND s.revoked_at IS NULL AND c.revoked_at IS NULL
FOR SHARE OF s,c;

-- name: CustomerReservations :many
-- Return the anchor too, so an inaccessible cursor differs from an empty last page.
-- Keep the comparison in PostgreSQL to preserve microseconds and break ties by ID.
WITH visible AS NOT MATERIALIZED (
    SELECT r.id,r.created_at,r.status,r.currency,r.total_minor,h.id AS hold_id,h.expires_at
    FROM public.reservations AS r
    JOIN public.reservation_holds AS l ON l.facility_id=r.facility_id AND l.reservation_id=r.id AND l.user_id=r.user_id
    JOIN public.inventory_holds AS h ON h.facility_id=l.facility_id AND h.id=l.hold_id AND h.user_id=l.user_id
    WHERE r.facility_id=sqlc.arg(facility_id) AND r.user_id=sqlc.arg(user_id)
      AND r.status IN ('pending_payment','cancelled','expired') AND h.state=r.status
      AND l.payment_status='not_started'
      AND NOT EXISTS (SELECT 1 FROM public.checkout_attempts AS a
                      WHERE a.facility_id=r.facility_id AND a.reservation_id=r.id)
)
SELECT v.id,v.created_at,v.status,v.currency,v.total_minor,v.hold_id,v.expires_at
FROM visible AS v
WHERE (sqlc.narg(reservation_id)::uuid IS NULL OR v.id=sqlc.narg(reservation_id))
  AND (sqlc.narg(anchor_id)::uuid IS NULL OR (v.created_at,v.id) <=
       (SELECT a.created_at,a.id FROM visible AS a WHERE a.id=sqlc.narg(anchor_id)))
ORDER BY v.created_at DESC,v.id DESC
LIMIT sqlc.arg(page_size)::integer;

-- name: CustomerReservationItems :many
-- A missing final position can leave a valid total when the last item was free.
SELECT p.position,i.product_id,i.product_name_snapshot,i.quantity,i.unit_price_minor,i.starts_at,i.ends_at,
       (SELECT count(*) FROM public.reservation_items AS saved
        WHERE saved.facility_id=l.facility_id AND saved.reservation_id=l.reservation_id)::bigint AS saved_count,
       (SELECT count(*) FROM public.cart_quote_items AS quoted
        WHERE quoted.facility_id=h.facility_id AND quoted.quote_id=h.quote_id)::bigint AS quoted_count
FROM public.reservation_holds AS l
JOIN public.inventory_holds AS h ON h.facility_id=l.facility_id AND h.id=l.hold_id AND h.user_id=l.user_id
JOIN public.reservation_item_positions AS p ON p.facility_id=l.facility_id AND p.reservation_id=l.reservation_id
JOIN public.reservation_items AS i ON i.facility_id=p.facility_id AND i.reservation_id=p.reservation_id AND i.id=p.item_id
WHERE l.facility_id=sqlc.arg(facility_id) AND l.user_id=sqlc.arg(user_id) AND l.reservation_id=sqlc.arg(reservation_id)
  AND l.payment_status='not_started' AND l.reservation_status IN ('pending_payment','cancelled','expired')
  AND NOT EXISTS (SELECT 1 FROM public.checkout_attempts AS a
                  WHERE a.facility_id=l.facility_id AND a.reservation_id=l.reservation_id)
ORDER BY p.position;

-- name: ConfirmationCandidates :many
SELECT c.facility_id::uuid AS facility_id, c.reservation_id::uuid AS reservation_id,
       c.hold_id::uuid AS hold_id, c.quote_id::uuid AS quote_id, c.create_key::uuid AS create_key,
       c.event_id::text AS event_id, c.event_type::text AS event_type,
       c.session_id::text AS session_id, c.payment_id::text AS payment_id,
       c.currency::text AS currency, c.total_minor::bigint AS total_minor,
       (extract(epoch FROM c.created_at)*1000000)::bigint AS created_microseconds,
       (extract(epoch FROM c.expires_at)*1000000)::bigint AS expires_microseconds,
       (extract(epoch FROM c.paid_at)*1000000)::bigint AS paid_microseconds
FROM checkout_confirmation.candidates(sqlc.arg(facility_id)::uuid, sqlc.narg(after_reservation)::uuid,
    sqlc.narg(after_event)::text, sqlc.arg(page_size)::integer) AS c
ORDER BY c.reservation_id, c.event_id COLLATE "C";

-- name: ConfirmationApply :many
SELECT c.status::text AS status, c.refund_observed::boolean AS refund_observed,
       c.dispute_observed::boolean AS dispute_observed
FROM checkout_confirmation.apply(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(hold_id)::uuid,
    sqlc.arg(quote_id)::uuid, sqlc.arg(create_key)::uuid, sqlc.arg(event_id)::text,
    sqlc.arg(event_type)::text, sqlc.arg(session_id)::text, sqlc.arg(payment_id)::text,
    sqlc.arg(currency)::text, sqlc.arg(total_minor)::bigint, sqlc.arg(created_microseconds)::bigint,
    sqlc.arg(expires_microseconds)::bigint, sqlc.arg(paid_microseconds)::bigint, sqlc.arg(decision)::text
) AS c;

-- name: ConfirmationOutcome :many
SELECT c.status::text AS status, c.refund_observed::boolean AS refund_observed,
       c.dispute_observed::boolean AS dispute_observed
FROM checkout_confirmation.outcome(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(hold_id)::uuid,
    sqlc.arg(quote_id)::uuid, sqlc.arg(create_key)::uuid, sqlc.arg(event_id)::text,
    sqlc.arg(event_type)::text, sqlc.arg(session_id)::text, sqlc.arg(payment_id)::text,
    sqlc.arg(currency)::text, sqlc.arg(total_minor)::bigint, sqlc.arg(created_microseconds)::bigint,
    sqlc.arg(expires_microseconds)::bigint, sqlc.arg(paid_microseconds)::bigint
) AS c;

-- name: CancellationOwner :many
-- A receipt remains readable after the refund or release changes availability.
SELECT r.id FROM public.reservations AS r
WHERE r.facility_id=sqlc.arg(facility_id) AND r.id=sqlc.arg(reservation_id)
  AND r.user_id=sqlc.arg(user_id) AND r.status='confirmed';

-- name: PreviewCancellation :many
SELECT result.currency::text AS currency, result.fee_minor::bigint AS fee_minor,
       result.refund_minor::bigint AS refund_minor, result.customer_rule::text AS customer_rule,
       (extract(epoch FROM result.first_use::timestamptz)*1000000)::bigint AS first_use_microseconds
FROM customer_cancellation.preview(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid,
    sqlc.arg(user_id)::uuid, sqlc.arg(token_hash)::bytea
) AS result;

-- name: CheckCustomerHistoryConnection :many
-- The login reaches bookings through functions only. A separate probe checks its facility.
SELECT 1::integer AS allowed
WHERE current_user=session_user AND current_user=sqlc.arg(login)::text
  AND current_setting('is_superuser')='off'
  AND current_setting('server_version_num')::integer BETWEEN 180000 AND 189999
  AND current_setting('transaction_isolation')='read committed'
  AND current_setting('transaction_read_only')='off'
  AND current_database()=sqlc.arg(database_name)::text
  AND current_setting('sauna.disposable_cancellation',true)='on'
  AND sqlc.arg(run_id)::text<>'' AND current_setting('sauna.cancellation_run',true)=sqlc.arg(run_id)::text
  AND NOT has_schema_privilege('sauna_app','customer_cancellation','USAGE')
  AND NOT has_any_column_privilege('sauna_app','public.checkout_confirmation_history','SELECT')
  AND NOT has_any_column_privilege('sauna_app','public.reservation_cancellations','SELECT')
  AND CASE WHEN current_user='sauna_app' THEN true ELSE
      has_schema_privilege('customer_cancellation','USAGE')
      AND has_function_privilege('customer_cancellation.reservations(uuid,uuid,bytea,uuid,uuid,integer)','EXECUTE')
      AND CASE WHEN sqlc.arg(accepting)::boolean THEN
          has_function_privilege('customer_cancellation.preview(uuid,uuid,uuid,bytea)','EXECUTE')
          AND has_function_privilege('customer_cancellation.accept(uuid,uuid,uuid,uuid,bytea,text,bigint,bigint)','EXECUTE')
          AND has_function_privilege('customer_cancellation.outcome(uuid,uuid,uuid,uuid,bytea)','EXECUTE')
          AND has_function_privilege('customer_cancellation.facility_preview(uuid,uuid,uuid,bytea)','EXECUTE')
          AND has_function_privilege('customer_cancellation.facility_accept(uuid,uuid,uuid,uuid,bytea,text,text,bigint)','EXECUTE')
          AND has_function_privilege('customer_cancellation.facility_outcome(uuid,uuid,uuid,uuid,bytea)','EXECUTE')
          AND has_function_privilege('customer_cancellation.facility_refunds(uuid,uuid,bytea,boolean,timestamptz,uuid,integer)','EXECUTE')
          AND has_function_privilege('customer_cancellation.facility_resolve_refund(uuid,uuid,uuid,bytea,integer,text[],text)','EXECUTE')
          AND has_function_privilege('customer_cancellation.facility_release_seats(uuid,uuid,uuid,bytea,integer)','EXECUTE') ELSE true END
      AND NOT has_any_column_privilege('public.auth_sessions','SELECT,INSERT,UPDATE')
      AND NOT has_any_column_privilege('public.reservations','SELECT,INSERT,UPDATE')
      AND NOT has_any_column_privilege('public.checkout_attempts','SELECT,INSERT,UPDATE')
      AND NOT has_any_column_privilege('public.reservation_cancellations','SELECT,INSERT,UPDATE') END;

-- name: CustomerReservationHistory :many
-- Pages leave the item columns empty. Every row of one booking repeats its summary.
-- sqlc-swift-nullable: refund_handling,item_position,product_id,product_name,starts_at,ends_at,quantity,unit_price_minor
SELECT result.booking_id::uuid AS booking_id, result.hold_id::uuid AS hold_id,
       result.booked_at::timestamptz AS booked_at, result.expires_at::timestamptz AS expires_at,
       result.currency::text AS currency, result.total_minor::bigint AS total_minor,
       result.reservation_state::text AS reservation_state, result.payment_state::text AS payment_state,
       result.refund_state::text AS refund_state, result.needs_review::boolean AS needs_review,
       result.checkout_action::text AS checkout_action, result.cancellation_action::text AS cancellation_action,
       result.by_facility::boolean AS by_facility, result.refund_handling::text AS refund_handling,
       result.has_more::boolean AS has_more, result.item_position::integer AS item_position,
       result.product_id::uuid AS product_id, result.product_name::text AS product_name,
       result.starts_at::timestamptz AS starts_at, result.ends_at::timestamptz AS ends_at,
       result.quantity::integer AS quantity, result.unit_price_minor::bigint AS unit_price_minor
FROM customer_cancellation.reservations(
    sqlc.arg(facility_id)::uuid, sqlc.arg(user_id)::uuid, sqlc.arg(token_hash)::bytea,
    sqlc.narg(reservation_id)::uuid, sqlc.narg(anchor_id)::uuid, sqlc.arg(page_size)::integer
) AS result
ORDER BY result.booked_at DESC, result.booking_id DESC, result.item_position;

-- name: AcceptCancellation :many
SELECT result.currency::text AS currency, result.fee_minor::bigint AS fee_minor,
       result.refund_minor::bigint AS refund_minor,
       (extract(epoch FROM result.accepted_at::timestamptz)*1000000)::bigint AS accepted_microseconds
FROM customer_cancellation.accept(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid,
    sqlc.arg(user_id)::uuid, sqlc.arg(token_hash)::bytea, sqlc.arg(currency)::text,
    sqlc.arg(fee_minor)::bigint, sqlc.arg(refund_minor)::bigint
) AS result;

-- name: CancellationOutcome :many
SELECT result.currency::text AS currency, result.fee_minor::bigint AS fee_minor,
       result.refund_minor::bigint AS refund_minor,
       (extract(epoch FROM result.accepted_at::timestamptz)*1000000)::bigint AS accepted_microseconds
FROM customer_cancellation.outcome(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid,
    sqlc.arg(user_id)::uuid, sqlc.arg(token_hash)::bytea
) AS result;

-- name: PreviewFacilityCancellation :many
-- sqlc-swift-nullable: refund_minor,first_use,accepted_microseconds,by_facility,unblocked_claims
SELECT result.state::text AS state, result.currency::text AS currency, result.total_minor::bigint AS total_minor,
       result.refund_minor::bigint AS refund_minor, result.first_use::timestamptz AS first_use,
       (extract(epoch FROM result.accepted_at::timestamptz)*1000000)::bigint AS accepted_microseconds,
       result.by_facility::boolean AS by_facility, result.unblocked_claims::integer AS unblocked_claims
FROM customer_cancellation.facility_preview(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid,
    sqlc.arg(subject_id)::uuid, sqlc.arg(token_hash)::bytea
) AS result;

-- name: AcceptFacilityCancellation :many
SELECT result.currency::text AS currency, result.refund_minor::bigint AS refund_minor, result.reason::text AS reason,
       (extract(epoch FROM result.accepted_at::timestamptz)*1000000)::bigint AS accepted_microseconds
FROM customer_cancellation.facility_accept(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid,
    sqlc.arg(subject_id)::uuid, sqlc.arg(token_hash)::bytea, sqlc.arg(reason)::text,
    sqlc.arg(currency)::text, sqlc.arg(refund_minor)::bigint
) AS result;

-- name: FacilityCancellationOutcome :many
SELECT result.currency::text AS currency, result.refund_minor::bigint AS refund_minor, result.reason::text AS reason,
       (extract(epoch FROM result.accepted_at::timestamptz)*1000000)::bigint AS accepted_microseconds
FROM customer_cancellation.facility_outcome(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid,
    sqlc.arg(subject_id)::uuid, sqlc.arg(token_hash)::bytea
) AS result;

-- name: FacilityRefunds :many
-- sqlc-swift-nullable: attention,resolved_microseconds,outcome,recorded_at,recorded_by,recorded_name
SELECT result.booking_id::uuid AS booking_id,
       (extract(epoch FROM result.accepted_at::timestamptz)*1000000)::bigint AS accepted_microseconds,
       result.by_facility::boolean AS by_facility, result.first_use::timestamptz AS first_use, result.currency::text AS currency,
       result.total_minor::bigint AS total_minor, result.refund_minor::bigint AS refund_minor,
       result.refund_state::text AS refund_state, result.attention::text AS attention,
       (extract(epoch FROM result.resolved_at::timestamptz)*1000000)::bigint AS resolved_microseconds,
       result.paid_at::timestamptz AS paid_at, array_to_string(result.problems, ',')::text AS problems,
       result.revision::integer AS revision, result.outcome::text AS outcome, result.recorded_at::timestamptz AS recorded_at,
       result.recorded_by::uuid AS recorded_by, result.recorded_name::text AS recorded_name, result.covered::boolean AS covered,
       result.seats::text AS seats
FROM customer_cancellation.facility_refunds(
    sqlc.arg(facility_id)::uuid, sqlc.arg(subject_id)::uuid, sqlc.arg(token_hash)::bytea, sqlc.arg(only_attention)::boolean,
    'epoch'::timestamptz+sqlc.narg(after_microseconds)::bigint*'1 microsecond'::interval,
    sqlc.narg(after_reservation)::uuid, sqlc.arg(page_size)::integer
) AS result
ORDER BY accepted_microseconds DESC, booking_id DESC;

-- name: ResolveFacilityRefund :many
SELECT result.revision::integer AS revision, result.recorded_at::timestamptz AS recorded_at
FROM customer_cancellation.facility_resolve_refund(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(subject_id)::uuid, sqlc.arg(token_hash)::bytea,
    sqlc.arg(seen_revision)::integer, string_to_array(sqlc.arg(seen_problems)::text, ','), sqlc.arg(decision)::text
) AS result;

-- name: ReleaseFacilitySeats :many
SELECT result.decided_at::timestamptz AS decided_at
FROM customer_cancellation.facility_release_seats(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(subject_id)::uuid, sqlc.arg(token_hash)::bytea,
    sqlc.arg(seen_revision)::integer
) AS result;

-- name: PrepareCancellationRefund :many
-- sqlc-swift-nullable: charge_digest
SELECT result.refund_key::uuid AS refund_key, result.started_us::bigint AS started_microseconds,
       result.create_key::uuid AS create_key, result.session_id::text AS session_id,
       result.payment_id::text AS payment_id, result.currency::text AS currency,
       result.refund_minor::bigint AS refund_minor, result.checkout_us::bigint AS checkout_microseconds,
       result.expires_us::bigint AS expires_microseconds, result.paid_us::bigint AS paid_microseconds,
       result.charge_digest::bytea AS charge_digest, result.stopped::boolean AS stopped
FROM cancellation_refund.prepare(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid
) AS result;

-- name: CancellationRefundReceipt :many
-- sqlc-swift-nullable: refund_id,resolved_microseconds
SELECT result.refund_id::text AS refund_id, result.resolved_us::bigint AS resolved_microseconds,
       result.stopped::boolean AS stopped
FROM cancellation_refund.receipt(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid,
    sqlc.arg(refund_key)::uuid
) AS result;

-- name: AuthorizeCancellationRefund :one
SELECT cancellation_refund.authorize_once(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid,
    sqlc.arg(refund_key)::uuid, sqlc.arg(started_microseconds)::bigint,
    sqlc.arg(create_key)::uuid, sqlc.arg(session_id)::text, sqlc.arg(payment_id)::text,
    sqlc.arg(currency)::text, sqlc.arg(refund_minor)::bigint, sqlc.arg(checkout_microseconds)::bigint,
    sqlc.arg(expires_microseconds)::bigint, sqlc.arg(paid_microseconds)::bigint, sqlc.arg(charge_digest)::bytea
)::boolean AS authorized;

-- name: StopCancellationRefund :one
SELECT cancellation_refund.stop(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid,
    sqlc.arg(refund_key)::uuid, sqlc.arg(payment_id)::text, sqlc.arg(reason)::text
)::boolean AS stopped;

-- name: RecordCancellationRefund :one
-- sqlc-swift-nullable: result
SELECT cancellation_refund.record_verified(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid,
    sqlc.arg(refund_key)::uuid, sqlc.arg(payment_id)::text, sqlc.arg(charge_digest)::bytea,
    sqlc.arg(currency)::text, sqlc.arg(refund_minor)::bigint, sqlc.arg(refund_id)::text, sqlc.arg(observation)::text
)::text AS result;

-- name: CompleteWithoutRefund :many
SELECT (extract(epoch FROM result.resolved_at::timestamptz)*1000000)::bigint AS resolved_microseconds,
       (extract(epoch FROM result.released_at::timestamptz)*1000000)::bigint AS released_microseconds
FROM cancellation_release.complete_without_refund(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid
) AS result;

-- name: ReleaseWithoutRefundOutcome :many
SELECT (extract(epoch FROM result.resolved_at::timestamptz)*1000000)::bigint AS resolved_microseconds,
       (extract(epoch FROM result.released_at::timestamptz)*1000000)::bigint AS released_microseconds
FROM cancellation_release.outcome(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid
) AS result;

-- name: CompleteAfterRefund :many
SELECT (extract(epoch FROM result.resolved_at::timestamptz)*1000000)::bigint AS resolved_microseconds,
       (extract(epoch FROM result.released_at::timestamptz)*1000000)::bigint AS released_microseconds
FROM cancellation_release.complete_after_refund(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid
) AS result;

-- name: RefundedReleaseOutcome :many
SELECT (extract(epoch FROM result.resolved_at::timestamptz)*1000000)::bigint AS resolved_microseconds,
       (extract(epoch FROM result.released_at::timestamptz)*1000000)::bigint AS released_microseconds
FROM cancellation_release.refunded_outcome(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid
) AS result;

-- name: PendingRefunds :many
SELECT result.reservation_id::uuid AS reservation_id, result.request_id::uuid AS request_id
FROM cancellation_refund.pending(
    sqlc.arg(facility_id)::uuid, sqlc.narg(after_reservation)::uuid, sqlc.arg(page_size)::integer
) AS result
ORDER BY result.reservation_id;

-- name: DueRefundChecks :many
SELECT result.reservation_id::uuid AS reservation_id, result.request_id::uuid AS request_id
FROM cancellation_refund.due_checks(
    sqlc.arg(facility_id)::uuid, sqlc.narg(after_reservation)::uuid, sqlc.arg(page_size)::integer
) AS result
ORDER BY result.reservation_id;

-- name: RecordRefundCheck :one
SELECT cancellation_refund.record_check(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid, sqlc.arg(refund_key)::uuid
)::boolean AS recorded;

-- name: CompleteByDecision :many
SELECT (extract(epoch FROM result.resolved_at::timestamptz)*1000000)::bigint AS resolved_microseconds,
       (extract(epoch FROM result.released_at::timestamptz)*1000000)::bigint AS released_microseconds
FROM cancellation_release.complete_by_decision(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid
) AS result;

-- name: DecidedReleaseOutcome :many
SELECT (extract(epoch FROM result.resolved_at::timestamptz)*1000000)::bigint AS resolved_microseconds,
       (extract(epoch FROM result.released_at::timestamptz)*1000000)::bigint AS released_microseconds
FROM cancellation_release.decided_outcome(
    sqlc.arg(facility_id)::uuid, sqlc.arg(reservation_id)::uuid, sqlc.arg(request_id)::uuid
) AS result;

-- name: PendingReleases :many
SELECT result.reservation_id::uuid AS reservation_id, result.request_id::uuid AS request_id, result.path::text AS path
FROM cancellation_release.pending(
    sqlc.arg(facility_id)::uuid, sqlc.narg(after_reservation)::uuid, sqlc.arg(page_size)::integer
) AS result
ORDER BY result.reservation_id;

-- name: CheckReleaseConnection :many
-- The login reaches seats through functions only. Reading one page also checks its facility.
SELECT 1::integer AS allowed
WHERE current_user=session_user AND current_user=sqlc.arg(login)::text
  AND current_setting('is_superuser')='off'
  AND current_setting('server_version_num')::integer BETWEEN 180000 AND 189999
  AND current_setting('transaction_isolation')='read committed'
  AND current_setting('transaction_read_only')='off'
  AND current_database()=sqlc.arg(database_name)::text
  AND current_setting('sauna.disposable_cancellation',true)='on'
  AND sqlc.arg(run_id)::text<>'' AND current_setting('sauna.cancellation_run',true)=sqlc.arg(run_id)::text
  AND NOT has_schema_privilege('sauna_app','cancellation_release','USAGE')
  AND has_schema_privilege('cancellation_release','USAGE')
  AND NOT has_schema_privilege('customer_cancellation','USAGE')
  AND NOT has_schema_privilege('cancellation_refund','USAGE')
  AND has_function_privilege('cancellation_release.pending(uuid,uuid,integer)','EXECUTE')
  AND has_function_privilege('cancellation_release.complete_without_refund(uuid,uuid,uuid)','EXECUTE')
  AND has_function_privilege('cancellation_release.complete_after_refund(uuid,uuid,uuid)','EXECUTE')
  AND has_function_privilege('cancellation_release.complete_by_decision(uuid,uuid,uuid)','EXECUTE')
  AND NOT has_any_column_privilege('public.inventory_claims','SELECT,INSERT,UPDATE')
  AND NOT has_any_column_privilege('public.reservation_cancellations','SELECT,INSERT,UPDATE');

-- name: CustomerCancellationBasis :many
-- One statement keeps the validated lines, original rule and payment in the
-- same snapshot. A second successful event must not duplicate the booking.
SELECT r.user_id, r.facility_id, r.id AS reservation_id, h.id AS hold_id, q.id AS quote_id, a.create_key,
       e.event_id, e.event_type, e.session_id, e.payment_id::text AS payment_id,
       a.currency, a.total_minor,
       (extract(epoch FROM a.created_at)*1000000)::bigint AS created_microseconds,
       (extract(epoch FROM a.expires_at)*1000000)::bigint AS expires_microseconds,
       (extract(epoch FROM a.paid_at)*1000000)::bigint AS paid_microseconds,
       (extract(epoch FROM r.created_at)*1000000)::bigint AS booked_microseconds,
       coalesce((extract(epoch FROM v.effective_at)*1000000)::bigint,0)::bigint AS policy_microseconds,
       coalesce(v.customer_rule,'manual_review')::text AS customer_rule,
       coalesce(v.closure_rule,'manual_review')::text AS closure_rule,
       p.position, i.id AS item_id, i.product_id, i.starts_at, i.ends_at, i.quantity, i.unit_price_minor,
       (SELECT count(*) FROM public.reservation_items AS saved
        WHERE saved.facility_id=r.facility_id AND saved.reservation_id=r.id)::bigint AS saved_count,
       (SELECT count(*) FROM public.reservation_item_positions AS pos
        WHERE pos.facility_id=r.facility_id AND pos.reservation_id=r.id)::bigint AS position_count,
       (SELECT count(*) FROM public.cart_quote_items AS quoted
        WHERE quoted.facility_id=q.facility_id AND quoted.quote_id=q.id)::bigint AS quoted_count
FROM public.reservations AS r
JOIN public.reservation_holds AS l ON l.facility_id=r.facility_id AND l.reservation_id=r.id AND l.user_id=r.user_id
JOIN public.inventory_holds AS h ON h.facility_id=l.facility_id AND h.id=l.hold_id AND h.user_id=l.user_id
JOIN public.cart_quotes AS q ON q.facility_id=h.facility_id AND q.id=h.quote_id AND q.user_id=h.user_id
JOIN public.checkout_attempts AS a ON a.facility_id=r.facility_id AND a.reservation_id=r.id AND a.user_id=r.user_id
JOIN public.checkout_event_receipts AS e ON e.event_id=(
    SELECT x.event_id FROM public.checkout_event_receipts AS x
    WHERE x.facility_id=a.facility_id AND x.reservation_id=a.reservation_id AND x.paid
      AND x.session_id=a.session_id AND x.payment_id=a.payment_id
    ORDER BY x.event_id COLLATE "C" LIMIT 1
)
LEFT JOIN public.reservation_cancellation_terms AS t ON t.facility_id=r.facility_id AND t.reservation_id=r.id
  AND t.user_id=r.user_id AND t.reservation_created_at=r.created_at
LEFT JOIN public.facility_cancellation_policies AS v ON v.facility_id=t.facility_id
  AND v.effective_at=t.policy_effective_at AND v.customer_rule=t.customer_rule AND v.closure_rule=t.closure_rule
  AND v.effective_at<=r.created_at AND NOT EXISTS (
    SELECT FROM public.facility_cancellation_policies AS newer WHERE newer.facility_id=r.facility_id
      AND newer.effective_at<=r.created_at AND newer.effective_at>v.effective_at
)
JOIN public.reservation_item_positions AS p ON p.facility_id=r.facility_id AND p.reservation_id=r.id
JOIN public.reservation_items AS i ON i.facility_id=p.facility_id AND i.reservation_id=p.reservation_id AND i.id=p.item_id
JOIN public.cart_quote_items AS j ON j.facility_id=q.facility_id AND j.quote_id=q.id AND j.position=p.position
  AND j.product_id=i.product_id AND j.starts_at=i.starts_at AND j.ends_at=i.ends_at
  AND j.unit_price_minor=i.unit_price_minor AND j.units=i.quantity
  AND j.total_minor=i.unit_price_minor::numeric*i.quantity
  AND q.expires_at<=j.starts_at AND h.expires_at<=j.starts_at
  AND EXISTS (
    SELECT 1 FROM public.inventory_hold_claims AS hc
    JOIN public.inventory_claims AS c ON c.facility_id=hc.facility_id AND c.id=hc.claim_id
    WHERE hc.facility_id=h.facility_id AND hc.hold_id=h.id AND hc.quote_id=q.id AND hc.position=j.position
    HAVING count(*)=CASE j.kind WHEN 'private_sauna' THEN 1 WHEN 'shared_sauna' THEN j.people ELSE j.tents END
       AND bool_and(c.released_at IS NULL AND c.product_id=j.product_id AND c.product_kind=j.kind
                    AND c.starts_at=j.starts_at AND c.ends_at=j.ends_at)
  )
WHERE r.facility_id=sqlc.arg(facility_id) AND r.user_id=sqlc.arg(user_id) AND r.id=sqlc.arg(reservation_id)
  AND current_setting('transaction_isolation')='read committed'
  AND r.status='confirmed' AND l.reservation_status=r.status AND h.state=r.status AND a.reservation_status=r.status
  AND l.payment_status='paid' AND a.state='paid_on_time' AND a.expires_at=h.expires_at
  AND a.total_minor=r.total_minor AND a.currency=r.currency AND a.total_minor=q.total_minor AND a.currency=q.currency
  AND h.created_at>=date_trunc('second',q.issued_at) AND h.created_at<q.expires_at
  AND h.created_at<=r.created_at AND r.created_at<=a.created_at AND a.created_at<=clock_timestamp()
  AND a.paid_at>=date_trunc('second',a.created_at) AND a.paid_at<a.expires_at AND a.paid_at<=clock_timestamp()
  AND NOT EXISTS (SELECT FROM public.checkout_event_receipts AS other
                  WHERE other.facility_id=a.facility_id AND other.reservation_id=a.reservation_id
                    AND other.paid AND other.payment_id IS DISTINCT FROM a.payment_id)
  AND NOT EXISTS (SELECT FROM public.checkout_refund_evidence AS x
                  WHERE x.facility_id=a.facility_id AND x.reservation_id=a.reservation_id)
ORDER BY p.position;

-- name: ReadableFacility :many
SELECT f.id FROM public.facilities AS f
WHERE f.id=sqlc.arg(facility_id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=f.id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp());

-- name: ManageableFacility :many
SELECT f.id FROM public.facilities AS f
WHERE f.id=sqlc.arg(facility_id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=f.id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp());

-- name: LockManagedFacility :many
SELECT f.id FROM public.facilities AS f
WHERE f.id=sqlc.arg(facility_id)
  -- An older snapshot could miss a hold or block committed during the wait.
  AND current_setting('transaction_isolation')='read committed'
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=f.id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
FOR UPDATE OF f;

-- name: InventoryBlocks :many
SELECT b.facility_id,b.id,b.resource_id,b.starts_at,b.ends_at,b.released_at,
       r.request_id,r.user_id AS registered_by,r.reason,r.recorded_at AS registered_at,e.user_id AS released_by,
       e.recorded_at AS release_recorded_at
FROM public.inventory_blocks AS b
LEFT JOIN public.inventory_block_registrations AS r ON r.facility_id=b.facility_id AND r.block_id=b.id
LEFT JOIN public.inventory_block_releases AS e ON e.facility_id=b.facility_id AND e.block_id=b.id
WHERE b.facility_id=sqlc.arg(facility_id)
  AND (sqlc.narg(block_id)::uuid IS NULL OR b.id=sqlc.narg(block_id)::uuid)
  AND (sqlc.narg(request_id)::uuid IS NULL OR r.request_id=sqlc.narg(request_id)::uuid)
  AND (sqlc.narg(starts_at)::timestamptz IS NULL OR b.ends_at>sqlc.narg(starts_at)::timestamptz)
  AND (sqlc.narg(ends_at)::timestamptz IS NULL OR b.starts_at<sqlc.narg(ends_at)::timestamptz)
  AND (sqlc.narg(after)::uuid IS NULL OR (b.starts_at,b.id)>(
    SELECT prior.starts_at,prior.id FROM public.inventory_blocks AS prior
    WHERE prior.facility_id=b.facility_id AND prior.id=sqlc.narg(after)::uuid))
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=b.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ORDER BY b.starts_at,b.id LIMIT sqlc.arg('limit');

-- name: RegisterInventoryBlock :many
WITH block AS (
    INSERT INTO public.inventory_blocks(facility_id,id,resource_id,starts_at,ends_at)
    SELECT f.id,sqlc.arg(block_id),sqlc.narg(resource_id)::uuid,sqlc.arg(starts_at),sqlc.arg(ends_at)
    FROM public.facilities AS f
    WHERE f.id=sqlc.arg(facility_id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=f.id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
    RETURNING facility_id,id
)
INSERT INTO public.inventory_block_registrations(facility_id,block_id,request_id,user_id,reason)
SELECT block.facility_id,block.id,sqlc.arg(request_id),sqlc.arg(subject_id),sqlc.arg(reason) FROM block
RETURNING block_id;

-- name: ReleaseInventoryBlock :many
WITH block AS (
    UPDATE public.inventory_blocks AS b SET released_at=clock_timestamp()
    WHERE b.facility_id=sqlc.arg(facility_id) AND b.id=sqlc.arg(block_id) AND b.released_at IS NULL
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=b.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
    RETURNING b.facility_id,b.id,b.released_at
)
INSERT INTO public.inventory_block_releases(facility_id,block_id,released_at,user_id)
SELECT block.facility_id,block.id,block.released_at,sqlc.arg(subject_id) FROM block
RETURNING block_id;

-- name: BlockedAllocations :many
-- sqlc-swift-nullable: expires_at
-- The explicit cast hides that a confirmed booking has no deadline (sauna-api#101).
-- A shared sauna has one claim per person, so claims are counted per hold and period.
WITH affected AS (
    SELECT c.facility_id,c.id AS claim_id,hc.hold_id,COALESCE(hc.hold_id,c.id)::uuid AS booking_id,
           c.product_id,c.product_kind,c.resource_id,c.starts_at,c.ends_at
    FROM public.inventory_blocks AS b
    JOIN public.inventory_claims AS c ON c.facility_id=b.facility_id
        AND (b.resource_id IS NULL OR c.resource_id=b.resource_id)
        AND tstzrange(c.starts_at,c.ends_at,'[)') && tstzrange(b.starts_at,b.ends_at,'[)')
    LEFT JOIN public.inventory_hold_claims AS hc ON hc.facility_id=c.facility_id AND hc.claim_id=c.id
    WHERE b.facility_id=sqlc.arg(facility_id) AND b.id=sqlc.arg(block_id)
      AND c.released_at IS NULL AND c.ends_at>statement_timestamp()
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=b.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
), listed AS (
    SELECT DISTINCT affected.booking_id FROM affected
    WHERE sqlc.narg(after)::uuid IS NULL OR affected.booking_id>sqlc.narg(after)::uuid
    ORDER BY affected.booking_id LIMIT sqlc.arg('limit')
)
SELECT a.booking_id,a.hold_id,h.state AS hold_state,l.reservation_id,l.reservation_status,
       (CASE WHEN a.hold_id IS NULL THEN min(x.expires_at)
             WHEN h.state IN ('held','pending_payment') THEN h.expires_at END)::timestamptz AS expires_at,
       (l.reservation_id IS NULL AND COALESCE(
           CASE WHEN a.hold_id IS NULL THEN min(x.expires_at)
                WHEN h.state='held' THEN h.expires_at END<=statement_timestamp(),false))::boolean AS expired,
       a.product_id,a.product_kind,a.resource_id,a.starts_at,a.ends_at,count(*)::integer AS claims
FROM affected AS a
JOIN listed ON listed.booking_id=a.booking_id
LEFT JOIN public.inventory_holds AS h ON h.facility_id=a.facility_id AND h.id=a.hold_id
LEFT JOIN public.reservation_holds AS l ON l.facility_id=a.facility_id AND l.hold_id=a.hold_id
LEFT JOIN public.inventory_hold_expirations AS x ON x.facility_id=a.facility_id AND x.claim_id=a.claim_id
GROUP BY a.booking_id,a.hold_id,h.state,h.expires_at,l.reservation_id,l.reservation_status,
         a.product_id,a.product_kind,a.resource_id,a.starts_at,a.ends_at
ORDER BY a.booking_id,a.starts_at,a.resource_id,a.product_id;

-- name: FacilityResources :many
SELECT r.id,r.kind,r.name,r.capacity,r.enabled FROM public.inventory_resources AS r
WHERE r.facility_id=sqlc.arg(facility_id)
  AND (sqlc.narg(after)::uuid IS NULL OR r.id>sqlc.narg(after)::uuid)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=r.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ORDER BY r.id LIMIT sqlc.arg('limit');
