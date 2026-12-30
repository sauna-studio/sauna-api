CREATE OR REPLACE FUNCTION cancellation_refund.require_facility(requested uuid)
RETURNS uuid LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $scope$
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' OR NOT EXISTS (
        SELECT FROM public.cancellation_refund_roles AS b
        JOIN pg_catalog.pg_roles AS u ON u.oid::bigint=b.role_oid AND u.rolname::text COLLATE "C"=b.role_name
        WHERE u.rolname=session_user AND b.enabled AND b.facility_id=requested
          AND u.rolcanlogin AND NOT (u.rolsuper OR u.rolinherit OR u.rolcreatedb OR u.rolcreaterole
              OR u.rolreplication OR u.rolbypassrls)
          AND NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members AS m WHERE m.member=u.oid OR m.roleid=u.oid)
    ) THEN
        RAISE insufficient_privilege USING MESSAGE='Refund scope unavailable';
    END IF;
    RETURN requested;
END;
$scope$;
REVOKE ALL ON FUNCTION cancellation_refund.require_facility(uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION cancellation_refund.lock_scope(requested uuid)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $lock$
BEGIN
    PERFORM cancellation_refund.require_facility(requested);
    PERFORM 1 FROM public.cancellation_refund_roles AS b
    JOIN pg_catalog.pg_roles AS u ON u.oid::bigint=b.role_oid AND u.rolname::text COLLATE "C"=b.role_name
    WHERE u.rolname=session_user AND b.enabled AND b.facility_id=requested FOR SHARE OF b;
    IF NOT FOUND THEN
        RAISE insufficient_privilege USING MESSAGE='Refund scope unavailable';
    END IF;
    PERFORM cancellation_refund.require_facility(requested);
END;
$lock$;
REVOKE ALL ON FUNCTION cancellation_refund.lock_scope(uuid) FROM PUBLIC;

-- The start also serializes new refund bindings. The target lock
-- serializes observations even if the reservation is no longer intact.
CREATE OR REPLACE FUNCTION cancellation_refund.lock_start(requested uuid, booking uuid, application uuid)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $lock$
BEGIN
    PERFORM 1 FROM public.cancellation_refund_starts AS s
    WHERE s.facility_id=requested AND s.reservation_id=booking AND s.request_id=application FOR UPDATE;
    PERFORM 1 FROM public.cancellation_refund_targets AS t
    WHERE t.facility_id=requested AND t.reservation_id=booking AND t.request_id=application FOR UPDATE;
    PERFORM cancellation_refund.require_facility(requested);
END;
$lock$;
REVOKE ALL ON FUNCTION cancellation_refund.lock_start(uuid,uuid,uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION cancellation_refund.lock_request(requested uuid, booking uuid, application uuid)
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $request$
DECLARE customer uuid;
BEGIN
    PERFORM cancellation_refund.lock_scope(requested);
    SELECT r.user_id INTO customer FROM public.reservation_cancellations AS r
    WHERE r.facility_id=requested AND r.reservation_id=booking AND r.request_id=application AND r.refund_minor>0;
    IF NOT FOUND THEN RETURN false; END IF;
    IF customer_cancellation.lock_booking(requested,booking,customer) IS NOT TRUE THEN RETURN false; END IF;
    PERFORM cancellation_refund.lock_start(requested,booking,application);
    RETURN true;
END;
$request$;
REVOKE ALL ON FUNCTION cancellation_refund.lock_request(uuid,uuid,uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION cancellation_refund.eligible(
    requested uuid, booking uuid, application uuid, dispatched boolean DEFAULT false
)
RETURNS TABLE (
    accepted_at timestamptz, refund_minor bigint, create_key uuid, session_id text, payment_id text,
    currency text, checkout_created_at timestamptz, expires_at timestamptz, paid_at timestamptz
)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $eligible$
    SELECT r.accepted_at,r.refund_minor,a.create_key,a.session_id,a.payment_id,
           a.currency,a.created_at,a.expires_at,a.paid_at
    FROM public.reservation_cancellations AS r
    JOIN public.checkout_attempts AS a ON a.facility_id=r.facility_id AND a.reservation_id=r.reservation_id
    LEFT JOIN LATERAL customer_cancellation.booking_basis(
        cancellation_refund.require_facility(requested),booking,r.user_id,dispatched
    ) AS b ON b.hold_id=r.hold_id AND b.payment_id=r.payment_id AND b.currency=r.currency
      AND b.total_minor=r.total_minor AND b.booked=r.reservation_created_at AND b.attempted=r.checkout_created_at
      AND b.expires_at=r.hold_expires_at AND b.confirmed=r.confirmed_at AND b.policy_effective_at=r.policy_effective_at
      AND b.customer_rule=r.customer_rule AND b.first_item=r.first_item_id AND b.first_use=r.first_use_at
    WHERE r.facility_id=cancellation_refund.require_facility(requested) AND r.reservation_id=booking AND r.request_id=application
      AND r.refund_minor=r.total_minor AND r.fee_minor=0 AND r.total_minor>0 AND r.accepted_at<r.first_use_at
      -- A decision by the facility refunds everything at any time before the visit.
      AND (r.decided_by IS NOT NULL OR r.customer_rule='before_start' OR (r.customer_rule='at_least_24_hours_before'
           AND r.first_use_at-r.accepted_at>=interval '24 hours'))
      AND ((b.hold_id IS NOT NULL AND customer_cancellation.claims_match(requested,booking,application,r.hold_id))
        -- The facility gave up the seats. The result of a refund that was sent before still has to be
        -- recorded, or nobody would notice that the customer was paid twice.
        OR (dispatched AND EXISTS (SELECT FROM public.cancellation_release_decisions x
                                   WHERE x.facility_id=requested AND x.reservation_id=booking)
            AND a.state='paid_on_time' AND a.payment_id=r.payment_id AND a.currency=r.currency
            AND a.total_minor=r.total_minor AND a.created_at=r.checkout_created_at AND a.expires_at=r.hold_expires_at
            AND customer_cancellation.payment_clear(requested,booking,r.payment_id,true)))
      AND NOT EXISTS (SELECT FROM public.cancellation_refund_stops x WHERE x.facility_id=requested AND x.reservation_id=booking)
      -- Somebody already handled it by hand. A refund that was sent before may still be recorded.
      AND (dispatched OR coalesce((SELECT x.outcome='reopened' FROM public.cancellation_refund_resolutions x
                                   WHERE x.facility_id=requested AND x.reservation_id=booking ORDER BY x.number DESC LIMIT 1),true))
      -- The seats may already belong to somebody else, so taking back a record cannot restart the refund.
      AND (dispatched OR NOT EXISTS (SELECT FROM public.cancellation_release_decisions x
                                     WHERE x.facility_id=requested AND x.reservation_id=booking))
      AND EXISTS (SELECT FROM public.cancellation_refund_dispatches x
                  WHERE x.facility_id=requested AND x.reservation_id=booking)=dispatched
      -- Only a dispatched refund can already have its own pending ID.
      -- The caller must compare the observed ID before recording success.
      AND NOT EXISTS (SELECT FROM public.refund_bindings x
                      WHERE x.facility_id=requested AND x.reservation_id=booking
                        AND (NOT dispatched OR x.request_id IS DISTINCT FROM application
                             OR x.payment_id<>a.payment_id OR x.paid_at<>a.paid_at OR x.expires_at<>a.expires_at))
      AND NOT EXISTS (SELECT FROM public.cancellation_refund_results x WHERE x.facility_id=requested AND x.reservation_id=booking)
      AND NOT EXISTS (SELECT FROM public.cancellation_inventory_releases x WHERE x.facility_id=requested AND x.reservation_id=booking);
$eligible$;
REVOKE ALL ON FUNCTION cancellation_refund.eligible(uuid,uuid,uuid,boolean) FROM PUBLIC;

-- Only the issuing transaction can create a new target. A dispatch
-- found on a later read is for reconciliation, never a new permit.
CREATE OR REPLACE FUNCTION cancellation_refund.prepare(requested uuid, booking uuid, application uuid)
RETURNS TABLE (
    refund_key uuid, started_us bigint, create_key uuid, session_id text, payment_id text, currency text,
    refund_minor bigint, checkout_us bigint, expires_us bigint, paid_us bigint, charge_digest bytea, stopped boolean
)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $prepare$
DECLARE
    basis record;
    new_key uuid;
    instant timestamptz;
BEGIN
    IF NOT cancellation_refund.lock_request(requested,booking,application) THEN RETURN; END IF;
    IF NOT EXISTS (SELECT FROM public.cancellation_refund_starts AS s
                   WHERE s.facility_id=requested AND s.reservation_id=booking) THEN
        SELECT * INTO basis FROM cancellation_refund.eligible(requested,booking,application);
        IF NOT FOUND THEN RETURN; END IF;
        instant := clock_timestamp();
        IF instant<basis.accepted_at THEN RETURN; END IF;
        new_key := gen_random_uuid();
        INSERT INTO public.cancellation_refund_starts(
            facility_id,reservation_id,request_id,refund_minor,accepted_at,refund_key,started_at
        ) VALUES (requested,booking,application,basis.refund_minor,basis.accepted_at,new_key,instant)
        ON CONFLICT DO NOTHING;
        IF NOT FOUND THEN RETURN; END IF;
        INSERT INTO public.cancellation_refund_targets(
            facility_id,reservation_id,request_id,refund_key,started_at,create_key,session_id,payment_id,
            currency,refund_minor,checkout_created_at,expires_at,paid_at
        ) VALUES (requested,booking,application,new_key,instant,basis.create_key,basis.session_id,basis.payment_id,
                  basis.currency,basis.refund_minor,basis.checkout_created_at,basis.expires_at,basis.paid_at);
        IF NOT FOUND THEN RAISE EXCEPTION 'Missing refund target'; END IF;
    END IF;
    PERFORM cancellation_refund.require_facility(requested);
    RETURN QUERY
    SELECT t.refund_key,(extract(epoch FROM t.started_at)*1000000)::bigint,t.create_key,t.session_id,t.payment_id,
           t.currency,t.refund_minor,(extract(epoch FROM t.checkout_created_at)*1000000)::bigint,
           (extract(epoch FROM t.expires_at)*1000000)::bigint,(extract(epoch FROM t.paid_at)*1000000)::bigint,
           d.charge_digest,NOT EXISTS (SELECT FROM cancellation_refund.eligible(
               requested,booking,application,d.charge_digest IS NOT NULL
           ))
    FROM public.cancellation_refund_targets AS t
    LEFT JOIN public.cancellation_refund_dispatches AS d USING (facility_id,reservation_id)
    WHERE t.facility_id=requested AND t.reservation_id=booking AND t.request_id=application;
END;
$prepare$;
REVOKE ALL ON FUNCTION cancellation_refund.prepare(uuid,uuid,uuid) FROM PUBLIC;

-- Stop independently of any changed seats or policy. Losing that
-- observation would let a later stale lookup permit another refund.
CREATE OR REPLACE FUNCTION cancellation_refund.stop(
    requested uuid, booking uuid, application uuid, expected_key uuid, expected_payment text, observation text
)
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $stop$
DECLARE started timestamptz;
BEGIN
    PERFORM cancellation_refund.lock_scope(requested);
    IF observation IS NULL OR observation NOT IN ('other_refund','dispute','conflict','failed') THEN
        RETURN false;
    END IF;
    PERFORM cancellation_refund.lock_start(requested,booking,application);
    SELECT t.started_at INTO started FROM public.cancellation_refund_targets AS t
    WHERE t.facility_id=requested AND t.reservation_id=booking AND t.request_id=application
      AND t.refund_key=expected_key AND t.payment_id COLLATE "C"=expected_payment;
    IF NOT FOUND THEN RETURN false; END IF;
    INSERT INTO public.cancellation_refund_stops(
        facility_id,reservation_id,request_id,refund_key,started_at,reason
    ) VALUES (requested,booking,application,expected_key,started,observation) ON CONFLICT DO NOTHING;
    PERFORM cancellation_refund.require_facility(requested);
    RETURN EXISTS (SELECT FROM public.cancellation_refund_stops AS s
                   WHERE s.facility_id=requested AND s.reservation_id=booking AND s.reason=observation);
END;
$stop$;
REVOKE ALL ON FUNCTION cancellation_refund.stop(uuid,uuid,uuid,uuid,text,text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION cancellation_refund.authorize_once(
    requested uuid, booking uuid, application uuid, expected_key uuid, started_us bigint,
    expected_create uuid, expected_session text, expected_payment text, expected_currency text,
    expected_refund bigint, checkout_us bigint, expires_us bigint, paid_us bigint, digest bytea
)
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $authorize$
DECLARE
    started timestamptz;
    instant timestamptz;
BEGIN
    IF NOT cancellation_refund.lock_request(requested,booking,application) THEN RETURN false; END IF;
    IF octet_length(digest) IS DISTINCT FROM 32 THEN RETURN false; END IF;
    SELECT t.started_at INTO started
    FROM public.cancellation_refund_targets AS t
    JOIN cancellation_refund.eligible(requested,booking,application) AS e
      ON e.refund_minor=t.refund_minor AND e.create_key=t.create_key AND e.payment_id=t.payment_id
      AND e.session_id=t.session_id AND e.currency=t.currency AND e.checkout_created_at=t.checkout_created_at
      AND e.expires_at=t.expires_at AND e.paid_at=t.paid_at
    WHERE t.facility_id=requested AND t.reservation_id=booking AND t.request_id=application
      AND t.refund_key=expected_key AND t.create_key=expected_create
      AND t.session_id COLLATE "C"=expected_session AND t.payment_id COLLATE "C"=expected_payment
      AND t.currency COLLATE "C"=expected_currency AND t.refund_minor=expected_refund
      AND extract(epoch FROM t.started_at)*1000000=started_us
      AND extract(epoch FROM t.checkout_created_at)*1000000=checkout_us
      AND extract(epoch FROM t.expires_at)*1000000=expires_us
      AND extract(epoch FROM t.paid_at)*1000000=paid_us;
    IF NOT FOUND THEN RETURN false; END IF;

    INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind,charge_digest)
    VALUES (requested,booking,'charge',digest) ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
        IF NOT cancellation_refund.stop(requested,booking,application,expected_key,expected_payment,'conflict') THEN
            RAISE EXCEPTION 'Missing refund stop';
        END IF;
        RETURN false;
    END IF;
    PERFORM cancellation_refund.require_facility(requested);
    instant := clock_timestamp();
    IF instant<started THEN RAISE EXCEPTION 'Invalid dispatch time'; END IF;
    INSERT INTO public.cancellation_refund_dispatches(
        facility_id,reservation_id,request_id,refund_key,started_at,charge_digest,authorized_at
    ) VALUES (requested,booking,application,expected_key,started,digest,instant);
    IF NOT FOUND THEN RAISE EXCEPTION 'Missing refund authorization'; END IF;
    PERFORM cancellation_refund.require_facility(requested);
    RETURN true;
END;
$authorize$;
REVOKE ALL ON FUNCTION cancellation_refund.authorize_once(
    uuid,uuid,uuid,uuid,bigint,uuid,text,text,text,bigint,bigint,bigint,bigint,bytea
) FROM PUBLIC;

-- Finds work for the scheduler and permits nothing. A listed refund may
-- already have its only permit. The caller then looks it up and never sends.
CREATE OR REPLACE FUNCTION cancellation_refund.pending(requested uuid, after_booking uuid, page_size integer)
RETURNS TABLE (reservation_id uuid, request_id uuid)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $pending$
BEGIN
    PERFORM cancellation_refund.require_facility(requested);
    IF page_size IS NULL OR page_size NOT BETWEEN 1 AND 100 THEN
        RAISE invalid_parameter_value USING MESSAGE='Invalid refund page';
    END IF;
    RETURN QUERY
    SELECT r.reservation_id,r.request_id
    FROM public.reservation_cancellations AS r
    WHERE r.facility_id=requested AND (after_booking IS NULL OR r.reservation_id>after_booking) AND r.refund_minor>0
      AND NOT EXISTS (SELECT FROM public.cancellation_refund_results AS z
                      WHERE z.facility_id=r.facility_id AND z.reservation_id=r.reservation_id)
      AND NOT EXISTS (SELECT FROM public.cancellation_refund_stops AS x
                      WHERE x.facility_id=r.facility_id AND x.reservation_id=r.reservation_id)
      -- Handled by hand before any permit. After a permit the result still has to be looked up.
      AND (EXISTS (SELECT FROM public.cancellation_refund_dispatches AS d
                   WHERE d.facility_id=r.facility_id AND d.reservation_id=r.reservation_id)
        OR (coalesce((SELECT l.outcome='reopened' FROM public.cancellation_refund_resolutions AS l
                      WHERE l.facility_id=r.facility_id AND l.reservation_id=r.reservation_id ORDER BY l.number DESC LIMIT 1),true)
            AND NOT EXISTS (SELECT FROM public.cancellation_release_decisions AS d
                            WHERE d.facility_id=r.facility_id AND d.reservation_id=r.reservation_id)))
    ORDER BY r.reservation_id LIMIT page_size;
END;
$pending$;
REVOKE ALL ON FUNCTION cancellation_refund.pending(uuid,uuid,integer) FROM PUBLIC;
