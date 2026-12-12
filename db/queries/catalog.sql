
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
