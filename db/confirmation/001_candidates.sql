-- The invoker here is the non-login owner of the calling function. The
-- login that actually owns the connection is still session_user.
CREATE OR REPLACE FUNCTION checkout_confirmation.require_facility(requested uuid)
RETURNS uuid LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $access$
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' OR NOT EXISTS (
        SELECT FROM public.checkout_confirmation_roles AS binding
        JOIN pg_catalog.pg_roles AS login ON login.oid::bigint=binding.role_oid
            AND login.rolname::text COLLATE "C"=binding.role_name
        WHERE login.rolname=session_user AND binding.enabled AND binding.facility_id=requested
          AND login.rolcanlogin AND NOT (login.rolsuper OR login.rolinherit OR login.rolreplication
              OR login.rolbypassrls OR login.rolcreatedb OR login.rolcreaterole)
          AND NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members AS m
                          WHERE m.member=login.oid OR m.roleid=login.oid)
    ) THEN
        RAISE insufficient_privilege USING MESSAGE='Confirmation scope unavailable';
    END IF;
    RETURN requested;
END;
$access$;
REVOKE ALL ON FUNCTION checkout_confirmation.require_facility(uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION checkout_confirmation.candidates(
    requested uuid, after_reservation uuid, after_event text, page_size integer
)
RETURNS TABLE (
    facility_id uuid, reservation_id uuid, hold_id uuid, quote_id uuid, create_key uuid,
    event_id text, event_type text, session_id text, payment_id text,
    currency text, total_minor bigint, created_at timestamptz, expires_at timestamptz, paid_at timestamptz
)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $candidates$
BEGIN
    -- Fail even on an empty page. Recheck the role inside the query so that
    -- a revocation between the statements cannot return a candidate.
    PERFORM checkout_confirmation.require_facility(requested);
    IF page_size IS NULL OR page_size NOT BETWEEN 1 AND 50
       OR (after_reservation IS NULL) <> (after_event IS NULL)
       OR (after_event IS NOT NULL AND after_event COLLATE "C" !~ '^evt_[a-zA-Z0-9_-]{1,251}$') THEN
        RAISE invalid_parameter_value USING MESSAGE='Invalid confirmation page';
    END IF;

    RETURN QUERY
    SELECT a.facility_id,a.reservation_id,h.id,q.id,a.create_key,
           e.event_id,e.event_type,a.session_id,a.payment_id,
           a.currency,a.total_minor,a.created_at,a.expires_at,a.paid_at
    FROM public.checkout_attempts AS a
    JOIN public.checkout_event_receipts AS e
      ON e.facility_id=a.facility_id AND e.reservation_id=a.reservation_id
         AND e.session_id=a.session_id AND e.payment_id=a.payment_id AND e.paid
    JOIN public.reservation_holds AS l
      ON l.facility_id=a.facility_id AND l.reservation_id=a.reservation_id AND l.user_id=a.user_id
    JOIN public.reservations AS r
      ON r.facility_id=l.facility_id AND r.id=l.reservation_id AND r.user_id=l.user_id
    JOIN public.inventory_holds AS h
      ON h.facility_id=l.facility_id AND h.id=l.hold_id AND h.user_id=l.user_id
    JOIN public.cart_quotes AS q
      ON q.facility_id=h.facility_id AND q.id=h.quote_id AND q.user_id=h.user_id
    WHERE a.facility_id=(SELECT checkout_confirmation.require_facility(requested))
      AND a.reservation_status='pending_payment' AND a.state='paid_on_time'
      AND h.state='pending_payment' AND r.status='pending_payment'
      AND l.reservation_status='pending_payment' AND l.payment_status='not_started'
      AND r.total_minor=a.total_minor AND q.total_minor=a.total_minor
      AND r.currency=a.currency AND q.currency=a.currency AND h.expires_at=a.expires_at
      AND h.created_at<=r.created_at AND r.created_at<=a.created_at
      AND a.created_at<=statement_timestamp()
      AND a.paid_at>=date_trunc('second',a.created_at)
      AND a.paid_at<=statement_timestamp() AND a.paid_at<a.expires_at
      AND NOT EXISTS (SELECT FROM public.checkout_confirmation_history AS c
                      WHERE c.facility_id=a.facility_id AND c.reservation_id=a.reservation_id)
      AND NOT EXISTS (SELECT FROM public.checkout_refund_evidence AS x
                      WHERE x.facility_id=a.facility_id AND x.reservation_id=a.reservation_id)
      AND NOT EXISTS (SELECT FROM public.checkout_refund_history AS y
                      WHERE y.facility_id=a.facility_id AND y.reservation_id=a.reservation_id)
      AND (after_reservation IS NULL OR
           (a.reservation_id,e.event_id COLLATE "C") > (after_reservation,after_event COLLATE "C"))
    ORDER BY a.reservation_id,e.event_id COLLATE "C"
    LIMIT page_size;
END;
$candidates$;
REVOKE ALL ON FUNCTION checkout_confirmation.candidates(uuid,uuid,text,integer) FROM PUBLIC;
