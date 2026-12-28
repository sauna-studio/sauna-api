-- The facility cancels a booking that has not started. The amount is always the
-- whole payment, so the person who decides never supplies it.
CREATE OR REPLACE FUNCTION customer_cancellation.staff_allows(
    requested uuid, staff uuid, proof bytea, deciding boolean, instant timestamptz
)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $staff$
    SELECT EXISTS (
        SELECT FROM public.facility_memberships AS m
        JOIN public.auth_sessions AS s ON s.user_id=m.user_id
        JOIN public.passkey_credentials AS c ON c.user_id=s.user_id AND c.id=s.credential_id
        WHERE m.facility_id=customer_cancellation.require_facility(requested) AND m.user_id=staff
          AND m.status='active' AND (m.role IN ('owner','manager') OR (NOT deciding AND m.role='staff'))
          AND octet_length(proof)=32 AND s.token_hash=proof AND s.origin COLLATE "C"='http://localhost:5174'
          AND s.created_at<=instant AND instant<s.expires_at AND s.revoked_at IS NULL
          AND c.created_at<=instant AND c.revoked_at IS NULL
    );
$staff$;
REVOKE ALL ON FUNCTION customer_cancellation.staff_allows(uuid,uuid,bytea,boolean,timestamptz) FROM PUBLIC;

-- Take this after the booking. A waiting decision must not hold up the
-- revocation of a membership, which skips rows that are locked.
CREATE OR REPLACE FUNCTION customer_cancellation.lock_staff(requested uuid, staff uuid, proof bytea)
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $lock$
BEGIN
    PERFORM 1 FROM public.auth_sessions AS s
    JOIN public.passkey_credentials AS c ON c.user_id=s.user_id AND c.id=s.credential_id
    WHERE s.user_id=staff AND s.token_hash=proof AND s.origin COLLATE "C"='http://localhost:5174'
      AND s.revoked_at IS NULL AND c.revoked_at IS NULL FOR SHARE OF s,c;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM 1 FROM public.facility_memberships AS m
    WHERE m.facility_id=requested AND m.user_id=staff AND m.status='active' FOR SHARE;
    RETURN FOUND;
END;
$lock$;
REVOKE ALL ON FUNCTION customer_cancellation.lock_staff(uuid,uuid,bytea) FROM PUBLIC;

-- Reads without locks, so every row that leaves checks the person again.
-- Accepting checks everything else again.
CREATE OR REPLACE FUNCTION customer_cancellation.facility_preview(
    requested uuid, booking uuid, staff uuid, proof bytea
)
RETURNS TABLE (
    state text, currency text, total_minor bigint, refund_minor bigint, first_use timestamptz,
    accepted_at timestamptz, by_facility boolean, unblocked_claims integer
)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $preview$
DECLARE
    target record;
    paid boolean;
    instant timestamptz;
BEGIN
    PERFORM customer_cancellation.lock_scope(requested);
    instant := clock_timestamp();
    IF NOT customer_cancellation.staff_allows(requested,staff,proof,false,instant) THEN RETURN; END IF;
    SELECT r.user_id,r.status,r.currency,r.total_minor,l.hold_id,
           (SELECT min(i.starts_at) FROM public.reservation_items AS i
            WHERE i.facility_id=r.facility_id AND i.reservation_id=r.id) AS first_use INTO target
    FROM public.reservations AS r
    LEFT JOIN public.reservation_holds AS l ON l.facility_id=r.facility_id AND l.reservation_id=r.id
    WHERE r.facility_id=requested AND r.id=booking
      AND customer_cancellation.staff_allows(requested,staff,proof,false,clock_timestamp());
    IF NOT FOUND THEN RETURN; END IF;

    RETURN QUERY SELECT 'accepted'::text,x.currency,x.total_minor,x.refund_minor,x.first_use_at,x.accepted_at,
        x.decided_by IS NOT NULL,NULL::integer
    FROM public.reservation_cancellations AS x WHERE x.facility_id=requested AND x.reservation_id=booking
      AND customer_cancellation.staff_allows(requested,staff,proof,false,clock_timestamp());
    IF FOUND THEN RETURN; END IF;

    -- A late or unresolved payment leaves the reservation pending or expired while money may have been taken.
    paid := EXISTS (SELECT FROM public.checkout_attempts AS a
                    WHERE a.facility_id=requested AND a.reservation_id=booking
                      AND a.state NOT IN ('creating','open','expired'))
         OR EXISTS (SELECT FROM public.checkout_event_receipts AS e
                    WHERE e.facility_id=requested AND e.reservation_id=booking AND e.paid);
    state := CASE
        WHEN NOT paid AND target.status='pending_payment' THEN 'unpaid'
        WHEN NOT paid AND target.status IN ('cancelled','expired') THEN 'inactive'
        WHEN target.first_use<=instant THEN 'started'
        WHEN target.user_id=staff THEN 'own_booking'
        WHEN target.status='confirmed' AND EXISTS (
            SELECT FROM customer_cancellation.booking_basis(requested,booking,target.user_id,false) AS b
            WHERE b.confirmed<=instant AND instant<b.first_use
        ) THEN 'available'
        ELSE 'needs_review'
    END;
    currency := target.currency;
    total_minor := target.total_minor;
    first_use := target.first_use;
    IF state='available' THEN
        refund_minor := target.total_minor;
        -- Seats return to sale after the refund unless a stop covers their whole period.
        SELECT count(*)::integer INTO unblocked_claims
        FROM public.inventory_hold_claims AS hc
        JOIN public.inventory_claims AS c ON c.facility_id=hc.facility_id AND c.id=hc.claim_id
        WHERE hc.facility_id=requested AND hc.hold_id=target.hold_id AND c.released_at IS NULL
          AND NOT coalesce((
              SELECT range_agg(tstzrange(b.starts_at,b.ends_at,'[)')) @> tstzrange(c.starts_at,c.ends_at,'[)')
              FROM public.inventory_blocks AS b
              WHERE b.facility_id=c.facility_id AND (b.resource_id IS NULL OR b.resource_id=c.resource_id)
                AND b.released_at IS NULL
          ),false);
    END IF;
    IF NOT customer_cancellation.staff_allows(requested,staff,proof,false,clock_timestamp()) THEN RETURN; END IF;
    RETURN NEXT;
END;
$preview$;
REVOKE ALL ON FUNCTION customer_cancellation.facility_preview(uuid,uuid,uuid,bytea) FROM PUBLIC;

-- Reports acceptance only. Current staff may read what a former manager decided.
CREATE OR REPLACE FUNCTION customer_cancellation.facility_outcome(
    requested uuid, booking uuid, application uuid, staff uuid, proof bytea
)
RETURNS TABLE (currency text, refund_minor bigint, reason text, accepted_at timestamptz)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $receipt$
BEGIN
    PERFORM customer_cancellation.lock_scope(requested);
    RETURN QUERY
    SELECT r.currency,r.refund_minor,r.closure_reason,r.accepted_at
    FROM public.reservation_cancellations AS r
    WHERE r.facility_id=customer_cancellation.require_facility(requested)
      AND r.reservation_id=booking AND r.request_id=application AND r.decided_by IS NOT NULL
      AND customer_cancellation.staff_allows(requested,staff,proof,false,clock_timestamp());
END;
$receipt$;
REVOKE ALL ON FUNCTION customer_cancellation.facility_outcome(uuid,uuid,uuid,uuid,bytea) FROM PUBLIC;

CREATE OR REPLACE FUNCTION customer_cancellation.facility_accept(
    requested uuid, booking uuid, application uuid, staff uuid, proof bytea,
    cause text, expected_currency text, expected_refund bigint
)
RETURNS TABLE (currency text, refund_minor bigint, reason text, accepted_at timestamptz)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $accept$
DECLARE
    customer uuid;
    basis record;
    instant timestamptz;
    later timestamptz;
    captured bigint;
BEGIN
    PERFORM customer_cancellation.lock_scope(requested);
    IF application IS NULL OR expected_currency IS NULL OR expected_refund IS NULL
       OR cause IS NULL OR cause NOT IN ('maintenance','flood','weather','other')
       OR NOT customer_cancellation.staff_allows(requested,staff,proof,true,clock_timestamp()) THEN RETURN; END IF;
    SELECT r.user_id INTO customer FROM public.reservations AS r WHERE r.facility_id=requested AND r.id=booking;
    IF NOT FOUND THEN RETURN; END IF;

    -- The same lock as a customer's request, because the IDs share one key.
    PERFORM pg_advisory_xact_lock(hashtextextended(application::text,190));
    -- A repeated request must find its record even after the visit, refund or release.
    IF EXISTS (SELECT FROM public.reservation_cancellations AS r
               WHERE r.facility_id=requested AND r.reservation_id=booking) THEN
        RETURN QUERY
        SELECT o.* FROM customer_cancellation.facility_outcome(requested,booking,application,staff,proof) AS o
        JOIN public.reservation_cancellations AS r ON r.facility_id=requested AND r.reservation_id=booking
          AND r.request_id=application AND r.decided_by=staff
        WHERE o.currency COLLATE "C"=expected_currency AND o.refund_minor=expected_refund AND o.reason COLLATE "C"=cause;
        RETURN;
    END IF;

    IF NOT customer_cancellation.lock_booking(requested,booking,customer)
       OR NOT customer_cancellation.lock_staff(requested,staff,proof) THEN RETURN; END IF;
    SELECT b.* INTO basis FROM customer_cancellation.booking_basis(
        customer_cancellation.require_facility(requested),booking,customer,false
    ) AS b WHERE NOT EXISTS (
        SELECT FROM public.reservation_cancellations AS r
        WHERE r.facility_id=requested AND r.reservation_id=booking
    );
    IF NOT FOUND THEN RETURN; END IF;
    instant := clock_timestamp();
    IF NOT customer_cancellation.staff_allows(requested,staff,proof,true,instant) OR customer=staff
       OR instant<basis.confirmed OR instant>=basis.first_use
       OR basis.currency COLLATE "C"<>expected_currency OR basis.total_minor<>expected_refund
       OR EXISTS (
           SELECT FROM public.inventory_hold_claims AS hc
           JOIN public.inventory_claims AS c ON c.facility_id=hc.facility_id AND c.id=hc.claim_id
           WHERE hc.facility_id=requested AND hc.hold_id=basis.hold_id AND c.created_at>instant
       ) THEN RETURN; END IF;

    BEGIN
        INSERT INTO public.reservation_cancellations(
            facility_id,reservation_id,request_id,user_id,hold_id,payment_id,currency,total_minor,
            reservation_created_at,checkout_created_at,hold_expires_at,confirmed_at,policy_effective_at,
            customer_rule,first_item_id,first_use_at,accepted_at,fee_minor,refund_minor,decided_by,closure_reason
        ) VALUES (
            requested,booking,application,customer,basis.hold_id,basis.payment_id,basis.currency,basis.total_minor,
            basis.booked,basis.attempted,basis.expires_at,basis.confirmed,basis.policy_effective_at,
            basis.customer_rule,basis.first_item,basis.first_use,instant,0,basis.total_minor,staff,cause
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
           OR NOT customer_cancellation.staff_allows(requested,staff,proof,true,later) THEN
            RAISE SQLSTATE 'P0190' USING MESSAGE='Cancellation window changed';
        END IF;
    EXCEPTION WHEN SQLSTATE 'P0190' THEN
        RETURN;
    END;
    RETURN QUERY SELECT basis.currency,basis.total_minor,cause,instant;
END;
$accept$;
REVOKE ALL ON FUNCTION customer_cancellation.facility_accept(uuid,uuid,uuid,uuid,bytea,text,text,bigint) FROM PUBLIC;
