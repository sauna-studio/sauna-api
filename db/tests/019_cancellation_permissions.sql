BEGIN;
SET LOCAL statement_timeout = '5s';

DO $$
DECLARE
    target regclass;
    statement text;
BEGIN
    IF current_user <> 'sauna_app' OR session_user <> current_user THEN
        RAISE EXCEPTION 'Expected the restricted application role';
    END IF;
    FOREACH target IN ARRAY ARRAY[
        'public.reservation_cancellations'::regclass,
        'public.cancellation_claim_snapshots'::regclass,
        'public.cancellation_refund_starts'::regclass,
        'public.cancellation_refund_results'::regclass,
        'public.cancellation_inventory_releases'::regclass
    ] LOOP
        IF has_table_privilege(target,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
           OR has_any_column_privilege(target,'SELECT,INSERT,UPDATE,REFERENCES') THEN
            RAISE EXCEPTION 'Unexpected application privilege on %', target;
        END IF;
        FOREACH statement IN ARRAY ARRAY[
            'SELECT request_id FROM %s',
            'INSERT INTO %s DEFAULT VALUES',
            'UPDATE %s SET request_id=gen_random_uuid()',
            'DELETE FROM %s',
            'TRUNCATE %s'
        ] LOOP
            BEGIN
                EXECUTE format(statement,target);
                RAISE EXCEPTION 'Application could access cancellation history on %', target;
            EXCEPTION WHEN insufficient_privilege THEN NULL;
            END;
        END LOOP;
    END LOOP;
END;
$$;

ROLLBACK;
