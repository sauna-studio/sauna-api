-- Run only after the first version and before the two referencing FKs.
-- Pause both writers through the second version. Use the schema owner.
BEGIN ISOLATION LEVEL READ COMMITTED;
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';
SET LOCAL row_security = off;
DO $transfer$
DECLARE
    sources bigint;
BEGIN
    IF current_setting('sauna.refund_binding_target', true) IS DISTINCT FROM current_database()
       OR current_setting('transaction_isolation')<>'read committed'
       OR current_user<>session_user OR current_user<>'sauna_admin'
       OR EXISTS (SELECT FROM pg_roles WHERE rolname=current_user
                  AND (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls))
       OR (SELECT count(*) FROM pg_class
           WHERE oid IN ('public.checkout_attempts'::regclass,'public.cancellation_refund_starts'::regclass,
                         'public.cancellation_refund_results'::regclass,'public.refund_bindings'::regclass)
             AND relowner=current_user::regrole AND relkind='r' AND NOT relrowsecurity)<>4 THEN
        RAISE SQLSTATE 'P0200' USING MESSAGE='Unexpected refund transfer target';
    END IF;

    LOCK TABLE public.atlas_schema_revisions,public.checkout_attempts,public.cancellation_refund_starts,
               public.cancellation_refund_results,public.refund_bindings IN SHARE ROW EXCLUSIVE MODE;
    IF (SELECT max(version) FROM public.atlas_schema_revisions) IS DISTINCT FROM '20261219150504'
       OR EXISTS (SELECT FROM public.atlas_schema_revisions WHERE applied IS DISTINCT FROM total)
       OR EXISTS (SELECT FROM pg_constraint WHERE confrelid='public.refund_bindings'::regclass AND contype='f') THEN
        RAISE SQLSTATE 'P0200' USING MESSAGE='Unexpected refund transfer version';
    END IF;

    SELECT (SELECT count(*) FROM public.checkout_attempts WHERE refund_id IS NOT NULL)
         + (SELECT count(*) FROM public.cancellation_refund_results WHERE refund_id IS NOT NULL)
    INTO sources;
    CREATE TEMP TABLE expected_refunds ON COMMIT DROP AS
        SELECT a.refund_id,a.facility_id,a.reservation_id,a.payment_id,a.paid_at,a.expires_at,
               a.refund_id AS late_refund_id,NULL::uuid AS request_id
        FROM public.checkout_attempts a WHERE a.refund_id IS NOT NULL
        UNION ALL
        SELECT d.refund_id,d.facility_id,d.reservation_id,a.payment_id,a.paid_at,a.expires_at,NULL::text,d.request_id
        FROM public.cancellation_refund_results d
        JOIN public.checkout_attempts a USING (facility_id,reservation_id)
        WHERE d.refund_id IS NOT NULL AND d.result='succeeded';

    IF sources<>(SELECT count(*) FROM pg_temp.expected_refunds)
       OR EXISTS (SELECT FROM pg_temp.expected_refunds GROUP BY refund_id HAVING count(*)>1)
       OR EXISTS (SELECT FROM pg_temp.expected_refunds GROUP BY facility_id,reservation_id HAVING count(*)>1)
       OR EXISTS (TABLE public.refund_bindings EXCEPT ALL TABLE pg_temp.expected_refunds) THEN
        RAISE SQLSTATE 'P0200' USING MESSAGE='Inconsistent existing refund records';
    END IF;

    INSERT INTO public.refund_bindings
        (refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,late_refund_id,request_id)
    TABLE pg_temp.expected_refunds EXCEPT ALL TABLE public.refund_bindings;

    IF sources<>(SELECT count(*) FROM public.refund_bindings)
       OR EXISTS (TABLE pg_temp.expected_refunds EXCEPT ALL TABLE public.refund_bindings)
       OR EXISTS (TABLE public.refund_bindings EXCEPT ALL TABLE pg_temp.expected_refunds) THEN
        RAISE SQLSTATE 'P0200' USING MESSAGE='Incomplete refund transfer';
    END IF;
EXCEPTION WHEN integrity_constraint_violation THEN
    RAISE SQLSTATE 'P0200' USING MESSAGE='Invalid refund association';
END;
$transfer$;
COMMIT;
