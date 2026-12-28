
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

-- name: LockManagedProduct :many
-- Holds lock the same product before they read its price and schedule again.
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

-- name: ProductSchedule :many
-- sqlc-swift-nullable: day,opens_minute,closes_minute
-- One statement, so that the revision never belongs to another version of the days.
-- The day columns are empty when no day is open (sauna-api#101).
SELECT p.kind,(r.product_id IS NOT NULL)::boolean AS has_rule,r.slot_minutes,r.check_in_minute,r.check_out_minute,
       (SELECT COALESCE(max(c.revision),0) FROM public.product_schedule_changes AS c
         WHERE c.facility_id=p.facility_id AND c.product_id=p.id)::integer AS revision,
       (EXISTS (SELECT 1 FROM public.product_offerings AS f WHERE f.facility_id=p.facility_id AND f.product_id=p.id))::boolean AS offered,
       to_char(clock_timestamp() AT TIME ZONE 'Asia/Tokyo','YYYY-MM-DD')::text AS today,
       to_char(o.opens_at AT TIME ZONE 'Asia/Tokyo','YYYY-MM-DD')::text AS day,
       (EXTRACT(EPOCH FROM (o.opens_at AT TIME ZONE 'Asia/Tokyo')-date_trunc('day',o.opens_at AT TIME ZONE 'Asia/Tokyo'))/60)::integer AS opens_minute,
       (EXTRACT(EPOCH FROM (o.closes_at AT TIME ZONE 'Asia/Tokyo')-date_trunc('day',o.opens_at AT TIME ZONE 'Asia/Tokyo'))/60)::integer AS closes_minute
FROM public.products AS p
LEFT JOIN public.product_sales_rules AS r ON r.facility_id=p.facility_id AND r.product_id=p.id
LEFT JOIN public.product_openings AS o ON o.facility_id=p.facility_id AND o.product_id=p.id
  AND (o.opens_at AT TIME ZONE 'Asia/Tokyo')::date>=sqlc.arg(first_day)::text::date
  AND (o.opens_at AT TIME ZONE 'Asia/Tokyo')::date<=sqlc.arg(last_day)::text::date
WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ORDER BY o.opens_at;

-- name: AppendScheduleChange :many
INSERT INTO public.product_schedule_changes(facility_id,product_id,revision,user_id)
SELECT p.facility_id,p.id,sqlc.arg(expected_revision)::integer+1,sqlc.arg(subject_id) FROM public.products AS p
WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
  AND sqlc.arg(expected_revision)::integer=(SELECT COALESCE(max(c.revision),0) FROM public.product_schedule_changes AS c
    WHERE c.facility_id=p.facility_id AND c.product_id=p.id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
RETURNING revision;

-- name: AppendRuleChange :many
-- Every statement of a change checks the person again and returns what it wrote, so that a lost role stops the change.
INSERT INTO public.product_rule_changes(facility_id,product_id,revision,previously_set,previous_slot_minutes,
    previous_check_in_minute,previous_check_out_minute,slot_minutes,check_in_minute,check_out_minute)
SELECT p.facility_id,p.id,sqlc.arg(revision)::integer,sqlc.arg(previously_set)::boolean,sqlc.narg(previous_slot)::integer,
    sqlc.narg(previous_check_in)::integer,sqlc.narg(previous_check_out)::integer,sqlc.narg(slot)::integer,
    sqlc.narg(check_in)::integer,sqlc.narg(check_out)::integer
FROM public.products AS p WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
RETURNING revision;

-- name: SetSalesRule :many
INSERT INTO public.product_sales_rules(facility_id,product_id,kind,slot_minutes,check_in_minute,check_out_minute)
SELECT p.facility_id,p.id,p.kind,sqlc.narg(slot)::integer,sqlc.narg(check_in)::integer,sqlc.narg(check_out)::integer
FROM public.products AS p WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ON CONFLICT (facility_id,product_id) DO UPDATE SET slot_minutes=EXCLUDED.slot_minutes,
    check_in_minute=EXCLUDED.check_in_minute,check_out_minute=EXCLUDED.check_out_minute
RETURNING product_id;

-- name: AppendDayChanges :many
-- One statement for up to 366 days, because the product stays locked.
INSERT INTO public.product_day_changes(facility_id,product_id,revision,day,previous_opens_minute,previous_closes_minute,
    opens_minute,closes_minute)
SELECT p.facility_id,p.id,sqlc.arg(revision)::integer,(d.item->>'day')::date,(d.item->>'previousOpens')::integer,
    (d.item->>'previousCloses')::integer,(d.item->>'opens')::integer,(d.item->>'closes')::integer
FROM public.products AS p CROSS JOIN jsonb_array_elements(sqlc.arg(days)::text::jsonb) AS d(item)
WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
RETURNING revision;

-- name: CloseProductDays :many
-- The history rows of this revision name the days. A delete and an insert of one
-- day in the same statement could violate the per-day index.
DELETE FROM public.product_openings AS o
USING public.product_day_changes AS d, public.products AS p
WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
  AND o.facility_id=p.facility_id AND o.product_id=p.id
  AND d.facility_id=p.facility_id AND d.product_id=p.id AND d.revision=sqlc.arg(revision)
  AND d.opens_minute IS NULL AND (o.opens_at AT TIME ZONE 'Asia/Tokyo')::date=d.day
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
RETURNING o.product_id;

-- name: OpenProductDays :many
INSERT INTO public.product_openings(facility_id,product_id,opens_at,closes_at)
SELECT p.facility_id,p.id,(d.day+d.opens_minute*interval '1 minute') AT TIME ZONE 'Asia/Tokyo',
       (d.day+d.closes_minute*interval '1 minute') AT TIME ZONE 'Asia/Tokyo'
FROM public.products AS p
JOIN public.product_day_changes AS d ON d.facility_id=p.facility_id AND d.product_id=p.id
WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id) AND d.revision=sqlc.arg(revision)
  AND d.opens_minute IS NOT NULL
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ON CONFLICT (facility_id,product_id,((opens_at AT TIME ZONE 'Asia/Tokyo')::date))
    DO UPDATE SET opens_at=EXCLUDED.opens_at,closes_at=EXCLUDED.closes_at
RETURNING product_id;

-- name: RemainingAllocations :many
-- A stay that ends at midnight needs that day to be open, although its claim does not overlap it.
SELECT (
  SELECT count(DISTINCT COALESCE(hc.hold_id,c.id))
  FROM public.inventory_claims AS c
  LEFT JOIN public.inventory_hold_claims AS hc ON hc.facility_id=c.facility_id AND hc.claim_id=c.id
  LEFT JOIN public.inventory_holds AS h ON h.facility_id=hc.facility_id AND h.id=hc.hold_id
  LEFT JOIN public.reservation_holds AS l ON l.facility_id=h.facility_id AND l.hold_id=h.id
  LEFT JOIN public.inventory_hold_expirations AS x ON x.facility_id=c.facility_id AND x.claim_id=c.id
  WHERE c.facility_id=p.facility_id AND c.product_id=p.id AND c.released_at IS NULL
    AND tstzrange(c.starts_at,c.ends_at,'[)') && tstzrange(statement_timestamp(),NULL,'[)')
    AND NOT (l.reservation_id IS NULL AND COALESCE(
        CASE WHEN h.id IS NULL THEN x.expires_at WHEN h.state='held' THEN h.expires_at END<=statement_timestamp(),false))
    AND (EXISTS (SELECT 1 FROM public.product_rule_changes AS r WHERE r.facility_id=c.facility_id
           AND r.product_id=c.product_id AND r.revision=sqlc.arg(revision))
      OR EXISTS (SELECT 1 FROM public.product_day_changes AS d WHERE d.facility_id=c.facility_id
           AND d.product_id=c.product_id AND d.revision=sqlc.arg(revision)
           AND c.starts_at<((d.day+1)::timestamp AT TIME ZONE 'Asia/Tokyo')
           AND (c.ends_at>(d.day::timestamp AT TIME ZONE 'Asia/Tokyo')
                OR (c.product_kind='overnight_tent' AND c.ends_at=(d.day::timestamp AT TIME ZONE 'Asia/Tokyo')))))
)::bigint AS remaining
FROM public.products AS p WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp());

-- name: ProductScheduleChanges :many
-- sqlc-swift-nullable: day
-- The cast hides that a change of the rule alone has no days (sauna-api#101).
WITH listed AS (
    SELECT c.facility_id,c.product_id,c.revision,c.recorded_at
    FROM public.product_schedule_changes AS c JOIN public.products AS p ON p.facility_id=c.facility_id AND p.id=c.product_id
    WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
      AND (sqlc.narg(before)::integer IS NULL OR c.revision<sqlc.narg(before)::integer)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
    ORDER BY c.revision DESC LIMIT sqlc.arg('limit')
)
SELECT c.revision,c.recorded_at,(r.revision IS NOT NULL)::boolean AS changes_rule,r.previously_set,
       r.previous_slot_minutes,r.previous_check_in_minute,r.previous_check_out_minute,
       r.slot_minutes,r.check_in_minute,r.check_out_minute,
       to_char(d.day,'YYYY-MM-DD')::text AS day,d.previous_opens_minute,d.previous_closes_minute,d.opens_minute,d.closes_minute
FROM listed AS c
LEFT JOIN public.product_rule_changes AS r ON r.facility_id=c.facility_id AND r.product_id=c.product_id AND r.revision=c.revision
LEFT JOIN public.product_day_changes AS d ON d.facility_id=c.facility_id AND d.product_id=c.product_id AND d.revision=c.revision
ORDER BY c.revision DESC,d.day;

-- name: ProductSettings :many
-- One statement, so that the revisions belong to the values beside them.
SELECT p.kind,p.name,p.published,o.capacity,o.minimum_duration_minutes,o.maximum_duration_minutes,o.minimum_nights,o.maximum_nights,
       COALESCE(c.revision,0)::integer AS revision,
       (c.revision IS NOT NULL AND (c.name,c.published,c.capacity,c.minimum_duration_minutes,c.maximum_duration_minutes,c.minimum_nights,c.maximum_nights)
         IS NOT DISTINCT FROM (p.name,p.published,o.capacity,o.minimum_duration_minutes,o.maximum_duration_minutes,o.minimum_nights,o.maximum_nights))::boolean AS recorded,
       p.currency,p.unit_price_minor,
       (SELECT COALESCE(max(x.revision),0) FROM public.product_price_changes AS x
         WHERE x.facility_id=p.facility_id AND x.product_id=p.id)::integer AS price_revision,
       (SELECT COALESCE(max(x.revision),0) FROM public.product_schedule_changes AS x
         WHERE x.facility_id=p.facility_id AND x.product_id=p.id)::integer AS schedule_revision
FROM public.products AS p
LEFT JOIN public.product_offerings AS o ON o.facility_id=p.facility_id AND o.product_id=p.id
LEFT JOIN public.product_settings_changes AS c ON c.facility_id=p.facility_id AND c.product_id=p.id
  AND NOT EXISTS (SELECT 1 FROM public.product_settings_changes AS later
    WHERE later.facility_id=c.facility_id AND later.product_id=c.product_id AND later.revision>c.revision)
WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager','staff'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp());

-- name: AppendSettingsChange :many
-- Runs before the settings change, so the previous values come from the tables themselves.
INSERT INTO public.product_settings_changes(facility_id,product_id,revision,user_id,kind,previous_name,name,
    previous_published,published,previous_capacity,previous_minimum_duration_minutes,previous_maximum_duration_minutes,previous_minimum_nights,previous_maximum_nights,
    capacity,minimum_duration_minutes,maximum_duration_minutes,minimum_nights,maximum_nights)
SELECT p.facility_id,p.id,sqlc.arg(expected_revision)::integer+1,sqlc.arg(subject_id),p.kind,p.name,sqlc.arg(name)::text,
    p.published,sqlc.arg(published)::boolean,o.capacity,o.minimum_duration_minutes,o.maximum_duration_minutes,o.minimum_nights,o.maximum_nights,
    sqlc.narg(capacity)::integer,sqlc.narg(minimum_duration_minutes)::integer,sqlc.narg(maximum_duration_minutes)::integer,sqlc.narg(minimum_nights)::integer,sqlc.narg(maximum_nights)::integer
FROM public.products AS p
LEFT JOIN public.product_offerings AS o ON o.facility_id=p.facility_id AND o.product_id=p.id
WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
  AND sqlc.arg(expected_revision)::integer=(SELECT COALESCE(max(c.revision),0) FROM public.product_settings_changes AS c
    WHERE c.facility_id=p.facility_id AND c.product_id=p.id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
RETURNING revision;

-- name: SetProductConditions :many
-- Leaves the kind alone. It belongs to a unique key, and writing it would block foreign key checks.
INSERT INTO public.product_offerings(facility_id,product_id,kind,capacity,minimum_duration_minutes,maximum_duration_minutes,minimum_nights,maximum_nights)
SELECT p.facility_id,p.id,p.kind,sqlc.arg(capacity)::integer,sqlc.arg(minimum_duration_minutes)::integer,sqlc.arg(maximum_duration_minutes)::integer,sqlc.arg(minimum_nights)::integer,sqlc.arg(maximum_nights)::integer
FROM public.products AS p WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
ON CONFLICT (facility_id,product_id) DO UPDATE SET capacity=EXCLUDED.capacity,minimum_duration_minutes=EXCLUDED.minimum_duration_minutes,maximum_duration_minutes=EXCLUDED.maximum_duration_minutes,minimum_nights=EXCLUDED.minimum_nights,maximum_nights=EXCLUDED.maximum_nights
RETURNING product_id;

-- name: SetProductNameAndPublication :many
UPDATE public.products AS p SET name=sqlc.arg(name),published=sqlc.arg(published)
WHERE p.facility_id=sqlc.arg(facility_id) AND p.id=sqlc.arg(product_id)
  AND EXISTS (SELECT 1 FROM public.facility_memberships AS m WHERE m.facility_id=p.facility_id
    AND m.user_id=sqlc.arg(subject_id) AND m.status='active' AND m.role IN ('owner','manager'))
  AND EXISTS (SELECT 1 FROM public.auth_sessions AS s JOIN public.passkey_credentials AS key
    ON key.id=s.credential_id AND key.user_id=s.user_id
    WHERE s.token_hash=sqlc.arg(session_hash) AND s.user_id=sqlc.arg(subject_id) AND s.origin=sqlc.arg(origin)
      AND s.revoked_at IS NULL AND key.revoked_at IS NULL
      AND s.created_at<=clock_timestamp() AND s.expires_at>clock_timestamp())
RETURNING p.id;

-- name: ProductSettingsChanges :many
SELECT c.revision,c.recorded_at,c.previous_name,c.name,c.previous_published,c.published,
       c.previous_capacity,c.previous_minimum_duration_minutes,c.previous_maximum_duration_minutes,c.previous_minimum_nights,c.previous_maximum_nights,
       c.capacity,c.minimum_duration_minutes,c.maximum_duration_minutes,c.minimum_nights,c.maximum_nights,
       (c.revision=1 OR (older.revision IS NOT NULL AND (older.name,older.published,older.capacity,older.minimum_duration_minutes,older.maximum_duration_minutes,older.minimum_nights,older.maximum_nights)
         IS NOT DISTINCT FROM (c.previous_name,c.previous_published,c.previous_capacity,c.previous_minimum_duration_minutes,c.previous_maximum_duration_minutes,c.previous_minimum_nights,c.previous_maximum_nights)))::boolean AS follows
FROM public.products AS p
JOIN public.product_settings_changes AS c ON c.facility_id=p.facility_id AND c.product_id=p.id
LEFT JOIN public.product_settings_changes AS older ON older.facility_id=c.facility_id AND older.product_id=c.product_id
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
