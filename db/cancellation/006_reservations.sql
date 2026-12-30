CREATE OR REPLACE FUNCTION customer_cancellation.history_customer(
    customer uuid, proof bytea, instant timestamptz
)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $customer$
    SELECT EXISTS (
        SELECT FROM public.auth_sessions AS s
        JOIN public.passkey_credentials AS k ON k.user_id=s.user_id AND k.id=s.credential_id
        WHERE s.user_id=customer AND octet_length(proof)=32 AND s.token_hash=proof
          AND s.origin COLLATE "C"='http://localhost:5173'
          AND s.revoked_at IS NULL AND s.created_at<=instant AND instant<s.expires_at
          AND k.revoked_at IS NULL AND k.created_at<=instant
    );
$customer$;
REVOKE ALL ON FUNCTION customer_cancellation.history_customer(uuid,bytea,timestamptz) FROM PUBLIC;

-- A released seat can already belong to another customer. Original lines
-- remain visible without depending on the current inventory or catalog.
CREATE OR REPLACE FUNCTION customer_cancellation.history_lines(
    requested uuid, booking uuid, quote uuid, expected_total bigint
)
RETURNS TABLE (
    item_position integer, product_id uuid, product_name text, starts_at timestamptz,
    ends_at timestamptz, quantity integer, unit_price_minor bigint
)
LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $lines$
DECLARE
    expected_position integer := 0;
    amount numeric := 0;
BEGIN
    FOR item_position,product_id,product_name,starts_at,ends_at,quantity,unit_price_minor IN
        SELECT p.position,i.product_id,i.product_name_snapshot,i.starts_at,i.ends_at,i.quantity,i.unit_price_minor
        FROM public.reservation_item_positions AS p
        JOIN public.reservation_items AS i ON i.facility_id=p.facility_id AND i.reservation_id=p.reservation_id
          AND i.id=p.item_id
        JOIN public.cart_quote_items AS q ON q.facility_id=p.facility_id AND q.quote_id=quote
          AND q.position=p.position AND q.product_id=i.product_id AND q.starts_at=i.starts_at
          AND q.ends_at=i.ends_at AND q.units=i.quantity AND q.unit_price_minor=i.unit_price_minor
        WHERE p.facility_id=requested AND p.reservation_id=booking
        ORDER BY p.position
    LOOP
        IF item_position<>expected_position OR starts_at<timestamptz '0001-01-01 00:00:00+00'
           OR ends_at>=timestamptz '10000-01-01 00:00:00+00' THEN
            RAISE data_exception USING MESSAGE='Invalid reservation line';
        END IF;
        amount := amount+quantity::numeric*unit_price_minor;
        expected_position := expected_position+1;
        RETURN NEXT;
    END LOOP;
    IF expected_position NOT BETWEEN 1 AND 16 OR amount<>expected_total
       OR expected_position<>(SELECT count(*) FROM public.reservation_items AS i
                             WHERE i.facility_id=requested AND i.reservation_id=booking)
       OR expected_position<>(SELECT count(*) FROM public.cart_quote_items AS q
                             WHERE q.facility_id=requested AND q.quote_id=quote) THEN
        RAISE data_exception USING MESSAGE='Incomplete reservation lines';
    END IF;
END;
$lines$;
REVOKE ALL ON FUNCTION customer_cancellation.history_lines(uuid,uuid,uuid,bigint) FROM PUBLIC;

-- All business reads share the statement snapshot taken after the access
-- locks. Calling the mutating offer path here would reverse its lock order.
CREATE OR REPLACE FUNCTION customer_cancellation.history_rows(
    requested uuid, customer uuid, proof bytea, booking uuid, anchor uuid, page_size integer, instant timestamptz
)
RETURNS TABLE (
    booking_id uuid, hold_id uuid, booked_at timestamptz, expires_at timestamptz, currency text, total_minor bigint,
    reservation_state text, payment_state text, refund_state text, needs_review boolean,
    checkout_action text, cancellation_action text, by_facility boolean, refund_handling text, has_more boolean,
    item_position integer, product_id uuid, product_name text, starts_at timestamptz,
    ends_at timestamptz, quantity integer, unit_price_minor bigint
)
LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $rows$
DECLARE
    anchor_time timestamptz;
    r record;
    needs_inventory boolean;
    allocated boolean;
    active boolean;
    conflicting boolean;
    verified boolean;
BEGIN
    IF NOT customer_cancellation.history_customer(customer,proof,instant) THEN
        RAISE invalid_authorization_specification USING MESSAGE='Customer session unavailable';
    END IF;
    IF anchor IS NOT NULL THEN
        SELECT b.created_at INTO anchor_time FROM public.reservations AS b
        JOIN public.reservation_holds AS l ON l.facility_id=b.facility_id AND l.reservation_id=b.id
          AND l.user_id=b.user_id
        WHERE b.facility_id=requested AND b.id=anchor AND b.user_id=customer AND b.status<>'draft';
        IF NOT FOUND THEN RAISE no_data_found USING MESSAGE='Reservation unavailable'; END IF;
    END IF;

    FOR r IN
        WITH selected AS MATERIALIZED (
            SELECT b.id,b.status,b.created_at,b.currency,b.total_minor,l.hold_id,l.payment_status,
                   h.state AS hold_state,h.quote_id,h.expires_at,h.created_at AS held_at,
                   q.currency AS quote_currency,q.total_minor AS quote_total,
                   q.issued_at AS quoted_at,q.expires_at AS quote_deadline
            FROM public.reservations AS b
            JOIN public.reservation_holds AS l ON l.facility_id=b.facility_id AND l.reservation_id=b.id
              AND l.user_id=b.user_id
            JOIN public.inventory_holds AS h ON h.facility_id=l.facility_id AND h.id=l.hold_id AND h.user_id=b.user_id
            JOIN public.cart_quotes AS q ON q.facility_id=h.facility_id AND q.id=h.quote_id AND q.user_id=b.user_id
            WHERE b.facility_id=requested AND b.user_id=customer AND b.status<>'draft'
              AND (booking IS NULL OR b.id=booking)
              AND (anchor IS NULL OR (b.created_at,b.id)<(anchor_time,anchor))
            ORDER BY b.created_at DESC,b.id DESC LIMIT page_size+1
        ), page AS (
            SELECT s.*,count(*) OVER ()>page_size AS more
            FROM selected AS s ORDER BY s.created_at DESC,s.id DESC LIMIT page_size
        )
        SELECT p.*,a.state AS attempt,a.payment_id,a.paid_at,a.refund_started_at,a.created_at AS attempted,
               a.currency AS billed,a.total_minor AS charged,a.expires_at AS deadline,
               h.recorded_at AS confirmed_at,
               EXISTS (SELECT FROM public.checkout_event_receipts AS e
                       WHERE e.facility_id=requested AND e.reservation_id=p.id) AS notified,
               EXISTS (SELECT FROM public.checkout_event_receipts AS e
                       WHERE e.facility_id=requested AND e.reservation_id=p.id AND e.paid) AS received,
               EXISTS (SELECT FROM public.checkout_completion_observations AS o
                       WHERE o.facility_id=requested AND o.reservation_id=p.id) AS observed,
               EXISTS (SELECT FROM public.checkout_confirmation_history AS other
                       WHERE other.facility_id=requested AND other.reservation_id=p.id
                         AND other.kind<>'confirmed') AS flagged,
               c.request_id,c.decided_by,c.accepted_at,c.fee_minor,c.refund_minor,d.authorized_at,z.result,z.resolved_at,
               EXISTS (SELECT FROM public.cancellation_refund_stops AS x
                       WHERE x.facility_id=requested AND x.reservation_id=p.id) AS stopped,
               EXISTS (SELECT FROM public.cancellation_refund_stops AS x
                       WHERE x.facility_id=requested AND x.reservation_id=p.id AND x.reason='failed') AS failed
        FROM page AS p
        LEFT JOIN public.checkout_attempts AS a ON a.facility_id=requested AND a.reservation_id=p.id
          AND a.user_id=customer
        LEFT JOIN public.checkout_confirmation_history AS h ON h.facility_id=requested
          AND h.reservation_id=p.id AND h.kind='confirmed'
        LEFT JOIN public.reservation_cancellations AS c ON c.facility_id=requested
          AND c.reservation_id=p.id AND c.user_id=customer AND c.hold_id=p.hold_id
        LEFT JOIN public.cancellation_refund_dispatches AS d ON d.facility_id=requested
          AND d.reservation_id=p.id AND d.request_id=c.request_id
        LEFT JOIN public.cancellation_refund_results AS z ON z.facility_id=requested
          AND z.reservation_id=p.id AND z.request_id=c.request_id
        ORDER BY p.created_at DESC,p.id DESC
    LOOP
        IF r.currency<>r.quote_currency OR r.total_minor<>r.quote_total OR r.held_at>r.created_at
           OR r.held_at<date_trunc('second',r.quoted_at) OR r.held_at>=r.quote_deadline
           OR r.created_at<timestamptz '0001-01-01 00:00:00+00' OR r.created_at>=r.expires_at
           OR r.expires_at>=timestamptz '10000-01-01 00:00:00+00' THEN
            RAISE data_exception USING MESSAGE='Invalid reservation snapshot';
        END IF;

        booking_id := r.id;
        hold_id := r.hold_id;
        booked_at := r.created_at;
        expires_at := r.expires_at;
        currency := r.currency;
        total_minor := r.total_minor;
        has_more := r.more;

        reservation_state := 'under_review';
        payment_state := 'unknown';
        refund_state := 'none';
        needs_review := true;
        checkout_action := 'none';
        cancellation_action := 'none';
        by_facility := false;
        refund_handling := NULL;

        active := r.status='pending_payment' AND instant<r.expires_at;
        needs_inventory := active OR (r.status='pending_payment' AND r.attempt IS NOT NULL)
            OR (r.status='confirmed' AND r.request_id IS NULL AND NOT EXISTS (
                SELECT FROM public.reservation_items AS i
                WHERE i.facility_id=requested AND i.reservation_id=r.id AND i.starts_at<=instant
            ));
        allocated := needs_inventory
            AND checkout_confirmation.allocations_match(requested,r.id,r.hold_id,r.quote_id,r.total_minor)
            AND NOT EXISTS (
                SELECT FROM public.inventory_hold_claims AS hc
                JOIN public.inventory_claims AS i ON i.facility_id=hc.facility_id AND i.id=hc.claim_id
                WHERE hc.facility_id=requested AND hc.hold_id=r.hold_id AND i.created_at>instant
            );

        IF r.status=r.hold_state AND r.created_at<=instant AND r.attempt IS NULL
           AND (r.status<>'expired' OR r.expires_at<=instant)
           AND r.payment_status='not_started' AND r.status IN ('pending_payment','expired','cancelled') THEN
            reservation_state := CASE WHEN r.status='pending_payment' AND r.expires_at<=instant
                                      THEN 'expired' ELSE r.status END;
            payment_state := 'not_started';
            needs_review := active AND NOT allocated;
            IF active AND allocated THEN
                cancellation_action := 'cancel_hold';
                IF r.total_minor>0 THEN checkout_action := 'start'; END IF;
            END IF;
        ELSIF r.status=r.hold_state AND r.attempt IS NOT NULL
              AND r.billed=r.currency AND r.charged=r.total_minor AND r.deadline=r.expires_at
              AND r.created_at<=r.attempted AND r.attempted<=instant
              AND (r.paid_at IS NULL OR (r.paid_at>=date_trunc('second',r.attempted) AND r.paid_at<=instant
                   AND (r.paid_at>=r.created_at OR r.paid_at=date_trunc('second',r.created_at))))
              AND r.payment_status=(CASE WHEN r.status='confirmed' THEN 'paid' ELSE 'not_started' END) THEN
            conflicting := r.flagged OR EXISTS (
                SELECT e.payment_id FROM public.checkout_event_receipts AS e
                WHERE e.facility_id=requested AND e.reservation_id=r.id AND e.paid
                GROUP BY e.payment_id OFFSET 1
            ) OR EXISTS (
                SELECT FROM public.checkout_event_receipts AS e
                WHERE e.facility_id=requested AND e.reservation_id=r.id AND e.paid
                  AND r.payment_id IS NOT NULL AND e.payment_id<>r.payment_id
            );
            IF r.attempt IN ('creating','open','payment_unresolved','expired') THEN
                conflicting := conflicting OR EXISTS (
                    SELECT FROM public.checkout_refund_history AS f
                    WHERE f.facility_id=requested AND f.reservation_id=r.id
                ) OR EXISTS (
                    SELECT FROM public.checkout_refund_evidence AS e
                    WHERE e.facility_id=requested AND e.reservation_id=r.id
                );
            END IF;
            IF r.attempt IN ('creating','open','payment_unresolved') AND r.status='pending_payment' THEN
                reservation_state := 'processing';
                payment_state := 'processing';
                needs_review := conflicting OR NOT allocated;
                IF r.attempt IN ('creating','open') AND NOT r.observed AND NOT r.notified
                   AND active AND NOT needs_review THEN
                    reservation_state := 'pending_payment';
                    payment_state := 'checkout_started';
                    checkout_action := 'resume';
                END IF;
            ELSIF r.attempt='expired' AND r.status='expired' AND r.expires_at<=instant
                  AND NOT r.received AND NOT r.observed THEN
                reservation_state := 'expired';
                payment_state := 'expired';
                needs_review := conflicting;
            ELSIF r.attempt='paid_on_time' AND r.status='pending_payment' THEN
                reservation_state := 'awaiting_confirmation';
                payment_state := 'paid';
                needs_review := NOT allocated
                    OR NOT customer_cancellation.payment_clear(requested,r.id,r.payment_id,false);
            ELSIF r.attempt='paid_on_time' AND r.status='confirmed' AND r.confirmed_at<=instant
                  AND r.confirmed_at>=r.attempted THEN
                payment_state := 'paid';
                needs_review := r.stopped OR NOT customer_cancellation.payment_clear(
                    requested,r.id,r.payment_id,r.authorized_at IS NOT NULL);
                IF r.request_id IS NULL THEN
                    reservation_state := 'confirmed';
                    needs_review := needs_review OR (needs_inventory AND NOT allocated);
                    IF NOT needs_review AND EXISTS (
                        SELECT FROM customer_cancellation.booking_basis(requested,r.id,customer,false) AS b
                        WHERE b.confirmed<=instant AND instant<b.first_use
                    ) THEN
                        cancellation_action := 'preview';
                    END IF;
                ELSE
                    reservation_state := 'cancelled';
                    by_facility := r.decided_by IS NOT NULL;
                    needs_review := needs_review OR r.accepted_at>instant;
                    IF r.refund_minor=0 THEN
                        refund_state := 'not_required';
                    ELSIF r.failed THEN
                        -- Also after a recorded success, because the money came back.
                        refund_state := 'failed';
                        needs_review := true;
                    ELSIF r.result='succeeded' AND r.refund_minor=r.total_minor AND r.fee_minor=0
                          AND r.accepted_at<=r.authorized_at AND r.authorized_at<=r.resolved_at
                          AND r.resolved_at<=instant THEN
                        -- The binding and dispatch FKs identify the same attempt and request.
                        -- No other stop erases that historical payment result.
                        refund_state := 'succeeded';
                    ELSE
                        refund_state := 'pending';
                        needs_review := needs_review OR r.result IS NOT NULL
                            OR (r.authorized_at IS NOT NULL AND r.authorized_at>instant);
                    END IF;
                    -- Only what the facility states to the customer. It confirms no refund, so the state above stays.
                    IF refund_state IN ('pending','failed') THEN
                        SELECT CASE WHEN l.outcome='not_needed' THEN 'facility_checked' ELSE 'facility_refund' END
                        INTO refund_handling
                        FROM (
                            SELECT x.outcome,x.problems FROM public.cancellation_refund_resolutions AS x
                            WHERE x.facility_id=requested AND x.reservation_id=r.id ORDER BY x.number DESC LIMIT 1
                        ) AS l CROSS JOIN LATERAL customer_cancellation.refund_status(requested,r.id,instant) AS s
                        WHERE customer_cancellation.resolution_covers(l.outcome,l.problems,s.problems);
                    END IF;
                END IF;
            ELSIF r.attempt IN ('refunding','refund_pending','refund_failed','refunded') THEN
                -- The late-payment path can observe a refund before verifying its
                -- own earlier attempt. Observation alone is neither success nor a stop.
                SELECT EXISTS (SELECT FROM public.checkout_refund_history AS f
                               WHERE f.facility_id=requested AND f.reservation_id=r.id AND f.state='refunding')
                   AND EXISTS (SELECT FROM public.checkout_refund_history AS f
                               WHERE f.facility_id=requested AND f.reservation_id=r.id AND f.state=r.attempt
                                 AND (f.state NOT IN ('refunded','refund_failed')
                                      OR (f.previous_state='refund_pending')=EXISTS (
                                          SELECT FROM public.checkout_refund_history AS p
                                          WHERE p.facility_id=requested AND p.reservation_id=r.id
                                            AND p.state='refund_pending')))
                   AND NOT EXISTS (SELECT FROM public.checkout_refund_history AS f
                                   WHERE f.facility_id=requested AND f.reservation_id=r.id
                                     AND ((f.state IN ('refunded','refund_failed') AND f.state<>r.attempt)
                                        OR (r.attempt='refunding' AND f.state<>'refunding')))
                INTO verified;
                IF verified AND (r.status='expired')=(r.attempt='refunded')
                   AND r.paid_at<=r.refund_started_at AND r.refund_started_at<=instant
                   AND (r.attempt NOT IN ('refund_pending','refunded') OR EXISTS (
                       SELECT FROM public.checkout_refund_evidence AS e
                       WHERE e.facility_id=requested AND e.reservation_id=r.id AND e.kind='charge'
                   )) THEN
                    reservation_state := CASE WHEN r.status='expired' THEN 'expired' ELSE 'processing' END;
                    payment_state := 'paid';
                    refund_state := CASE r.attempt WHEN 'refunded' THEN 'succeeded'
                                                   WHEN 'refund_failed' THEN 'failed' ELSE 'pending' END;
                    needs_review := conflicting OR r.attempt='refund_failed' OR (needs_inventory AND NOT allocated);
                END IF;
            END IF;
        END IF;

        IF booking IS NULL THEN
            PERFORM 1 FROM customer_cancellation.history_lines(requested,r.id,r.quote_id,r.total_minor);
            RETURN NEXT;
        ELSE
            FOR item_position,product_id,product_name,starts_at,ends_at,quantity,unit_price_minor IN
                SELECT * FROM customer_cancellation.history_lines(requested,r.id,r.quote_id,r.total_minor)
            LOOP
                RETURN NEXT;
            END LOOP;
        END IF;
    END LOOP;
    IF NOT FOUND AND booking IS NOT NULL THEN
        RAISE no_data_found USING MESSAGE='Reservation unavailable';
    END IF;
END;
$rows$;
REVOKE ALL ON FUNCTION customer_cancellation.history_rows(uuid,uuid,bytea,uuid,uuid,integer,timestamptz) FROM PUBLIC;

CREATE OR REPLACE FUNCTION customer_cancellation.reservations(
    requested uuid, customer uuid, proof bytea, booking uuid, anchor uuid, page_size integer
)
RETURNS TABLE (
    booking_id uuid, hold_id uuid, booked_at timestamptz, expires_at timestamptz, currency text, total_minor bigint,
    reservation_state text, payment_state text, refund_state text, needs_review boolean,
    checkout_action text, cancellation_action text, by_facility boolean, refund_handling text, has_more boolean,
    item_position integer, product_id uuid, product_name text, starts_at timestamptz,
    ends_at timestamptz, quantity integer, unit_price_minor bigint
)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $history$
DECLARE
    checked timestamptz;
    finished timestamptz;
BEGIN
    IF page_size IS NULL OR page_size NOT BETWEEN 1 AND 20
       OR (booking IS NOT NULL AND (anchor IS NOT NULL OR page_size<>1)) THEN
        RAISE invalid_parameter_value USING MESSAGE='Invalid reservation page';
    END IF;

    PERFORM customer_cancellation.lock_scope(requested);
    IF NOT customer_cancellation.history_customer(customer,proof,clock_timestamp()) THEN
        RAISE invalid_authorization_specification USING MESSAGE='Customer session unavailable';
    END IF;
    -- An unrelated booking or cursor must not block the real owner's logout.
    IF coalesce(booking,anchor) IS NOT NULL AND NOT EXISTS (
        SELECT FROM public.reservations AS b
        JOIN public.reservation_holds AS l ON l.facility_id=b.facility_id AND l.reservation_id=b.id
          AND l.user_id=b.user_id
        WHERE b.facility_id=requested AND b.id=coalesce(booking,anchor)
          AND b.user_id=customer AND b.status<>'draft'
    ) THEN
        RAISE no_data_found USING MESSAGE='Reservation unavailable';
    END IF;
    IF NOT customer_cancellation.lock_customer(customer,proof) THEN
        RAISE invalid_authorization_specification USING MESSAGE='Customer session unavailable';
    END IF;
    checked := clock_timestamp();
    RETURN QUERY SELECT * FROM customer_cancellation.history_rows(
        customer_cancellation.require_facility(requested),customer,proof,booking,anchor,page_size,clock_timestamp()
    );
    -- RETURN QUERY buffers rows. Only an exception can discard them all.
    PERFORM customer_cancellation.require_facility(requested);
    finished := clock_timestamp();
    IF finished<checked OR NOT customer_cancellation.history_customer(customer,proof,finished) THEN
        RAISE invalid_authorization_specification USING MESSAGE='Customer session unavailable';
    END IF;
END;
$history$;
REVOKE ALL ON FUNCTION customer_cancellation.reservations(uuid,uuid,bytea,uuid,uuid,integer) FROM PUBLIC;
