CREATE OR REPLACE FUNCTION cancellation_release.require_facility(requested uuid)
RETURNS uuid LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $scope$
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' OR NOT EXISTS (
        SELECT FROM public.cancellation_release_roles AS b
        JOIN pg_catalog.pg_roles AS u ON u.oid::bigint=b.role_oid AND u.rolname::text COLLATE "C"=b.role_name
        WHERE u.rolname=session_user AND b.enabled AND b.facility_id=requested
          AND u.rolcanlogin AND NOT (u.rolsuper OR u.rolinherit OR u.rolcreatedb OR u.rolcreaterole
              OR u.rolreplication OR u.rolbypassrls)
          AND NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members AS m WHERE m.member=u.oid OR m.roleid=u.oid)
    ) THEN
        RAISE insufficient_privilege USING MESSAGE='Release scope unavailable';
    END IF;
    RETURN requested;
END;
$scope$;
REVOKE ALL ON FUNCTION cancellation_release.require_facility(uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION cancellation_release.lock_scope(requested uuid)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $lock$
BEGIN
    PERFORM cancellation_release.require_facility(requested);
    PERFORM 1 FROM public.cancellation_release_roles AS b
    JOIN pg_catalog.pg_roles AS u ON u.oid::bigint=b.role_oid AND u.rolname::text COLLATE "C"=b.role_name
    WHERE u.rolname=session_user AND b.enabled AND b.facility_id=requested FOR SHARE OF b;
    IF NOT FOUND THEN
        RAISE insufficient_privilege USING MESSAGE='Release scope unavailable';
    END IF;
    PERFORM cancellation_release.require_facility(requested);
END;
$lock$;
REVOKE ALL ON FUNCTION cancellation_release.lock_scope(uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION cancellation_release.outcome(requested uuid, booking uuid, application uuid)
RETURNS TABLE (resolved_at timestamptz, released_at timestamptz)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $outcome$
BEGIN
    PERFORM cancellation_release.lock_scope(requested);
    RETURN QUERY
    SELECT d.resolved_at,l.released_at
    FROM public.reservation_cancellations AS r
    JOIN public.cancellation_refund_results AS d ON d.facility_id=r.facility_id AND d.reservation_id=r.reservation_id
      AND d.request_id=r.request_id AND d.accepted_at=r.accepted_at AND d.refund_minor=r.refund_minor
    JOIN public.cancellation_inventory_releases AS l ON l.facility_id=r.facility_id AND l.reservation_id=r.reservation_id
      AND l.request_id=r.request_id AND l.hold_id=r.hold_id AND l.resolved_at=d.resolved_at
    WHERE r.facility_id=cancellation_release.require_facility(requested) AND r.reservation_id=booking
      AND r.request_id=application AND r.refund_minor=0 AND d.result='not_required';
END;
$outcome$;
REVOKE ALL ON FUNCTION cancellation_release.outcome(uuid,uuid,uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION cancellation_release.complete_without_refund(
    requested uuid, booking uuid, application uuid
)
RETURNS TABLE (resolved_at timestamptz, released_at timestamptz)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $complete$
DECLARE
    customer uuid;
    accepted timestamptz;
    held uuid;
    expected bigint;
    changed bigint;
    instant timestamptz;
BEGIN
    PERFORM cancellation_release.lock_scope(requested);
    SELECT r.user_id INTO customer FROM public.reservation_cancellations AS r
    WHERE r.facility_id=requested AND r.reservation_id=booking AND r.request_id=application AND r.refund_minor=0;
    IF NOT FOUND THEN RETURN; END IF;
    IF NOT customer_cancellation.lock_booking(requested,booking,customer) THEN RETURN; END IF;

    -- A preceding release may have committed during the lock wait.
    -- Released seats can already belong to another reservation.
    RETURN QUERY SELECT * FROM cancellation_release.outcome(requested,booking,application);
    IF FOUND THEN RETURN; END IF;

    SELECT r.accepted_at,r.hold_id INTO accepted,held
    FROM public.reservation_cancellations AS r
    JOIN customer_cancellation.booking_basis(
        cancellation_release.require_facility(requested),booking,customer,false
    ) AS b ON b.hold_id=r.hold_id AND b.payment_id=r.payment_id AND b.currency=r.currency
      AND b.total_minor=r.total_minor AND b.booked=r.reservation_created_at AND b.attempted=r.checkout_created_at
      AND b.expires_at=r.hold_expires_at AND b.confirmed=r.confirmed_at AND b.policy_effective_at=r.policy_effective_at
      AND b.customer_rule=r.customer_rule AND b.first_item=r.first_item_id AND b.first_use=r.first_use_at
    WHERE r.facility_id=requested AND r.reservation_id=booking AND r.request_id=application AND r.user_id=customer
      AND r.refund_minor=0 AND r.fee_minor=r.total_minor AND r.total_minor>0
      AND r.customer_rule='at_least_24_hours_before' AND r.accepted_at<r.first_use_at
      AND r.first_use_at-r.accepted_at<interval '24 hours'
      AND NOT EXISTS (SELECT FROM public.cancellation_refund_starts AS s
                      WHERE s.facility_id=requested AND s.reservation_id=booking)
      AND NOT EXISTS (SELECT FROM public.cancellation_refund_results AS d
                      WHERE d.facility_id=requested AND d.reservation_id=booking)
      AND NOT EXISTS (SELECT FROM public.cancellation_inventory_releases AS l
                      WHERE l.facility_id=requested AND l.reservation_id=booking);
    IF NOT FOUND THEN RETURN; END IF;
    IF customer_cancellation.claims_match(requested,booking,application,held) IS NOT TRUE THEN RETURN; END IF;
    SELECT count(*) INTO expected FROM public.cancellation_claim_snapshots AS s
    WHERE s.facility_id=requested AND s.reservation_id=booking AND s.request_id=application AND s.hold_id=held;

    instant := clock_timestamp();
    IF expected NOT BETWEEN 1 AND 256 OR instant<accepted THEN RETURN; END IF;
    INSERT INTO public.cancellation_refund_results(
        facility_id,reservation_id,request_id,refund_minor,accepted_at,result,resolved_at
    ) VALUES (requested,booking,application,0,accepted,'not_required',instant)
    ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN RETURN; END IF;

    UPDATE public.inventory_claims AS c SET released_at=instant
    FROM public.cancellation_claim_snapshots AS s
    WHERE s.facility_id=requested AND s.reservation_id=booking AND s.request_id=application AND s.hold_id=held
      AND c.facility_id=s.facility_id AND c.id=s.claim_id AND c.released_at IS NULL;
    GET DIAGNOSTICS changed = ROW_COUNT;
    IF changed<>expected THEN RAISE EXCEPTION 'Incomplete inventory release'; END IF;
    INSERT INTO public.cancellation_inventory_releases(
        facility_id,reservation_id,request_id,hold_id,resolved_at,released_at
    ) VALUES (requested,booking,application,held,instant,instant);
    IF NOT FOUND THEN RAISE EXCEPTION 'Missing release history'; END IF;
    PERFORM cancellation_release.require_facility(requested);
    RETURN QUERY SELECT instant,instant;
END;
$complete$;
REVOKE ALL ON FUNCTION cancellation_release.complete_without_refund(uuid,uuid,uuid) FROM PUBLIC;
