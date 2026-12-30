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

-- Both settlement paths must release exactly the saved seats and
-- record completion in the same transaction as the last update.
CREATE OR REPLACE FUNCTION cancellation_release.write_release(
    requested uuid, booking uuid, application uuid, held uuid, expected bigint,
    resolved timestamptz, instant timestamptz
)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $write$
DECLARE changed bigint;
BEGIN
    PERFORM cancellation_release.require_facility(requested);
    UPDATE public.inventory_claims AS c SET released_at=instant
    FROM public.cancellation_claim_snapshots AS s
    WHERE s.facility_id=requested AND s.reservation_id=booking AND s.request_id=application AND s.hold_id=held
      AND c.facility_id=s.facility_id AND c.id=s.claim_id AND c.released_at IS NULL;
    GET DIAGNOSTICS changed = ROW_COUNT;
    IF changed<>expected THEN RAISE EXCEPTION 'Incomplete inventory release'; END IF;

    INSERT INTO public.cancellation_inventory_releases(
        facility_id,reservation_id,request_id,hold_id,resolved_at,released_at
    ) VALUES (requested,booking,application,held,resolved,instant);
    IF NOT FOUND OR NOT EXISTS (
        SELECT FROM public.cancellation_inventory_releases AS l
        WHERE l.facility_id=requested AND l.reservation_id=booking AND l.request_id=application
          AND l.hold_id=held AND l.resolved_at=resolved AND l.released_at=instant
    ) THEN RAISE EXCEPTION 'Missing release history'; END IF;

    -- An UPDATE trigger can leave the old value while still counting
    -- the row as changed. Verify the persisted times after both writes.
    IF (SELECT count(*) FROM public.cancellation_claim_snapshots s
        JOIN public.inventory_claims c ON c.facility_id=s.facility_id AND c.id=s.claim_id
        WHERE s.facility_id=requested AND s.reservation_id=booking AND s.request_id=application
          AND s.hold_id=held AND c.released_at=instant)<>expected THEN
        RAISE EXCEPTION 'Incomplete inventory release';
    END IF;
    PERFORM cancellation_release.require_facility(requested);
END;
$write$;
REVOKE ALL ON FUNCTION cancellation_release.write_release(
    uuid,uuid,uuid,uuid,bigint,timestamptz,timestamptz
) FROM PUBLIC;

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

    PERFORM cancellation_release.write_release(requested,booking,application,held,expected,instant,instant);
    RETURN QUERY SELECT instant,instant;
END;
$complete$;
REVOKE ALL ON FUNCTION cancellation_release.complete_without_refund(uuid,uuid,uuid) FROM PUBLIC;

-- Historical identity survives a later stop or resale. This is not
-- permission to release, which also requires a live, locked booking.
CREATE OR REPLACE FUNCTION cancellation_release.verified_refund(
    requested uuid, booking uuid, application uuid
)
RETURNS TABLE (hold_id uuid, resolved_at timestamptz)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $refund$
    SELECT r.hold_id,z.resolved_at
    FROM public.reservation_cancellations r
    JOIN public.cancellation_refund_starts s ON s.facility_id=r.facility_id AND s.reservation_id=r.reservation_id
      AND s.request_id=r.request_id AND s.refund_minor=r.refund_minor AND s.accepted_at=r.accepted_at
    JOIN public.cancellation_refund_targets t ON t.facility_id=s.facility_id AND t.reservation_id=s.reservation_id
      AND t.request_id=s.request_id AND t.refund_key=s.refund_key AND t.started_at=s.started_at
      AND t.refund_minor=s.refund_minor AND t.payment_id=r.payment_id AND t.currency=r.currency
      AND t.checkout_created_at=r.checkout_created_at AND t.expires_at=r.hold_expires_at
    JOIN public.cancellation_refund_dispatches d ON d.facility_id=t.facility_id AND d.reservation_id=t.reservation_id
      AND d.request_id=t.request_id AND d.refund_key=t.refund_key AND d.started_at=t.started_at
    JOIN public.refund_bindings b ON b.facility_id=t.facility_id AND b.reservation_id=t.reservation_id
      AND b.request_id=t.request_id AND b.payment_id=t.payment_id AND b.expires_at=t.expires_at AND b.paid_at=t.paid_at
    JOIN public.cancellation_refund_results z ON z.facility_id=t.facility_id AND z.reservation_id=t.reservation_id
      AND z.request_id=t.request_id AND z.refund_key=t.refund_key AND z.started_at=t.started_at
      AND z.accepted_at=r.accepted_at AND z.refund_minor=t.refund_minor AND z.refund_id=b.refund_id
    WHERE r.facility_id=cancellation_release.require_facility(requested) AND r.reservation_id=booking
      AND r.request_id=application AND z.result='succeeded' AND r.total_minor=r.refund_minor
      AND r.total_minor>0 AND r.fee_minor=0 AND t.paid_at<t.expires_at
      AND r.accepted_at<=s.started_at AND s.started_at<=d.authorized_at AND d.authorized_at<=z.resolved_at;
$refund$;
REVOKE ALL ON FUNCTION cancellation_release.verified_refund(uuid,uuid,uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION cancellation_release.refunded_outcome(requested uuid, booking uuid, application uuid)
RETURNS TABLE (resolved_at timestamptz, released_at timestamptz)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $outcome$
BEGIN
    PERFORM cancellation_release.lock_scope(requested);
    RETURN QUERY
    SELECT v.resolved_at,l.released_at
    FROM cancellation_release.verified_refund(requested,booking,application) v
    JOIN public.cancellation_inventory_releases l ON l.facility_id=requested AND l.reservation_id=booking
      AND l.request_id=application AND l.hold_id=v.hold_id AND l.resolved_at=v.resolved_at;
END;
$outcome$;
REVOKE ALL ON FUNCTION cancellation_release.refunded_outcome(uuid,uuid,uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION cancellation_release.complete_after_refund(
    requested uuid, booking uuid, application uuid
)
RETURNS TABLE (resolved_at timestamptz, released_at timestamptz)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $complete$
DECLARE
    customer uuid;
    held uuid;
    resolved timestamptz;
    expected bigint;
    instant timestamptz;
BEGIN
    PERFORM cancellation_release.lock_scope(requested);
    SELECT r.user_id INTO customer FROM public.reservation_cancellations r
    WHERE r.facility_id=requested AND r.reservation_id=booking AND r.request_id=application AND r.refund_minor>0;
    IF NOT FOUND THEN RETURN; END IF;
    IF NOT customer_cancellation.lock_booking(requested,booking,customer) THEN RETURN; END IF;

    -- The stop writer does not lock the booking. Its target lock and
    -- the stop FK both conflict with this lock. The release owner
    -- never needs to update or lock the immutable start separately.
    PERFORM 1 FROM public.cancellation_refund_targets t
    WHERE t.facility_id=requested AND t.reservation_id=booking AND t.request_id=application FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;
    PERFORM cancellation_release.require_facility(requested);
    RETURN QUERY SELECT * FROM cancellation_release.refunded_outcome(requested,booking,application);
    IF FOUND THEN RETURN; END IF;

    SELECT r.hold_id,v.resolved_at INTO held,resolved
    FROM public.reservation_cancellations r
    JOIN cancellation_release.verified_refund(requested,booking,application) v ON v.hold_id=r.hold_id
    JOIN customer_cancellation.booking_basis(
        cancellation_release.require_facility(requested),booking,customer,true
    ) AS b ON b.hold_id=r.hold_id AND b.payment_id=r.payment_id AND b.currency=r.currency
      AND b.total_minor=r.total_minor AND b.booked=r.reservation_created_at AND b.attempted=r.checkout_created_at
      AND b.expires_at=r.hold_expires_at AND b.confirmed=r.confirmed_at AND b.policy_effective_at=r.policy_effective_at
      AND b.customer_rule=r.customer_rule AND b.first_item=r.first_item_id AND b.first_use=r.first_use_at
    WHERE r.facility_id=requested AND r.reservation_id=booking AND r.request_id=application AND r.user_id=customer
      AND r.accepted_at<r.first_use_at AND (r.decided_by IS NOT NULL OR r.customer_rule='before_start' OR
          (r.customer_rule='at_least_24_hours_before' AND r.first_use_at-r.accepted_at>=interval '24 hours'))
      AND NOT EXISTS (SELECT FROM public.cancellation_refund_stops x
                      WHERE x.facility_id=requested AND x.reservation_id=booking)
      AND NOT EXISTS (SELECT FROM public.cancellation_inventory_releases l
                      WHERE l.facility_id=requested AND l.reservation_id=booking);
    IF NOT FOUND THEN RETURN; END IF;
    IF customer_cancellation.claims_match(requested,booking,application,held) IS NOT TRUE THEN RETURN; END IF;
    SELECT count(*) INTO expected FROM public.cancellation_claim_snapshots s
    WHERE s.facility_id=requested AND s.reservation_id=booking AND s.request_id=application AND s.hold_id=held;
    instant := clock_timestamp();
    IF expected NOT BETWEEN 1 AND 256 OR instant<resolved THEN RETURN; END IF;
    PERFORM cancellation_release.write_release(requested,booking,application,held,expected,resolved,instant);
    RETURN QUERY SELECT resolved,instant;
END;
$complete$;
REVOKE ALL ON FUNCTION cancellation_release.complete_after_refund(uuid,uuid,uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION cancellation_release.decided_outcome(requested uuid, booking uuid, application uuid)
RETURNS TABLE (resolved_at timestamptz, released_at timestamptz)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $outcome$
BEGIN
    PERFORM cancellation_release.lock_scope(requested);
    RETURN QUERY
    SELECT d.decided_at,l.released_at
    FROM public.cancellation_release_decisions AS d
    JOIN public.cancellation_decided_releases AS l ON l.facility_id=d.facility_id AND l.reservation_id=d.reservation_id
      AND l.decided_at=d.decided_at
    WHERE d.facility_id=cancellation_release.require_facility(requested) AND d.reservation_id=booking
      AND d.request_id=application;
END;
$outcome$;
REVOKE ALL ON FUNCTION cancellation_release.decided_outcome(uuid,uuid,uuid) FROM PUBLIC;

-- Follows the facility's decision and proves no refund. The accepted
-- cancellation is final, so every seat that its hold still has may go,
-- even if the allocation changed and stopped the automatic release.
CREATE OR REPLACE FUNCTION cancellation_release.complete_by_decision(
    requested uuid, booking uuid, application uuid
)
RETURNS TABLE (resolved_at timestamptz, released_at timestamptz)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $complete$
DECLARE
    customer uuid;
    held uuid;
    decided timestamptz;
    instant timestamptz;
BEGIN
    PERFORM cancellation_release.lock_scope(requested);
    SELECT r.user_id,r.hold_id,d.decided_at INTO customer,held,decided
    FROM public.reservation_cancellations AS r
    JOIN public.cancellation_release_decisions AS d ON d.facility_id=r.facility_id AND d.reservation_id=r.reservation_id
      AND d.request_id=r.request_id AND d.hold_id=r.hold_id
    WHERE r.facility_id=requested AND r.reservation_id=booking AND r.request_id=application;
    IF NOT FOUND THEN RETURN; END IF;
    IF NOT customer_cancellation.lock_booking(requested,booking,customer) THEN RETURN; END IF;

    -- A preceding release may have committed during the lock wait.
    RETURN QUERY SELECT * FROM cancellation_release.decided_outcome(requested,booking,application);
    IF FOUND THEN RETURN; END IF;

    instant := clock_timestamp();
    IF instant<decided THEN RETURN; END IF;
    UPDATE public.inventory_claims AS c SET released_at=instant
    FROM public.inventory_hold_claims AS hc
    WHERE hc.facility_id=cancellation_release.require_facility(requested) AND hc.hold_id=held
      AND c.facility_id=hc.facility_id AND c.id=hc.claim_id AND c.released_at IS NULL;
    INSERT INTO public.cancellation_decided_releases(facility_id,reservation_id,decided_at,released_at)
    VALUES (requested,booking,decided,instant);
    -- An UPDATE trigger can leave the old value while still counting the row as changed.
    IF NOT FOUND OR EXISTS (
        SELECT FROM public.inventory_hold_claims AS hc
        JOIN public.inventory_claims AS c ON c.facility_id=hc.facility_id AND c.id=hc.claim_id
        WHERE hc.facility_id=requested AND hc.hold_id=held AND c.released_at IS NULL
    ) THEN RAISE EXCEPTION 'Incomplete inventory release'; END IF;
    PERFORM cancellation_release.require_facility(requested);
    RETURN QUERY SELECT decided,instant;
END;
$complete$;
REVOKE ALL ON FUNCTION cancellation_release.complete_by_decision(uuid,uuid,uuid) FROM PUBLIC;

-- Finds work for the scheduler and permits nothing. Each completion checks
-- the locked booking again, so a stale or blocked row here releases no seat.
CREATE OR REPLACE FUNCTION cancellation_release.pending(requested uuid, after_booking uuid, page_size integer)
RETURNS TABLE (reservation_id uuid, request_id uuid, path text)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $pending$
BEGIN
    PERFORM cancellation_release.require_facility(requested);
    IF page_size IS NULL OR page_size NOT BETWEEN 1 AND 100 THEN
        RAISE invalid_parameter_value USING MESSAGE='Invalid release page';
    END IF;
    RETURN QUERY
    SELECT r.reservation_id,r.request_id,CASE WHEN d.decided_at IS NOT NULL THEN 'decision'
        WHEN r.refund_minor=0 THEN 'without_refund' ELSE 'after_refund' END
    FROM public.reservation_cancellations AS r
    LEFT JOIN public.cancellation_release_decisions AS d ON d.facility_id=r.facility_id AND d.reservation_id=r.reservation_id
    WHERE r.facility_id=requested AND (after_booking IS NULL OR r.reservation_id>after_booking)
      AND NOT EXISTS (SELECT FROM public.cancellation_inventory_releases AS l
                      WHERE l.facility_id=r.facility_id AND l.reservation_id=r.reservation_id)
      AND NOT EXISTS (SELECT FROM public.cancellation_decided_releases AS l
                      WHERE l.facility_id=r.facility_id AND l.reservation_id=r.reservation_id)
      AND (d.decided_at IS NOT NULL OR r.refund_minor=0 OR (
          EXISTS (SELECT FROM public.cancellation_refund_results AS z
                  WHERE z.facility_id=r.facility_id AND z.reservation_id=r.reservation_id
                    AND z.request_id=r.request_id AND z.result='succeeded')
          AND NOT EXISTS (SELECT FROM public.cancellation_refund_stops AS x
                          WHERE x.facility_id=r.facility_id AND x.reservation_id=r.reservation_id)))
    ORDER BY r.reservation_id LIMIT page_size;
END;
$pending$;
REVOKE ALL ON FUNCTION cancellation_release.pending(uuid,uuid,integer) FROM PUBLIC;
