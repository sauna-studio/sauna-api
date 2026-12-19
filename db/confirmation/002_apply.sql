CREATE OR REPLACE FUNCTION checkout_confirmation.apply(
    requested uuid, booking uuid, expected_hold uuid, expected_quote uuid, expected_key uuid,
    expected_event text, expected_type text, expected_session text, expected_payment text,
    expected_currency text, expected_total bigint, created_us bigint, expires_us bigint, paid_us bigint, decision text
)
RETURNS TABLE (status text, refund_observed boolean, dispute_observed boolean)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $apply$
DECLARE
    prior record;
    result record;
    additions text[] := '{}';
    inserted integer;
BEGIN
    PERFORM checkout_confirmation.require_facility(requested);
    IF decision IS NULL OR decision COLLATE "C" NOT IN
        ('confirm','refund_observed','dispute_observed','refund_and_dispute_observed') THEN
        RAISE invalid_parameter_value USING MESSAGE='Invalid confirmation decision';
    END IF;

    PERFORM 1 FROM public.checkout_confirmation_roles AS b
    JOIN pg_catalog.pg_roles AS u ON u.oid::bigint=b.role_oid AND u.rolname::text COLLATE "C"=b.role_name
    WHERE u.rolname=session_user AND b.enabled AND b.facility_id=requested FOR SHARE OF b;
    IF NOT FOUND THEN
        RAISE insufficient_privilege USING MESSAGE='Confirmation scope unavailable';
    END IF;
    PERFORM checkout_confirmation.require_facility(requested);

    -- Parent UPDATE locks also conflict with FK checks for new lines, claims
    -- and refund evidence. Check the complete payment in a fresh statement
    -- after the last lock wait, never from the candidate query snapshot.
    PERFORM 1 FROM public.facilities AS f WHERE f.id=requested FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;
    PERFORM 1 FROM public.inventory_holds AS h
    WHERE h.facility_id=requested AND h.id=expected_hold AND h.quote_id=expected_quote FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;
    PERFORM 1 FROM public.reservations AS r WHERE r.facility_id=requested AND r.id=booking FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;
    PERFORM 1 FROM public.reservation_holds AS l
    WHERE l.facility_id=requested AND l.reservation_id=booking AND l.hold_id=expected_hold FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;
    PERFORM 1 FROM public.checkout_attempts AS a
    WHERE a.facility_id=requested AND a.reservation_id=booking AND a.create_key=expected_key FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;

    IF decision='confirm' THEN
        PERFORM 1 FROM public.cart_quotes AS q WHERE q.facility_id=requested AND q.id=expected_quote FOR UPDATE;
        IF NOT FOUND THEN RETURN; END IF;
        PERFORM 1 FROM public.cart_quote_items AS i
        WHERE i.facility_id=requested AND i.quote_id=expected_quote ORDER BY i.position FOR UPDATE;
        PERFORM 1 FROM public.reservation_items AS i
        WHERE i.facility_id=requested AND i.reservation_id=booking ORDER BY i.id FOR UPDATE;
        PERFORM 1 FROM public.reservation_item_positions AS p
        WHERE p.facility_id=requested AND p.reservation_id=booking ORDER BY p.position FOR SHARE;
        PERFORM 1 FROM public.inventory_hold_claims AS hc
        WHERE hc.facility_id=requested AND hc.hold_id=expected_hold ORDER BY hc.claim_id FOR SHARE;
        PERFORM 1 FROM public.inventory_claims AS c
        JOIN public.inventory_hold_claims AS hc ON hc.facility_id=c.facility_id AND hc.claim_id=c.id
        WHERE hc.facility_id=requested AND hc.hold_id=expected_hold ORDER BY c.id FOR UPDATE OF c;
    END IF;

    SELECT * INTO prior FROM checkout_confirmation.outcome(
        requested, booking, expected_hold, expected_quote, expected_key,
        expected_event, expected_type, expected_session, expected_payment, expected_currency,
        expected_total, created_us, expires_us, paid_us);
    IF NOT FOUND THEN RETURN; END IF;

    IF decision='confirm' THEN
        IF prior.status='pending' AND NOT prior.refund_observed AND NOT prior.dispute_observed THEN
            IF NOT checkout_confirmation.allocations_match(requested,booking,expected_hold,expected_quote,expected_total) THEN
                RETURN;
            END IF;

            UPDATE public.reservation_holds AS l SET payment_status='paid'
            WHERE l.facility_id=requested AND l.reservation_id=booking AND l.hold_id=expected_hold
              AND l.reservation_status='pending_payment' AND l.payment_status='not_started';
            IF NOT FOUND THEN RAISE EXCEPTION 'Payment transition failed'; END IF;

            UPDATE public.reservations AS r SET status='confirmed'
            WHERE r.facility_id=requested AND r.id=booking AND r.status='pending_payment';
            IF NOT FOUND THEN RAISE EXCEPTION 'Reservation transition failed'; END IF;

            UPDATE public.inventory_holds AS h SET state='confirmed'
            WHERE h.facility_id=requested AND h.id=expected_hold AND h.state='pending_payment';
            IF NOT FOUND THEN RAISE EXCEPTION 'Hold transition failed'; END IF;
            additions := ARRAY['confirmed'];
        END IF;
    ELSE
        -- A stop pertains to the same verified payment even if another
        -- transaction already confirmed it or the allocations are damaged.
        IF decision IN ('refund_observed','refund_and_dispute_observed') AND NOT prior.refund_observed THEN
            additions := array_append(additions,'refund_observed');
        END IF;
        IF decision IN ('dispute_observed','refund_and_dispute_observed') AND NOT prior.dispute_observed THEN
            additions := array_append(additions,'dispute_observed');
        END IF;
    END IF;

    IF cardinality(additions)=0 THEN
        RETURN QUERY SELECT prior.status, prior.refund_observed, prior.dispute_observed;
        RETURN;
    END IF;

    INSERT INTO public.checkout_confirmation_history
        (facility_id,reservation_id,kind,event_id,session_id,payment_id,currency,total_minor,
         created_at,expires_at,paid_at,reservation_status)
    SELECT a.facility_id,a.reservation_id,k.kind,expected_event,a.session_id,a.payment_id,a.currency,a.total_minor,
           a.created_at,a.expires_at,a.paid_at,CASE WHEN k.kind='confirmed' THEN 'confirmed' END
    FROM public.checkout_attempts AS a CROSS JOIN unnest(additions) AS k(kind)
    WHERE a.facility_id=(SELECT checkout_confirmation.require_facility(requested)) AND a.reservation_id=booking;
    GET DIAGNOSTICS inserted = ROW_COUNT;
    IF inserted<>cardinality(additions) THEN RAISE EXCEPTION 'Confirmation history incomplete'; END IF;

    SELECT * INTO STRICT result FROM checkout_confirmation.outcome(
        requested, booking, expected_hold, expected_quote, expected_key,
        expected_event, expected_type, expected_session, expected_payment, expected_currency,
        expected_total, created_us, expires_us, paid_us);
    IF ('confirmed'=ANY(additions) AND result.status<>'confirmed')
       OR ('refund_observed'=ANY(additions) AND NOT result.refund_observed)
       OR ('dispute_observed'=ANY(additions) AND NOT result.dispute_observed) THEN
        RAISE EXCEPTION 'Confirmation result inconsistent';
    END IF;
    RETURN QUERY SELECT result.status,result.refund_observed,result.dispute_observed;
END;
$apply$;
REVOKE ALL ON FUNCTION checkout_confirmation.apply(
    uuid,uuid,uuid,uuid,uuid,text,text,text,text,text,bigint,bigint,bigint,bigint,text
) FROM PUBLIC;
