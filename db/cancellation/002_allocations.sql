-- Call after lock_booking. Billing units and occupied seats differ, so a
-- free line or a second seat must not disappear into an aggregate.
CREATE OR REPLACE FUNCTION customer_cancellation.current_claims(
    requested uuid, booking uuid, application uuid, held uuid
)
RETURNS SETOF public.cancellation_claim_snapshots LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $current$
    SELECT r.facility_id,r.reservation_id,r.request_id,r.hold_id,h.quote_id,hc.position,i.id,c.id,c.product_id,
           c.product_kind,c.resource_id,c.resource_capacity,c.starts_at,c.ends_at,c.seat_slots,c.created_at,
           q.people,q.tents,i.unit_price_minor,i.quantity,q.total_minor
    FROM public.reservation_cancellations AS r
    JOIN public.inventory_holds AS h ON h.facility_id=r.facility_id AND h.id=r.hold_id AND h.user_id=r.user_id
    JOIN public.inventory_hold_claims AS hc
      ON hc.facility_id=h.facility_id AND hc.hold_id=h.id AND hc.quote_id=h.quote_id
    JOIN public.inventory_claims AS c ON c.facility_id=hc.facility_id AND c.id=hc.claim_id
    JOIN public.cart_quote_items AS q
      ON q.facility_id=hc.facility_id AND q.quote_id=hc.quote_id AND q.position=hc.position
    JOIN public.reservation_item_positions AS p
      ON p.facility_id=r.facility_id AND p.reservation_id=r.reservation_id AND p.position=q.position
    JOIN public.reservation_items AS i
      ON i.facility_id=p.facility_id AND i.reservation_id=p.reservation_id AND i.id=p.item_id
    WHERE r.facility_id=requested AND r.reservation_id=booking AND r.request_id=application AND r.hold_id=held
      AND c.released_at IS NULL AND c.created_at<=r.accepted_at
      AND c.product_id=q.product_id AND c.product_kind=q.kind AND c.starts_at=q.starts_at AND c.ends_at=q.ends_at
      AND i.product_id=q.product_id AND i.starts_at=q.starts_at AND i.ends_at=q.ends_at
      AND i.unit_price_minor=q.unit_price_minor AND i.quantity=q.units;
$current$;
REVOKE ALL ON FUNCTION customer_cancellation.current_claims(uuid,uuid,uuid,uuid) FROM PUBLIC;

-- Read saved rows independently. Joining them to active claims would
-- silently drop the same released or replaced claim on both sides.
CREATE OR REPLACE FUNCTION customer_cancellation.claims_match(
    requested uuid, booking uuid, application uuid, held uuid
)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $match$
    WITH saved AS MATERIALIZED (
        SELECT s.* FROM public.cancellation_claim_snapshots AS s
        WHERE s.facility_id=requested AND s.reservation_id=booking AND s.request_id=application AND s.hold_id=held
    ), live AS MATERIALIZED (
        SELECT * FROM customer_cancellation.current_claims(requested,booking,application,held)
    ), assigned AS (
        SELECT count(*) AS n FROM public.inventory_hold_claims AS hc
        WHERE hc.facility_id=requested AND hc.hold_id=held
    )
    SELECT n BETWEEN 1 AND 256 AND n=(SELECT count(*) FROM saved) AND n=(SELECT count(*) FROM live)
       AND NOT EXISTS (
            (TABLE saved EXCEPT ALL TABLE live)
            UNION ALL
            (TABLE live EXCEPT ALL TABLE saved)
       )
       AND EXISTS (
            SELECT FROM public.reservation_cancellations AS r
            JOIN public.inventory_holds AS h ON h.facility_id=r.facility_id AND h.id=r.hold_id
            JOIN public.cart_quotes AS q ON q.facility_id=h.facility_id AND q.id=h.quote_id AND q.user_id=r.user_id
            WHERE r.facility_id=requested AND r.reservation_id=booking AND r.request_id=application AND r.hold_id=held
              AND q.total_minor=r.total_minor AND q.currency=r.currency
              AND checkout_confirmation.allocations_match(requested,booking,held,h.quote_id,r.total_minor)
       )
    FROM assigned;
$match$;
REVOKE ALL ON FUNCTION customer_cancellation.claims_match(uuid,uuid,uuid,uuid) FROM PUBLIC;
