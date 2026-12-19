BEGIN;
SET LOCAL statement_timeout = '5s';

DO $$
DECLARE
    target regclass := 'public.checkout_confirmation_history';
    statement text;
BEGIN
    IF current_user <> 'sauna_confirmation_test' OR session_user <> current_user
       OR current_database() <> 'sauna_atlas_replay'
       OR inet_client_addr() IS NOT NULL
       OR EXISTS (SELECT FROM pg_roles WHERE rolname=current_user AND
                  (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls OR rolinherit))
       OR EXISTS (SELECT FROM pg_auth_members WHERE member=current_user::regrole OR roleid=current_user::regrole)
       OR has_schema_privilege('public','CREATE')
       OR has_table_privilege(target,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
       OR has_any_column_privilege(target,'SELECT,UPDATE,REFERENCES')
       OR EXISTS (
            SELECT FROM pg_attribute WHERE attrelid=target AND attnum>0 AND NOT attisdropped
            AND has_column_privilege(target,attnum,'INSERT') IS DISTINCT FROM
                (attname IN ('facility_id','reservation_id','kind','event_id','session_id','payment_id','currency',
                             'total_minor','created_at','expires_at','paid_at','reservation_status'))
       ) THEN RAISE EXCEPTION 'Restricted history fixture role required';
    END IF;
    FOREACH statement IN ARRAY ARRAY[
        'SET ROLE sauna_app',
        'SET ROLE sauna_admin',
        'SELECT * FROM public.checkout_confirmation_history',
        'INSERT INTO public.checkout_confirmation_history (paid) VALUES (true)',
        'INSERT INTO public.checkout_confirmation_history (recorded_at) VALUES (now())',
        'UPDATE public.checkout_confirmation_history SET kind=''confirmed''',
        'DELETE FROM public.checkout_confirmation_history',
        'TRUNCATE public.checkout_confirmation_history'
    ] LOOP
        BEGIN
            EXECUTE statement;
            RAISE EXCEPTION 'Unauthorized history operation succeeded';
        EXCEPTION WHEN insufficient_privilege THEN NULL;
        END;
    END LOOP;
END $$;

CREATE FUNCTION pg_temp.append_history(entry public.checkout_confirmation_history, expected text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    INSERT INTO public.checkout_confirmation_history
        (facility_id,reservation_id,kind,event_id,session_id,payment_id,currency,total_minor,
         created_at,expires_at,paid_at,reservation_status)
    VALUES (entry.facility_id,entry.reservation_id,entry.kind,entry.event_id,entry.session_id,entry.payment_id,
            entry.currency,entry.total_minor,entry.created_at,entry.expires_at,entry.paid_at,entry.reservation_status);
    IF expected IS NOT NULL THEN RAISE EXCEPTION 'Expected violation of %', expected; END IF;
EXCEPTION WHEN check_violation OR foreign_key_violation OR unique_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF expected IS NULL OR actual IS DISTINCT FROM expected THEN RAISE; END IF;
END $$;

DO $$
DECLARE
    site uuid;
    pending uuid := gen_random_uuid();
    confirmed uuid := gen_random_uuid();
    booking uuid := gen_random_uuid();
    customer uuid := gen_random_uuid();
    started timestamptz := date_trunc('second',now()) - interval '1 hour' + interval '500 milliseconds';
    deadline timestamptz := started + interval '15 minutes';
    paid_time timestamptz := date_trunc('second',started);
    status_value text;
    entry public.checkout_confirmation_history;
    wrong public.checkout_confirmation_history;
    statement text;
    actual text;
BEGIN
    INSERT INTO public.users(id) VALUES (customer);
    FOREACH site IN ARRAY ARRAY[pending,confirmed] LOOP
        status_value := CASE WHEN site=confirmed THEN 'confirmed' ELSE 'pending_payment' END;
        entry.facility_id := site;
        entry.reservation_id := booking;
        entry.session_id := 'cs_test_' || site::text;
        entry.payment_id := 'pi_' || site::text;
        entry.event_id := 'evt_' || site::text;
        entry.currency := 'JPY';
        entry.total_minor := 100;
        entry.created_at := started;
        entry.expires_at := deadline;
        entry.paid_at := paid_time;
        entry.kind := 'confirmed';
        entry.reservation_status := 'confirmed';
        INSERT INTO public.facilities(id,name,time_zone) VALUES (site,'Synthetic','Asia/Tokyo');
        INSERT INTO public.cart_quotes VALUES (site,booking,customer,'JPY',100,started,deadline);
        INSERT INTO public.inventory_holds(facility_id,id,user_id,quote_id,request_id,created_at,expires_at,state)
            VALUES (site,booking,customer,booking,gen_random_uuid(),started,deadline,status_value);
        INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor)
            VALUES (site,booking,customer,status_value,'JPY',100);
        INSERT INTO public.reservation_holds(facility_id,reservation_id,user_id,hold_id,reservation_status,payment_status)
            VALUES (site,booking,customer,booking,status_value,CASE WHEN site=confirmed THEN 'paid' ELSE 'not_started' END);
        INSERT INTO public.checkout_attempts(facility_id,reservation_id,user_id,reservation_status,create_key,refund_key,
            currency,total_minor,expires_at,created_at,state,session_id,payment_id,paid_at)
            VALUES (site,booking,customer,status_value,gen_random_uuid(),gen_random_uuid(),
                    'JPY',100,deadline,started,'paid_on_time',entry.session_id,entry.payment_id,paid_time);
        INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
            VALUES (entry.event_id,site,booking,entry.session_id,'checkout.session.completed',true,entry.payment_id),
                   (entry.event_id||'_again',site,booking,entry.session_id,'checkout.session.async_payment_succeeded',true,entry.payment_id),
                   (entry.event_id||'_failed',site,booking,entry.session_id,'checkout.session.async_payment_failed',false,entry.payment_id),
                   (entry.event_id||'_other',site,booking,entry.session_id,'checkout.session.completed',true,entry.payment_id||'_other');

        wrong := entry;
        wrong.reservation_status := NULL;
        PERFORM pg_temp.append_history(wrong,'confirmation_kind_valid');
        wrong := entry;
        wrong.reservation_status := 'pending_payment';
        PERFORM pg_temp.append_history(wrong,'confirmation_kind_valid');
        wrong := entry;
        wrong.kind := 'dispute_observed';
        PERFORM pg_temp.append_history(wrong,'confirmation_kind_valid');
        IF site=pending THEN
            PERFORM pg_temp.append_history(entry,'confirmation_status_fk');
        ELSE
            wrong := entry;
            wrong.event_id := 'evt_' || pending::text;
            PERFORM pg_temp.append_history(wrong,'confirmation_receipt_fk');
            wrong.event_id := entry.event_id || '_failed';
            PERFORM pg_temp.append_history(wrong,'confirmation_receipt_fk');
            wrong.event_id := entry.event_id || '_other';
            PERFORM pg_temp.append_history(wrong,'confirmation_receipt_fk');
            wrong.payment_id := entry.payment_id || '_other';
            PERFORM pg_temp.append_history(wrong,'confirmation_attempt_fk');
            wrong := entry;
            wrong.paid_at := paid_time - interval '1 microsecond';
            PERFORM pg_temp.append_history(wrong,'confirmation_payment_valid');
            wrong.paid_at := deadline;
            PERFORM pg_temp.append_history(wrong,'confirmation_payment_valid');
            wrong.expires_at := now() + interval '1 hour';
            wrong.paid_at := now() + interval '30 minutes';
            PERFORM pg_temp.append_history(wrong,'confirmation_payment_valid');
            wrong := entry;
            wrong.paid_at := paid_time + interval '1 second';
            PERFORM pg_temp.append_history(wrong,'confirmation_attempt_fk');
            wrong := entry;
            wrong.expires_at := deadline + interval '1 second';
            PERFORM pg_temp.append_history(wrong,'confirmation_attempt_fk');
            PERFORM pg_temp.append_history(entry);
            wrong := entry;
            wrong.event_id := entry.event_id || '_again';
            PERFORM pg_temp.append_history(wrong,'checkout_confirmation_history_pkey');
        END IF;

        entry.kind := 'refund_observed';
        entry.reservation_status := NULL;
        wrong := entry;
        wrong.total_minor := 101;
        PERFORM pg_temp.append_history(wrong,'confirmation_attempt_fk');
        wrong := entry;
        wrong.currency := 'USD';
        PERFORM pg_temp.append_history(wrong,'confirmation_attempt_fk');
        PERFORM pg_temp.append_history(entry);
        PERFORM pg_temp.append_history(entry,'checkout_confirmation_history_pkey');
        entry.kind := 'dispute_observed';
        PERFORM pg_temp.append_history(entry);
        FOREACH statement IN ARRAY ARRAY[
            'UPDATE public.checkout_attempts SET paid_at=$3 WHERE facility_id=$1 AND reservation_id=$2',
            'UPDATE public.checkout_attempts SET payment_id=''pi_replaced'' WHERE facility_id=$1 AND reservation_id=$2'
        ] LOOP
            BEGIN
                EXECUTE statement USING site,booking,paid_time+interval '1 second';
                RAISE EXCEPTION 'A payment fact changed';
            EXCEPTION WHEN foreign_key_violation THEN
                GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
                IF actual IS DISTINCT FROM 'confirmation_attempt_fk' THEN RAISE; END IF;
            END;
        END LOOP;
    END LOOP;
    FOREACH statement IN ARRAY ARRAY[
        'UPDATE public.reservations SET currency=''USD'' WHERE facility_id=$1 AND id=$2',
        'UPDATE public.reservations SET total_minor=101 WHERE facility_id=$1 AND id=$2',
        'UPDATE public.reservations SET status=''pending_payment'' WHERE facility_id=$1 AND id=$2'
    ] LOOP
        BEGIN
            EXECUTE statement USING confirmed,booking;
            RAISE EXCEPTION 'A confirmed booking changed';
        EXCEPTION WHEN foreign_key_violation THEN
            GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
            IF actual IS DISTINCT FROM 'confirmation_status_fk' THEN RAISE; END IF;
        END;
    END LOOP;
END $$;

ROLLBACK;
