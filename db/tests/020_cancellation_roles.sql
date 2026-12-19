BEGIN;
SET LOCAL statement_timeout = '5s';

DO $$
DECLARE
    target regclass := 'public.cancellation_request_roles';
    statement text;
BEGIN
    IF session_user <> 'sauna_app' OR current_user <> session_user
       OR has_table_privilege(target,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
       OR has_any_column_privilege(target,'SELECT,INSERT,UPDATE,REFERENCES') THEN
        RAISE EXCEPTION 'Unexpected application access to cancellation bindings';
    END IF;
    FOREACH statement IN ARRAY ARRAY[
        'SELECT role_name FROM public.cancellation_request_roles',
        'INSERT INTO public.cancellation_request_roles DEFAULT VALUES',
        'UPDATE public.cancellation_request_roles SET enabled=true',
        'DELETE FROM public.cancellation_request_roles',
        'TRUNCATE public.cancellation_request_roles'
    ] LOOP
        BEGIN
            EXECUTE statement;
            RAISE EXCEPTION 'Application could change cancellation authority';
        EXCEPTION WHEN insufficient_privilege THEN NULL;
        END;
    END LOOP;
END $$;

ROLLBACK;
