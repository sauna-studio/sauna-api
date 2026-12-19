-- Use psql -X --single-transaction -v ON_ERROR_STOP=1 in a fresh owner
-- session. A missing variable or autocommit must never reuse a prior target.
CREATE TEMP TABLE sauna_mvp_policy_input ON COMMIT DROP AS
    SELECT :'policy_database'::pg_catalog.text AS db_name, :'policy_facility'::pg_catalog.text AS facility;

DO $publish$
DECLARE
    target_database text;
    selected text;
    site uuid;
    previous record;
    instant timestamptz;
BEGIN
    SET LOCAL search_path = pg_catalog, pg_temp;
    SET LOCAL lock_timeout = '5s';
    SET LOCAL row_security = off;
    SELECT db_name,facility INTO STRICT target_database,selected FROM pg_temp.sauna_mvp_policy_input;
    IF current_setting('transaction_isolation')<>'read committed'
       OR selected IS NULL OR selected !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        RAISE SQLSTATE 'P0205' USING MESSAGE='Unexpected policy publication target';
    END IF;
    site := selected::uuid;
    FOR pass IN 1..2 LOOP
        IF target_database IS DISTINCT FROM current_database()
           OR current_user<>session_user OR current_user<>'sauna_admin'
           OR NOT EXISTS (SELECT FROM pg_roles WHERE rolname=current_user AND rolcanlogin
                          AND NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls))
           OR EXISTS (SELECT FROM pg_auth_members
                      WHERE member=current_user::regrole OR roleid=current_user::regrole)
           OR NOT EXISTS (SELECT FROM pg_database WHERE datname=current_database() AND datdba=current_user::regrole)
           OR (SELECT count(*) FROM pg_class
               WHERE oid IN ('public.facilities'::regclass,'public.reservations'::regclass,
                             'public.facility_cancellation_policies'::regclass,'public.reservation_cancellation_terms'::regclass)
                 AND relowner=current_user::regrole AND relkind='r' AND NOT relrowsecurity)<>4 THEN
            RAISE SQLSTATE 'P0205' USING MESSAGE='Unexpected policy owner';
        END IF;
        EXIT WHEN pass=2;
        PERFORM 1 FROM public.facilities WHERE id=site FOR UPDATE;
        IF NOT FOUND THEN RAISE SQLSTATE 'P0205' USING MESSAGE='Unknown policy facility'; END IF;
    END LOOP;

    -- The facility lock may have waited for a reservation or another
    -- publication. A transaction timestamp would precede that commit.
    SELECT effective_at,customer_rule,closure_rule INTO previous
    FROM public.facility_cancellation_policies WHERE facility_id=site ORDER BY effective_at DESC LIMIT 1;
    instant := clock_timestamp();
    IF FOUND THEN
        IF previous.effective_at>instant THEN
            RAISE SQLSTATE 'P0205' USING MESSAGE='Future cancellation policy';
        END IF;
        IF previous.customer_rule='at_least_24_hours_before' AND previous.closure_rule='manual_review' THEN
            RETURN;
        END IF;
        IF previous.effective_at=instant THEN
            RAISE SQLSTATE 'P0205' USING MESSAGE='Ambiguous policy time';
        END IF;
        IF EXISTS (SELECT FROM public.facility_cancellation_policies
                   WHERE facility_id=site AND customer_rule='at_least_24_hours_before' AND closure_rule='manual_review') THEN
            RAISE SQLSTATE 'P0205' USING MESSAGE='Superseded MVP policy';
        END IF;
    END IF;
    INSERT INTO public.facility_cancellation_policies(facility_id,effective_at,customer_rule,closure_rule)
        VALUES (site,instant,'at_least_24_hours_before','manual_review');
    IF NOT FOUND OR NOT EXISTS (SELECT FROM public.facility_cancellation_policies
           WHERE facility_id=site AND effective_at=instant
             AND customer_rule='at_least_24_hours_before' AND closure_rule='manual_review') THEN
        RAISE SQLSTATE 'P0205' USING MESSAGE='Missing published policy';
    END IF;
    -- Equality also changes which version would be chosen when
    -- rechecking an existing booking. Roll back the entire statement.
    IF EXISTS (SELECT FROM public.reservations WHERE facility_id=site AND created_at>=instant) THEN
        RAISE SQLSTATE 'P0205' USING MESSAGE='Policy overlaps an existing reservation';
    END IF;
END;
$publish$ LANGUAGE plpgsql;
