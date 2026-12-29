CREATE OR REPLACE FUNCTION customer_cancellation.require_facility(requested uuid)
RETURNS uuid LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $scope$
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' OR NOT EXISTS (
        SELECT FROM public.cancellation_request_roles AS b
        JOIN pg_catalog.pg_roles AS u ON u.oid::bigint=b.role_oid AND u.rolname::text COLLATE "C"=b.role_name
        WHERE u.rolname=session_user AND b.enabled AND b.facility_id=requested
          AND u.rolcanlogin AND NOT (u.rolsuper OR u.rolinherit OR u.rolcreatedb OR u.rolcreaterole
              OR u.rolreplication OR u.rolbypassrls)
          AND NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members AS m WHERE m.member=u.oid OR m.roleid=u.oid)
    ) THEN
        RAISE insufficient_privilege USING MESSAGE='Cancellation scope unavailable';
    END IF;
    RETURN requested;
END;
$scope$;
REVOKE ALL ON FUNCTION customer_cancellation.require_facility(uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION customer_cancellation.lock_scope(requested uuid)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $lock$
BEGIN
    PERFORM customer_cancellation.require_facility(requested);
    PERFORM 1 FROM public.cancellation_request_roles AS b
    JOIN pg_catalog.pg_roles AS u ON u.oid::bigint=b.role_oid AND u.rolname::text COLLATE "C"=b.role_name
    WHERE u.rolname=session_user AND b.enabled AND b.facility_id=requested FOR SHARE OF b;
    IF NOT FOUND THEN
        RAISE insufficient_privilege USING MESSAGE='Cancellation scope unavailable';
    END IF;
    PERFORM customer_cancellation.require_facility(requested);
END;
$lock$;
REVOKE ALL ON FUNCTION customer_cancellation.lock_scope(uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION customer_cancellation.owns_booking(
    requested uuid, booking uuid, customer uuid, proof bytea, instant timestamptz
)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $owner$
    SELECT EXISTS (
        SELECT FROM public.reservations AS r
        JOIN public.auth_sessions AS s ON s.user_id=r.user_id
        JOIN public.passkey_credentials AS c ON c.user_id=s.user_id AND c.id=s.credential_id
        WHERE r.facility_id=customer_cancellation.require_facility(requested)
          AND r.id=booking AND r.user_id=customer AND octet_length(proof)=32 AND s.token_hash=proof
          AND s.origin COLLATE "C"='http://localhost:5173'
          AND s.created_at<=instant AND instant<s.expires_at AND s.revoked_at IS NULL
          AND c.created_at<=instant AND c.revoked_at IS NULL
    );
$owner$;
REVOKE ALL ON FUNCTION customer_cancellation.owns_booking(uuid,uuid,uuid,bytea,timestamptz) FROM PUBLIC;

CREATE OR REPLACE FUNCTION customer_cancellation.lock_customer(customer uuid, proof bytea)
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $session$
BEGIN
    PERFORM 1 FROM public.auth_sessions AS s
    JOIN public.passkey_credentials AS c ON c.user_id=s.user_id AND c.id=s.credential_id
    WHERE s.user_id=customer AND s.token_hash=proof AND s.origin COLLATE "C"='http://localhost:5173'
      AND s.revoked_at IS NULL AND c.revoked_at IS NULL FOR SHARE OF s,c;
    RETURN FOUND;
END;
$session$;
REVOKE ALL ON FUNCTION customer_cancellation.lock_customer(uuid,bytea) FROM PUBLIC;

-- A receipt reports acceptance only. An old receipt cannot promise that
-- a refund has settled or that inventory is available for resale.
CREATE OR REPLACE FUNCTION customer_cancellation.outcome(
    requested uuid, booking uuid, application uuid, customer uuid, proof bytea
)
RETURNS TABLE (currency text, fee_minor bigint, refund_minor bigint, accepted_at timestamptz)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $receipt$
BEGIN
    PERFORM customer_cancellation.lock_scope(requested);
    -- An unrelated receipt lookup must not hold up logout or key revocation.
    IF NOT EXISTS (SELECT FROM public.reservation_cancellations AS r
                   WHERE r.facility_id=requested AND r.reservation_id=booking AND r.request_id=application
                     AND r.user_id=customer AND r.decided_by IS NULL)
       OR NOT customer_cancellation.owns_booking(requested,booking,customer,proof,clock_timestamp()) THEN RETURN; END IF;
    IF NOT customer_cancellation.lock_customer(customer,proof) THEN RETURN; END IF;
    RETURN QUERY
    SELECT r.currency,r.fee_minor,r.refund_minor,r.accepted_at
    FROM public.reservation_cancellations AS r
    WHERE r.facility_id=customer_cancellation.require_facility(requested)
      AND r.reservation_id=booking AND r.request_id=application AND r.user_id=customer AND r.decided_by IS NULL
      AND customer_cancellation.owns_booking(requested,booking,customer,proof,clock_timestamp());
END;
$receipt$;
REVOKE ALL ON FUNCTION customer_cancellation.outcome(uuid,uuid,uuid,uuid,bytea) FROM PUBLIC;
