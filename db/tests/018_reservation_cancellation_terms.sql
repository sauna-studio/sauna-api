BEGIN;
SET LOCAL statement_timeout = '5s';

DO $$
DECLARE
    policies regclass := 'public.facility_cancellation_policies';
    terms regclass := 'public.reservation_cancellation_terms';
    operation text;
BEGIN
    IF session_user <> 'sauna_app' OR current_user <> session_user
       OR NOT has_table_privilege(policies,'SELECT') OR NOT has_table_privilege(terms,'SELECT')
       OR has_table_privilege(policies,'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
       OR has_any_column_privilege(policies,'INSERT,UPDATE,REFERENCES')
       OR has_table_privilege(terms,'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
       OR has_any_column_privilege(terms,'UPDATE,REFERENCES')
       OR EXISTS (
            SELECT FROM pg_attribute WHERE attrelid=terms AND attnum>0 AND NOT attisdropped
            AND has_column_privilege(terms,attnum,'INSERT') IS DISTINCT FROM
                (attname IN ('facility_id','reservation_id','user_id','policy_effective_at','customer_rule','closure_rule'))
       ) OR EXISTS (
            SELECT FROM pg_attribute WHERE attrelid='public.reservations'::regclass AND attnum>0 AND NOT attisdropped
            AND has_column_privilege(attrelid,attnum,'UPDATE') IS DISTINCT FROM
                (attname IN ('user_id','status','currency','total_minor'))
       ) THEN RAISE EXCEPTION 'Unexpected booking or cancellation grants';
    END IF;
    FOREACH operation IN ARRAY ARRAY[
        'INSERT INTO public.facility_cancellation_policies DEFAULT VALUES',
        'UPDATE public.facility_cancellation_policies SET customer_rule=''manual_review''',
        'DELETE FROM public.facility_cancellation_policies',
        'INSERT INTO public.reservation_cancellation_terms(reservation_created_at) VALUES (statement_timestamp())',
        'UPDATE public.reservation_cancellation_terms SET customer_rule=NULL',
        'DELETE FROM public.reservation_cancellation_terms',
        'TRUNCATE public.reservation_cancellation_terms',
        'UPDATE public.reservations SET created_at=statement_timestamp()',
        'UPDATE public.reservations SET facility_id=gen_random_uuid()',
        'UPDATE public.reservations SET id=gen_random_uuid()'
    ] LOOP
        BEGIN
            EXECUTE operation;
            RAISE EXCEPTION 'Unexpected cancellation privilege';
        EXCEPTION WHEN insufficient_privilege THEN NULL;
        END;
    END LOOP;
END $$;

DO $$
DECLARE
    site uuid := '01800000-0000-4000-8000-000000000001';
    other_site uuid := gen_random_uuid();
    customer uuid := gen_random_uuid();
    stranger uuid := gen_random_uuid();
    booking uuid := gen_random_uuid();
    legacy uuid := gen_random_uuid();
    candidate record;
    constraint_hit text;
    effective timestamptz := '2020-01-01T00:00:00Z';
BEGIN
    INSERT INTO public.users (id) VALUES (customer),(stranger);
    INSERT INTO public.facilities (id,name,time_zone) VALUES (other_site,'Synthetic without rules','Asia/Tokyo');
    INSERT INTO public.reservations (facility_id,id,user_id,status,currency,total_minor,created_at) VALUES
        (site,booking,customer,'pending_payment','JPY',3200,statement_timestamp()),
        (other_site,booking,customer,'pending_payment','JPY',3200,statement_timestamp()),
        (site,legacy,customer,'pending_payment','JPY',3200,statement_timestamp()-interval '1 second');

    FOR candidate IN SELECT * FROM (VALUES
        (site,legacy,customer,effective,'before_start','manual_review','23503','cancellation_booking_fk'),
        (site,booking,stranger,effective,'before_start','manual_review','23503','cancellation_booking_fk'),
        (other_site,booking,customer,effective,'before_start','manual_review','23503','cancellation_policy_fk'),
        (site,booking,customer,effective,'manual_review','manual_review','23503','cancellation_policy_fk'),
        (site,booking,customer,effective,'before_start','full_refund','23503','cancellation_policy_fk'),
        (site,booking,customer,'2099-01-01T00:00:00Z','manual_review','full_refund','23514','cancellation_terms_valid'),
        (site,booking,customer,NULL,'before_start','manual_review','23514','cancellation_terms_valid'),
        (site,booking,customer,effective,NULL,'manual_review','23514','cancellation_terms_valid'),
        (site,booking,customer,effective,'before_start',NULL,'23514','cancellation_terms_valid'),
        (site,booking,customer,effective,NULL,NULL,'23514','cancellation_terms_valid')
    ) AS cases(facility,id,owner_id,starts,customer_rule,closure_rule,expected_state,expected_constraint) LOOP
        BEGIN
            INSERT INTO public.reservation_cancellation_terms
                (facility_id,reservation_id,user_id,policy_effective_at,customer_rule,closure_rule)
            VALUES (candidate.facility,candidate.id,candidate.owner_id,candidate.starts,
                    candidate.customer_rule,candidate.closure_rule);
            RAISE EXCEPTION 'Invalid terms accepted';
        EXCEPTION WHEN foreign_key_violation OR check_violation THEN
            GET STACKED DIAGNOSTICS constraint_hit = CONSTRAINT_NAME;
            IF SQLSTATE <> candidate.expected_state OR constraint_hit <> candidate.expected_constraint THEN RAISE; END IF;
        END;
    END LOOP;

    INSERT INTO public.reservation_cancellation_terms
        (facility_id,reservation_id,user_id,policy_effective_at,customer_rule,closure_rule) VALUES
        (site,booking,customer,effective,'before_start','manual_review'),
        (other_site,booking,customer,NULL,NULL,NULL);
    BEGIN
        INSERT INTO public.reservation_cancellation_terms(facility_id,reservation_id,user_id) VALUES (site,booking,customer);
        RAISE EXCEPTION 'Repeated terms accepted';
    EXCEPTION WHEN unique_violation THEN
        GET STACKED DIAGNOSTICS constraint_hit = CONSTRAINT_NAME;
        IF constraint_hit <> 'reservation_cancellation_terms_pkey' THEN RAISE; END IF;
    END;
    UPDATE public.reservations SET status='cancelled' WHERE facility_id=site AND id=booking;
    BEGIN
        UPDATE public.reservations SET user_id=stranger WHERE facility_id=site AND id=booking;
        RAISE EXCEPTION 'Reassigned reservation with saved terms';
    EXCEPTION WHEN foreign_key_violation THEN
        GET STACKED DIAGNOSTICS constraint_hit = CONSTRAINT_NAME;
        IF constraint_hit <> 'cancellation_booking_fk' THEN RAISE; END IF;
    END;
    BEGIN
        DELETE FROM public.reservations WHERE facility_id=site AND id=booking;
        RAISE EXCEPTION 'Removed reservation with saved terms';
    EXCEPTION WHEN foreign_key_violation THEN
        GET STACKED DIAGNOSTICS constraint_hit = CONSTRAINT_NAME;
        IF constraint_hit <> 'cancellation_booking_fk' THEN RAISE; END IF;
    END;
END $$;
ROLLBACK;
