-- The reservation contains billing units. Actual capacity depends on seats,
-- tents or exclusive use, and released claims must not count as capacity.
CREATE OR REPLACE FUNCTION checkout_confirmation.allocations_match(
    requested uuid, booking uuid, expected_hold uuid, expected_quote uuid, expected_total bigint
)
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $allocations$
BEGIN
    RETURN (
        WITH lines AS MATERIALIZED (
            SELECT i.position, i.product_id, i.kind, i.starts_at, i.ends_at, i.people, i.unit_price_minor,
                i.units, i.total_minor,
                CASE i.kind WHEN 'private_sauna' THEN 1 WHEN 'shared_sauna' THEN i.people ELSE i.tents END AS needed,
                (i.starts_at AT TIME ZONE 'Asia/Tokyo')::date AS first_day,
                (CASE WHEN i.kind='overnight_tent' THEN i.ends_at ELSE i.starts_at END
                    AT TIME ZONE 'Asia/Tokyo')::date AS last_day
            FROM public.cart_quote_items AS i WHERE i.facility_id=requested AND i.quote_id=expected_quote
        ), visits AS (
            SELECT first_day, max(last_day) OVER (ORDER BY starts_at, position
                ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS previous_end
            FROM lines
        ), items AS (
            SELECT p.position, i.product_id, i.quantity, i.unit_price_minor, i.starts_at, i.ends_at
            FROM public.reservation_items AS i
            JOIN public.reservation_item_positions AS p
              ON p.facility_id=i.facility_id AND p.reservation_id=i.reservation_id AND p.item_id=i.id
            WHERE i.facility_id=requested AND i.reservation_id=booking
        ), assigned AS (
            SELECT l.position, count(*) AS total,
                count(*) FILTER (WHERE c.released_at IS NULL AND c.product_id=l.product_id
                    AND c.product_kind=l.kind AND c.starts_at=l.starts_at AND c.ends_at=l.ends_at) AS active
            FROM public.inventory_hold_claims AS hc
            JOIN public.inventory_claims AS c ON c.facility_id=hc.facility_id AND c.id=hc.claim_id
            JOIN lines AS l ON l.position=hc.position
            WHERE hc.facility_id=requested AND hc.hold_id=expected_hold AND hc.quote_id=expected_quote
            GROUP BY l.position
        )
        SELECT count(*) BETWEEN 1 AND 16 AND min(l.position)=0 AND max(l.position)=count(*)-1
          AND count(*)=(SELECT count(*) FROM lines)
          AND count(*)=(SELECT count(*) FROM public.reservation_items AS i
                        WHERE i.facility_id=requested AND i.reservation_id=booking)
          AND count(*)=(SELECT count(*) FROM public.reservation_item_positions AS p
                        WHERE p.facility_id=requested AND p.reservation_id=booking)
          AND min(l.people)=max(l.people) AND sum(l.needed)<=256
          AND NOT EXISTS (SELECT FROM visits WHERE first_day>previous_end)
          AND NOT EXISTS (SELECT FROM lines AS a JOIN lines AS b
                          ON a.product_id=b.product_id AND a.position<b.position
                             AND a.starts_at<b.ends_at AND b.starts_at<a.ends_at)
          AND sum(l.total_minor)=expected_total
          AND bool_and(i.product_id=l.product_id AND i.starts_at=l.starts_at AND i.ends_at=l.ends_at
                       AND i.unit_price_minor=l.unit_price_minor AND i.quantity=l.units
                       AND a.active=l.needed AND a.total=l.needed
                       AND (l.kind='overnight_tent' OR
                            (l.ends_at AT TIME ZONE 'Asia/Tokyo')<=l.first_day+1)
                       AND CASE l.kind
                           WHEN 'overnight_tent' THEN l.units=l.needed::bigint*(l.last_day-l.first_day)
                           WHEN 'day_tent' THEN l.units=l.needed
                           -- Slots are whole minutes. Their historical length isn't
                           -- stored, so test divisibility without today's schedule.
                           ELSE l.units%l.needed=0 AND
                                (extract(epoch FROM l.ends_at-l.starts_at)/60*l.needed)%l.units=0
                       END
                       AND q.expires_at<=l.starts_at AND h.expires_at<=l.starts_at)
        FROM lines AS l JOIN items AS i ON l.position=i.position
        JOIN assigned AS a ON a.position=l.position
        JOIN public.inventory_holds AS h ON h.facility_id=requested AND h.id=expected_hold
        JOIN public.cart_quotes AS q ON q.facility_id=h.facility_id AND q.id=expected_quote AND q.id=h.quote_id
    ) IS TRUE;
END;
$allocations$;
REVOKE ALL ON FUNCTION checkout_confirmation.allocations_match(uuid,uuid,uuid,uuid,bigint) FROM PUBLIC;
