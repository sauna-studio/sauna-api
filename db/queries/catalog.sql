
-- name: PublishedProducts :many
SELECT p.facility_id,p.id,p.name,p.published,o.kind,o.capacity,o.minimum_duration_minutes,
       o.maximum_duration_minutes,o.minimum_nights,o.maximum_nights
FROM public.products AS p
JOIN public.product_offerings AS o ON o.facility_id=p.facility_id AND o.product_id=p.id AND o.kind=p.kind
WHERE p.facility_id=sqlc.arg(facility_id) AND p.published=true
  AND (sqlc.narg(kind)::text IS NULL OR p.kind=sqlc.narg(kind))
ORDER BY p.id LIMIT sqlc.arg('limit');

-- name: PublishedProduct :many
SELECT p.facility_id,p.id,p.name,p.published,o.kind,o.capacity,o.minimum_duration_minutes,
       o.maximum_duration_minutes,o.minimum_nights,o.maximum_nights
FROM public.products AS p
JOIN public.product_offerings AS o ON o.facility_id=p.facility_id AND o.product_id=p.id AND o.kind=p.kind
WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(id) AND p.published=true;

-- name: PublishedPrice :one
SELECT p.currency,p.unit_price_minor,o.capacity,o.minimum_duration_minutes,
       o.maximum_duration_minutes,o.minimum_nights,o.maximum_nights,
       clock_timestamp()::timestamptz AS issued_at
FROM public.products AS p
JOIN public.facilities AS f ON f.id=p.facility_id
JOIN public.product_offerings AS o ON o.facility_id=p.facility_id AND o.product_id=p.id AND o.kind=p.kind
WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(id)
  AND p.kind=sqlc.arg(kind) AND p.published=true AND f.time_zone='Asia/Tokyo';

-- name: StaffProducts :many
-- sqlc-swift-nullable: facility_id,id,name,published,kind,capacity,minimum_duration_minutes,maximum_duration_minutes,minimum_nights,maximum_nights
-- sqlc1.31.1 misses the nested LEFT JOIN sentinel. See sauna-api#101.
SELECT p.facility_id,p.id,p.name,p.published,o.kind,o.capacity,o.minimum_duration_minutes,
       o.maximum_duration_minutes,o.minimum_nights,o.maximum_nights
FROM public.facility_memberships AS m
LEFT JOIN (public.products AS p JOIN public.product_offerings AS o
  ON o.facility_id=p.facility_id AND o.product_id=p.id AND o.kind=p.kind)
  ON p.facility_id=m.facility_id
  AND (sqlc.narg(kind)::text IS NULL OR p.kind=sqlc.narg(kind))
  AND (sqlc.narg(published)::boolean IS NULL OR p.published=sqlc.narg(published))
WHERE m.facility_id=sqlc.arg(facility_id) AND m.user_id=sqlc.narg(subject_id)
  AND m.status='active' AND m.role IN ('owner','manager','staff')
  AND EXISTS (
    SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS c
      ON c.id=s.credential_id AND c.user_id=s.user_id
    WHERE s.token_hash=sqlc.narg(session_hash) AND s.user_id=sqlc.narg(subject_id) AND s.origin=sqlc.narg(origin)
      AND s.revoked_at IS NULL AND c.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp()
  )
ORDER BY p.id LIMIT sqlc.arg('limit');

-- name: StaffProduct :many
SELECT p.facility_id,p.id,p.name,p.published,o.kind,o.capacity,o.minimum_duration_minutes,
       o.maximum_duration_minutes,o.minimum_nights,o.maximum_nights
FROM public.products AS p JOIN public.product_offerings AS o
  ON o.facility_id=p.facility_id AND o.product_id=p.id AND o.kind=p.kind
WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m
    WHERE m.facility_id=p.facility_id AND m.user_id=sqlc.narg(subject_id)
      AND m.status='active' AND m.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS c
      ON c.id=s.credential_id AND c.user_id=s.user_id
    WHERE s.token_hash=sqlc.narg(session_hash) AND s.user_id=sqlc.narg(subject_id) AND s.origin=sqlc.narg(origin)
      AND s.revoked_at IS NULL AND c.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp());

-- name: SetOffering :many
WITH authorized AS MATERIALIZED (
    SELECT p.facility_id,p.id,p.kind FROM public.products AS p
    WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(id) AND p.kind=sqlc.arg(kind)
      AND EXISTS (SELECT 1 FROM public.facility_memberships AS m
        WHERE m.facility_id=p.facility_id AND m.user_id=sqlc.narg(subject_id)
          AND m.status='active' AND m.role IN ('owner','manager'))
      AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS c
        ON c.id=s.credential_id AND c.user_id=s.user_id
        WHERE s.token_hash=sqlc.narg(session_hash) AND s.user_id=sqlc.narg(subject_id) AND s.origin=sqlc.narg(origin)
          AND s.revoked_at IS NULL AND c.revoked_at IS NULL
          AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
    FOR UPDATE OF p
), offering AS (
    INSERT INTO public.product_offerings(facility_id,product_id,kind,capacity,minimum_duration_minutes,
        maximum_duration_minutes,minimum_nights,maximum_nights)
    SELECT facility_id,id,kind,sqlc.arg(capacity),sqlc.arg(minimum_duration_minutes),
        sqlc.arg(maximum_duration_minutes),sqlc.arg(minimum_nights),sqlc.arg(maximum_nights) FROM authorized
    ON CONFLICT (facility_id,product_id) DO UPDATE SET kind=EXCLUDED.kind,capacity=EXCLUDED.capacity,
        minimum_duration_minutes=EXCLUDED.minimum_duration_minutes,maximum_duration_minutes=EXCLUDED.maximum_duration_minutes,
        minimum_nights=EXCLUDED.minimum_nights,maximum_nights=EXCLUDED.maximum_nights
    RETURNING *
), publication AS (
    UPDATE public.products AS p SET published=sqlc.arg(published)
    WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(id)
      AND EXISTS (SELECT 1 FROM offering AS o WHERE o.facility_id=p.facility_id AND o.product_id=p.id)
    RETURNING p.facility_id,p.id,p.name,p.published
)
SELECT p.facility_id,p.id,p.name,p.published,o.kind,o.capacity,o.minimum_duration_minutes,
       o.maximum_duration_minutes,o.minimum_nights,o.maximum_nights
FROM publication AS p JOIN offering AS o ON o.facility_id=p.facility_id AND o.product_id=p.id;

-- name: ProductAvailability :many
WITH eligible AS (
    SELECT p.facility_id,p.id,p.kind,p.currency,p.unit_price_minor,o.capacity,o.minimum_duration_minutes,
           o.maximum_duration_minutes,o.minimum_nights,o.maximum_nights
    FROM public.products AS p
    JOIN public.facilities AS f ON f.id=p.facility_id
    JOIN public.product_offerings AS o ON o.facility_id=p.facility_id AND o.product_id=p.id AND o.kind=p.kind
    WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
      AND p.published=true AND f.time_zone='Asia/Tokyo'
), blocks AS (
    SELECT b.facility_id,b.resource_id
    FROM public.inventory_blocks AS b
    WHERE b.facility_id=sqlc.arg(facility_id) AND b.released_at IS NULL
      AND b.starts_at<sqlc.arg(ends_at) AND b.ends_at>sqlc.arg(starts_at)
), free_by_resource AS (
    SELECT r.id,
           CASE WHEN p.kind='shared_sauna' THEN
                CASE WHEN bool_or(c.product_kind='private_sauna') THEN 0
                     ELSE r.capacity-count(DISTINCT c.seat_slots) END
                WHEN count(c.id)=0 THEN 1 ELSE 0 END AS free_units
    FROM eligible AS p
    JOIN public.inventory_product_resources AS m
      ON m.facility_id=p.facility_id AND m.product_id=p.id AND m.product_kind=p.kind
    JOIN public.inventory_resources AS r
      ON r.facility_id=m.facility_id AND r.id=m.resource_id AND r.kind=m.resource_kind
    LEFT JOIN public.inventory_claims AS c
      ON c.facility_id=r.facility_id AND c.resource_id=r.id AND c.released_at IS NULL
      AND tstzrange(c.starts_at,c.ends_at,'[)') && tstzrange(sqlc.arg(starts_at),sqlc.arg(ends_at),'[)')
      AND NOT EXISTS (
          SELECT 1 FROM public.inventory_hold_expirations AS h
          LEFT JOIN public.inventory_hold_claims AS hc ON hc.facility_id=h.facility_id AND hc.claim_id=h.claim_id
          LEFT JOIN public.inventory_holds AS parent ON parent.facility_id=hc.facility_id AND parent.id=hc.hold_id
          WHERE h.facility_id=c.facility_id AND h.claim_id=c.id
            AND (hc.hold_id IS NULL OR (parent.state='held' AND NOT EXISTS (
                SELECT 1 FROM public.reservation_holds AS link
                WHERE link.facility_id=parent.facility_id AND link.hold_id=parent.id
            )))
            AND COALESCE(parent.expires_at,h.expires_at)<=COALESCE(sqlc.narg(as_of)::timestamptz,statement_timestamp())
      )
    WHERE r.enabled AND NOT EXISTS (
        SELECT 1 FROM blocks AS b WHERE b.facility_id=r.facility_id AND b.resource_id=r.id
    )
    GROUP BY r.facility_id,r.id,r.capacity,p.kind
)
SELECT p.kind,p.currency,p.unit_price_minor,p.capacity,p.minimum_duration_minutes,p.maximum_duration_minutes,p.minimum_nights,p.maximum_nights,
       s.kind AS rule_kind,s.slot_minutes,s.check_in_minute,s.check_out_minute,
       d.opens_at,d.closes_at,COALESCE(sqlc.narg(as_of)::timestamptz,statement_timestamp())::timestamptz AS sampled_at,
       EXISTS(SELECT 1 FROM blocks WHERE resource_id IS NULL) AS facility_closed,
       COALESCE((SELECT sum(free_units) FROM free_by_resource),0)::bigint AS remaining
FROM eligible AS p
LEFT JOIN public.product_sales_rules AS s
  ON s.facility_id=p.facility_id AND s.product_id=p.id AND s.kind=p.kind
LEFT JOIN public.product_openings AS d
  ON d.facility_id=s.facility_id AND d.product_id=s.product_id
  AND d.opens_at<=sqlc.arg(ends_at) AND d.closes_at>sqlc.arg(starts_at);

-- name: CartClock :one
SELECT statement_timestamp()::timestamptz AS sampled_at;

-- name: InsertCartQuote :exec
INSERT INTO public.cart_quotes(facility_id,id,user_id,currency,total_minor,issued_at,expires_at)
VALUES (sqlc.arg(facility_id),sqlc.arg(id),sqlc.arg(user_id),sqlc.arg(currency),
        sqlc.arg(total_minor),sqlc.arg(issued_at),sqlc.arg(expires_at));

-- name: InsertCartItem :exec
INSERT INTO public.cart_quote_items(facility_id,quote_id,position,product_id,kind,starts_at,ends_at,
                                     people,tents,unit_price_minor,units,total_minor)
VALUES (sqlc.arg(facility_id),sqlc.arg(quote_id),sqlc.arg(item_position),sqlc.arg(product_id),sqlc.arg(kind),
        sqlc.arg(starts_at),sqlc.arg(ends_at),sqlc.arg(people),sqlc.arg(tents),sqlc.arg(unit_price_minor),
        sqlc.arg(units),sqlc.arg(total_minor));

-- name: OwnedCartItems :many
SELECT q.currency,q.total_minor AS quote_total,q.issued_at,q.expires_at,
       i.position AS item_position,i.product_id,i.kind,i.starts_at,i.ends_at,i.people,i.tents,
       i.unit_price_minor,i.units,i.total_minor
FROM public.cart_quotes AS q
JOIN public.cart_quote_items AS i ON i.facility_id=q.facility_id AND i.quote_id=q.id
WHERE q.facility_id=sqlc.arg(facility_id) AND q.id=sqlc.arg(quote_id) AND q.user_id=sqlc.arg(user_id)
  AND q.issued_at<=clock_timestamp() AND q.expires_at>clock_timestamp()
ORDER BY i.position;

-- name: LiveCartOwner :one
-- A blocked lock may outlast either deadline. Do not sample the clock before acquiring both locks.
WITH locked AS MATERIALIZED (
    SELECT q.id,q.issued_at,q.expires_at AS quote_expiry,s.created_at,s.expires_at AS session_expiry
    FROM public.cart_quotes AS q
    JOIN public.auth_sessions AS s ON s.user_id=q.user_id
    JOIN public.passkey_credentials AS c ON c.id=s.credential_id AND c.user_id=s.user_id
    WHERE q.facility_id=sqlc.arg(facility_id) AND q.id=sqlc.arg(quote_id) AND q.user_id=sqlc.arg(user_id)
      AND s.token_hash=sqlc.arg(token_hash) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND c.revoked_at IS NULL
    FOR SHARE OF s,c
)
SELECT id FROM locked
WHERE created_at<=clock_timestamp() AND session_expiry>clock_timestamp()
  AND issued_at<=clock_timestamp() AND quote_expiry>clock_timestamp();

-- name: LockProductPrice :many
-- Holds lock the same product before they price a quote again.
SELECT p.id FROM public.products AS p
WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
  AND current_setting('transaction_isolation')='read committed'
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
FOR NO KEY UPDATE OF p;

-- name: ProductPrice :many
SELECT p.currency,p.unit_price_minor,COALESCE(c.revision,0)::integer AS revision,
       COALESCE(c.price_minor=p.unit_price_minor AND c.currency=p.currency,false)::boolean AS recorded
FROM public.products AS p
LEFT JOIN public.product_price_changes AS c ON c.facility_id=p.facility_id AND c.product_id=p.id
  AND NOT EXISTS (SELECT 1 FROM public.product_price_changes AS later
    WHERE later.facility_id=c.facility_id AND later.product_id=c.product_id AND later.revision>c.revision)
WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp());

-- name: ChangeProductPrice :many
WITH changed AS (
    UPDATE public.products AS p SET unit_price_minor=sqlc.arg(price_minor)
    WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
      AND p.unit_price_minor=sqlc.arg(expected_minor)
      AND sqlc.arg(expected_revision)::integer=(SELECT COALESCE(max(c.revision),0) FROM public.product_price_changes AS c
        WHERE c.facility_id=p.facility_id AND c.product_id=p.id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
    RETURNING p.facility_id,p.id,p.currency
)
INSERT INTO public.product_price_changes(facility_id,product_id,revision,user_id,currency,previous_minor,price_minor)
SELECT changed.facility_id,changed.id,sqlc.arg(expected_revision)::integer+1,sqlc.arg(subject_id),changed.currency,
       sqlc.arg(expected_minor),sqlc.arg(price_minor)
FROM changed
RETURNING revision;

-- name: ProductPriceChanges :many
SELECT c.revision,c.currency,c.previous_minor,c.price_minor,c.recorded_at,
       (c.revision=1 OR COALESCE(older.price_minor=c.previous_minor AND older.currency=c.currency,false))::boolean AS follows
FROM public.products AS p
JOIN public.product_price_changes AS c ON c.facility_id=p.facility_id AND c.product_id=p.id
LEFT JOIN public.product_price_changes AS older ON older.facility_id=c.facility_id AND older.product_id=c.product_id
  AND older.revision=c.revision-1
WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
  AND (sqlc.narg(before)::integer IS NULL OR c.revision<sqlc.narg(before)::integer)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ORDER BY c.revision DESC LIMIT sqlc.arg('limit');
