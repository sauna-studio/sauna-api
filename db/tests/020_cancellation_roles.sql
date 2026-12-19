BEGIN;
SET LOCAL statement_timeout = '5s';

DO $$
DECLARE
    target regclass;
    statement text;
BEGIN
    FOREACH target IN ARRAY ARRAY['public.cancellation_request_roles'::regclass,
                                   'public.cancellation_refund_roles'::regclass,
                                   'public.cancellation_release_roles'::regclass] LOOP
        IF session_user <> 'sauna_app' OR current_user <> session_user
           OR has_table_privilege(target,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
           OR has_any_column_privilege(target,'SELECT,INSERT,UPDATE,REFERENCES') THEN
            RAISE EXCEPTION 'Unexpected application access to cancellation bindings';
        END IF;
        FOREACH statement IN ARRAY ARRAY[
            'SELECT role_name FROM %s',
            'INSERT INTO %s DEFAULT VALUES',
            'UPDATE %s SET enabled=true',
            'DELETE FROM %s',
            'TRUNCATE %s'
        ] LOOP
            BEGIN
                EXECUTE format(statement,target);
                RAISE EXCEPTION 'Application could change cancellation authority';
            EXCEPTION WHEN insufficient_privilege THEN NULL;
            END;
        END LOOP;
    END LOOP;
END $$;

ROLLBACK;
