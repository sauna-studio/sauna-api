BEGIN;
SET LOCAL statement_timeout = '5s';

DO $$
DECLARE
    target regclass := 'public.checkout_confirmation_history';
    statement text;
BEGIN
    IF current_user <> 'sauna_app' OR session_user <> current_user
       OR has_table_privilege(target,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
       OR has_any_column_privilege(target,'SELECT,INSERT,UPDATE,REFERENCES')
       OR has_column_privilege('public.reservation_holds','payment_status','UPDATE')
       OR pg_has_role('sauna_confirmation_test','MEMBER') THEN
        RAISE EXCEPTION 'Unexpected payment authority for the application';
    END IF;
    FOREACH statement IN ARRAY ARRAY[
        'SELECT 1 FROM public.checkout_confirmation_history',
        'INSERT INTO public.checkout_confirmation_history DEFAULT VALUES',
        'UPDATE public.checkout_confirmation_history SET recorded_at=now()',
        'DELETE FROM public.checkout_confirmation_history',
        'TRUNCATE public.checkout_confirmation_history',
        'UPDATE public.reservation_holds SET payment_status=''paid''',
        'SET ROLE sauna_confirmation_test'
    ] LOOP
        BEGIN
            EXECUTE statement;
            RAISE EXCEPTION 'Unauthorized payment operation succeeded';
        EXCEPTION WHEN insufficient_privilege THEN NULL;
        END;
    END LOOP;
END $$;

ROLLBACK;
