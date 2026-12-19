-- Match the confirmation writer's lock order. The parent locks also
-- serialize FK checks for new children (including a competing stop).
CREATE OR REPLACE FUNCTION customer_cancellation.lock_booking(requested uuid, booking uuid, customer uuid)
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $locks$
DECLARE
    held uuid;
    quoted uuid;
BEGIN
    PERFORM 1 FROM public.facilities AS f WHERE f.id=requested FOR UPDATE;
    IF NOT FOUND THEN RETURN false; END IF;
    SELECT h.id,h.quote_id INTO held,quoted
    FROM public.inventory_holds AS h
    JOIN public.reservation_holds AS l ON l.facility_id=h.facility_id AND l.hold_id=h.id AND l.user_id=h.user_id
    WHERE h.facility_id=requested AND h.user_id=customer AND l.reservation_id=booking FOR UPDATE OF h;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM 1 FROM public.reservations AS r
    WHERE r.facility_id=requested AND r.id=booking AND r.user_id=customer FOR UPDATE;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM 1 FROM public.reservation_holds AS l
    WHERE l.facility_id=requested AND l.reservation_id=booking AND l.hold_id=held AND l.user_id=customer FOR UPDATE;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM 1 FROM public.checkout_attempts AS a
    WHERE a.facility_id=requested AND a.reservation_id=booking AND a.user_id=customer FOR UPDATE;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM 1 FROM public.cart_quotes AS q
    WHERE q.facility_id=requested AND q.id=quoted AND q.user_id=customer FOR UPDATE;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM 1 FROM public.cart_quote_items AS i
    WHERE i.facility_id=requested AND i.quote_id=quoted ORDER BY i.position FOR UPDATE;
    PERFORM 1 FROM public.reservation_items AS i
    WHERE i.facility_id=requested AND i.reservation_id=booking ORDER BY i.id FOR UPDATE;
    PERFORM 1 FROM public.reservation_item_positions AS p
    WHERE p.facility_id=requested AND p.reservation_id=booking ORDER BY p.position FOR SHARE;
    PERFORM 1 FROM public.inventory_hold_claims AS hc
    WHERE hc.facility_id=requested AND hc.hold_id=held ORDER BY hc.claim_id FOR SHARE;
    PERFORM 1 FROM public.inventory_claims AS c
    JOIN public.inventory_hold_claims AS hc ON hc.facility_id=c.facility_id AND hc.claim_id=c.id
    WHERE hc.facility_id=requested AND hc.hold_id=held ORDER BY c.id FOR UPDATE OF c;
    RETURN true;
END;
$locks$;
REVOKE ALL ON FUNCTION customer_cancellation.lock_booking(uuid,uuid,uuid) FROM PUBLIC;

-- After refund success the original evidence is still relevant even
-- when the seats are no longer held. Do not require live allocations
-- to read a dispute or an independent refund observation.
CREATE OR REPLACE FUNCTION customer_cancellation.payment_clear(
    requested uuid, booking uuid, expected_payment text, dispatched boolean
)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $payment$
    SELECT expected_payment IS NOT NULL AND dispatched IS NOT NULL
      AND NOT EXISTS (SELECT FROM public.checkout_event_receipts AS other
                      WHERE other.facility_id=requested AND other.reservation_id=booking
                        AND other.paid AND other.payment_id IS DISTINCT FROM expected_payment)
      AND NOT EXISTS (SELECT FROM public.checkout_confirmation_history AS stop
                      WHERE stop.facility_id=requested AND stop.reservation_id=booking AND stop.kind<>'confirmed')
      -- Only a protected dispatch accounts for a single charge. The
      -- callers accepting a cancellation or releasing without a refund
      -- never have a dispatch and still require zero evidence rows.
      AND (SELECT count(*) FROM public.checkout_refund_evidence AS x
           WHERE x.facility_id=requested AND x.reservation_id=booking)
          =CASE WHEN dispatched THEN 1 ELSE 0 END
      AND NOT EXISTS (SELECT FROM public.checkout_refund_history AS x
                      WHERE x.facility_id=requested AND x.reservation_id=booking);
$payment$;
REVOKE ALL ON FUNCTION customer_cancellation.payment_clear(uuid,uuid,text,boolean) FROM PUBLIC;

-- Both application and settlement must recheck the same payment, policy
-- and stop records. Each caller supplies its own facility authorization.
CREATE OR REPLACE FUNCTION customer_cancellation.booking_basis(
    requested uuid, booking uuid, customer uuid, dispatched boolean
)
RETURNS TABLE (
    hold_id uuid, payment_id text, currency text, total_minor bigint, booked timestamptz,
    attempted timestamptz, expires_at timestamptz, confirmed timestamptz, policy_effective_at timestamptz,
    customer_rule text, first_item uuid, first_use timestamptz
)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $basis$
    SELECT h.id AS hold_id,a.payment_id,a.currency,a.total_minor,r.created_at AS booked,
           a.created_at AS attempted,a.expires_at,c.recorded_at AS confirmed,
           t.policy_effective_at,t.customer_rule,i.id AS first_item,i.starts_at AS first_use
    FROM public.reservations AS r
    JOIN public.reservation_holds AS l ON l.facility_id=r.facility_id AND l.reservation_id=r.id AND l.user_id=r.user_id
    JOIN public.inventory_holds AS h ON h.facility_id=l.facility_id AND h.id=l.hold_id AND h.user_id=l.user_id
    JOIN public.cart_quotes AS q ON q.facility_id=h.facility_id AND q.id=h.quote_id AND q.user_id=h.user_id
    JOIN public.checkout_attempts AS a ON a.facility_id=r.facility_id AND a.reservation_id=r.id AND a.user_id=r.user_id
    JOIN public.checkout_confirmation_history AS c ON c.facility_id=a.facility_id AND c.reservation_id=a.reservation_id
      AND c.kind='confirmed' AND c.payment_id=a.payment_id AND c.currency=a.currency AND c.total_minor=a.total_minor
      AND c.created_at=a.created_at AND c.paid_at=a.paid_at AND c.expires_at=a.expires_at
    JOIN public.reservation_cancellation_terms AS t ON t.facility_id=r.facility_id AND t.reservation_id=r.id
      AND t.user_id=r.user_id AND t.reservation_created_at=r.created_at
    JOIN public.facility_cancellation_policies AS v ON v.facility_id=t.facility_id
      AND v.effective_at=t.policy_effective_at AND v.customer_rule=t.customer_rule AND v.closure_rule=t.closure_rule
    JOIN LATERAL (
        SELECT x.id,x.starts_at FROM public.reservation_items AS x
        WHERE x.facility_id=r.facility_id AND x.reservation_id=r.id ORDER BY x.starts_at,x.id LIMIT 1
    ) AS i ON true
    WHERE r.facility_id=requested AND r.id=booking AND r.user_id=customer
      AND r.status='confirmed' AND l.reservation_status=r.status AND h.state=r.status AND a.reservation_status=r.status
      AND l.payment_status='paid' AND a.state='paid_on_time' AND a.expires_at=h.expires_at
      AND a.total_minor=r.total_minor AND a.currency=r.currency AND a.total_minor=q.total_minor AND a.currency=q.currency
      AND h.created_at>=date_trunc('second',q.issued_at) AND h.created_at<q.expires_at
      AND h.created_at<=r.created_at AND r.created_at<=a.created_at AND a.created_at<=c.recorded_at
      AND r.created_at>=timestamptz '0001-01-01 00:00:00+00'
      AND NOT EXISTS (SELECT FROM public.reservation_items AS x
                      WHERE x.facility_id=r.facility_id AND x.reservation_id=r.id
                        AND x.starts_at>=timestamptz '10000-01-01 00:00:00+00')
      AND a.paid_at>=date_trunc('second',a.created_at) AND a.paid_at<a.expires_at AND a.paid_at<=c.recorded_at
      AND (a.paid_at>=r.created_at OR a.paid_at=date_trunc('second',r.created_at))
      AND t.customer_rule IN ('before_start','at_least_24_hours_before') AND v.effective_at<=r.created_at
      AND NOT EXISTS (SELECT FROM public.facility_cancellation_policies AS newer
                      WHERE newer.facility_id=r.facility_id AND newer.effective_at>v.effective_at
                        AND newer.effective_at<=r.created_at)
      AND customer_cancellation.payment_clear(requested,booking,a.payment_id,dispatched)
      AND checkout_confirmation.allocations_match(r.facility_id,r.id,h.id,q.id,a.total_minor);
$basis$;
REVOKE ALL ON FUNCTION customer_cancellation.booking_basis(uuid,uuid,uuid,boolean) FROM PUBLIC;

-- Existing receipts and release workers must remain readable after a
-- cancellation. Only a preview or a new acceptance needs this exclusion.
CREATE OR REPLACE FUNCTION customer_cancellation.offer(
    requested uuid, booking uuid, customer uuid, proof bytea
)
RETURNS TABLE (
    hold_id uuid, payment_id text, currency text, total_minor bigint, booked timestamptz,
    attempted timestamptz, expires_at timestamptz, confirmed timestamptz, policy_effective_at timestamptz,
    customer_rule text, first_item uuid, first_use timestamptz, evaluated_at timestamptz, refund_minor bigint
)
LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $offer$
DECLARE
    basis record;
    instant timestamptz;
BEGIN
    IF NOT customer_cancellation.lock_booking(requested,booking,customer) THEN RETURN; END IF;
    IF NOT customer_cancellation.lock_customer(customer,proof) THEN RETURN; END IF;

    SELECT b.* INTO basis FROM customer_cancellation.booking_basis(
        customer_cancellation.require_facility(requested),booking,customer,false
    ) AS b WHERE NOT EXISTS (
        SELECT FROM public.reservation_cancellations AS r
        WHERE r.facility_id=requested AND r.reservation_id=booking
    );
    IF NOT FOUND THEN RETURN; END IF;

    instant := clock_timestamp();
    IF NOT customer_cancellation.owns_booking(requested,booking,customer,proof,instant)
       OR instant<basis.confirmed OR instant>=basis.first_use THEN RETURN; END IF;
    -- The confirmation check compares all seats but does not constrain
    -- creation time. The acceptance snapshot cannot contain a future seat.
    IF EXISTS (
        SELECT FROM public.inventory_hold_claims AS hc
        JOIN public.inventory_claims AS c ON c.facility_id=hc.facility_id AND c.id=hc.claim_id
        WHERE hc.facility_id=requested AND hc.hold_id=basis.hold_id AND c.created_at>instant
    ) THEN RETURN; END IF;

    RETURN QUERY SELECT basis.hold_id,basis.payment_id,basis.currency,basis.total_minor,basis.booked,
        basis.attempted,basis.expires_at,basis.confirmed,basis.policy_effective_at,
        basis.customer_rule,basis.first_item,basis.first_use,instant,
        CASE WHEN basis.customer_rule='before_start' OR basis.first_use-instant>=interval '24 hours'
             THEN basis.total_minor ELSE 0 END;
END;
$offer$;
REVOKE ALL ON FUNCTION customer_cancellation.offer(uuid,uuid,uuid,bytea) FROM PUBLIC;

CREATE OR REPLACE FUNCTION customer_cancellation.preview(
    requested uuid, booking uuid, customer uuid, proof bytea
)
RETURNS TABLE (currency text, fee_minor bigint, refund_minor bigint, customer_rule text, first_use timestamptz)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $preview$
BEGIN
    PERFORM customer_cancellation.lock_scope(requested);
    IF NOT customer_cancellation.owns_booking(requested,booking,customer,proof,clock_timestamp()) THEN RETURN; END IF;
    RETURN QUERY
    SELECT b.currency,b.total_minor-b.refund_minor,b.refund_minor,b.customer_rule,b.first_use
    FROM customer_cancellation.offer(requested,booking,customer,proof) AS b;
END;
$preview$;
REVOKE ALL ON FUNCTION customer_cancellation.preview(uuid,uuid,uuid,bytea) FROM PUBLIC;

CREATE OR REPLACE FUNCTION customer_cancellation.accept(
    requested uuid, booking uuid, application uuid, customer uuid, proof bytea,
    expected_currency text, expected_fee bigint, expected_refund bigint
)
RETURNS TABLE (currency text, fee_minor bigint, refund_minor bigint, accepted_at timestamptz)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $accept$
DECLARE
    basis record;
    instant timestamptz;
    later timestamptz;
    refund bigint;
    captured bigint;
BEGIN
    PERFORM customer_cancellation.lock_scope(requested);
    IF application IS NULL OR expected_currency IS NULL OR expected_fee IS NULL OR expected_refund IS NULL
       OR NOT customer_cancellation.owns_booking(requested,booking,customer,proof,clock_timestamp()) THEN RETURN; END IF;

    -- The request ID is unique across facilities. A facility row alone
    -- cannot serialize two requests for different sites with the same ID.
    PERFORM pg_advisory_xact_lock(hashtextextended(application::text,190));
    IF EXISTS (SELECT FROM public.reservation_cancellations AS r
               WHERE r.facility_id=requested AND r.reservation_id=booking) THEN
        RETURN QUERY
        SELECT o.* FROM customer_cancellation.outcome(requested,booking,application,customer,proof) AS o
        WHERE o.currency COLLATE "C"=expected_currency AND o.fee_minor=expected_fee AND o.refund_minor=expected_refund;
        RETURN;
    END IF;
    SELECT b.* INTO basis FROM customer_cancellation.offer(requested,booking,customer,proof) AS b
    WHERE b.currency COLLATE "C"=expected_currency;
    IF NOT FOUND THEN RETURN; END IF;
    instant := basis.evaluated_at;
    refund := basis.refund_minor;
    IF expected_fee IS DISTINCT FROM basis.total_minor-refund OR expected_refund IS DISTINCT FROM refund THEN
        RETURN;
    END IF;

    -- A conflicting insert outside this entry point may still roll back
    -- after a wait. Reject a stale session or a changed price band then.
    BEGIN
        INSERT INTO public.reservation_cancellations(
            facility_id,reservation_id,request_id,user_id,hold_id,payment_id,currency,total_minor,
            reservation_created_at,checkout_created_at,hold_expires_at,confirmed_at,policy_effective_at,
            customer_rule,first_item_id,first_use_at,accepted_at,fee_minor,refund_minor
        ) VALUES (
            requested,booking,application,customer,basis.hold_id,basis.payment_id,basis.currency,basis.total_minor,
            basis.booked,basis.attempted,basis.expires_at,basis.confirmed,basis.policy_effective_at,
            basis.customer_rule,basis.first_item,basis.first_use,instant,basis.total_minor-refund,refund
        ) ON CONFLICT DO NOTHING;
        IF NOT FOUND THEN RETURN; END IF;
        INSERT INTO public.cancellation_claim_snapshots
        SELECT * FROM customer_cancellation.current_claims(requested,booking,application,basis.hold_id);
        GET DIAGNOSTICS captured = ROW_COUNT;
        IF captured NOT BETWEEN 1 AND 256
           OR customer_cancellation.claims_match(requested,booking,application,basis.hold_id) IS NOT TRUE THEN
            RAISE SQLSTATE 'P0190' USING MESSAGE='Incomplete cancellation allocation history';
        END IF;
        later := clock_timestamp();
        IF later<instant OR later>=basis.first_use
           OR NOT customer_cancellation.owns_booking(requested,booking,customer,proof,later)
           OR (basis.customer_rule='at_least_24_hours_before' AND refund>0 AND basis.first_use-later<interval '24 hours') THEN
            RAISE SQLSTATE 'P0190' USING MESSAGE='Cancellation window changed';
        END IF;
    EXCEPTION WHEN SQLSTATE 'P0190' THEN
        RETURN;
    END;
    RETURN QUERY SELECT basis.currency, basis.total_minor-refund, refund, instant;
END;
$accept$;
REVOKE ALL ON FUNCTION customer_cancellation.accept(uuid,uuid,uuid,uuid,bytea,text,bigint,bigint) FROM PUBLIC;
