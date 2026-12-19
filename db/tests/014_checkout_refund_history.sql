BEGIN;
SET LOCAL statement_timeout = '5s';

DO $$
DECLARE
    target regclass := 'public.checkout_refund_history';
    statement text;
BEGIN
    IF session_user <> 'sauna_app' OR current_user <> 'sauna_app' THEN
        RAISE EXCEPTION 'Restricted checkout history connection required';
    END IF;
    IF has_table_privilege(target,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
       OR has_any_column_privilege(target,'SELECT,UPDATE,REFERENCES')
       OR EXISTS (
            SELECT 1 FROM pg_attribute WHERE attrelid=target AND attnum>0 AND NOT attisdropped
            AND has_column_privilege(target,attnum,'INSERT') IS DISTINCT FROM
                (attname IN ('facility_id','reservation_id','previous_state','state'))
       ) THEN RAISE EXCEPTION 'Unexpected checkout history privileges';
    END IF;
    FOREACH statement IN ARRAY ARRAY[
        'SELECT * FROM public.checkout_refund_history',
        'UPDATE public.checkout_refund_history SET state=''refunded''',
        'DELETE FROM public.checkout_refund_history',
        'TRUNCATE public.checkout_refund_history',
        'INSERT INTO public.checkout_refund_history (recorded_at) VALUES (now())'
    ] LOOP
        BEGIN
            EXECUTE statement;
            RAISE EXCEPTION 'Unauthorized history operation succeeded';
        EXCEPTION WHEN insufficient_privilege THEN NULL;
        END;
    END LOOP;
END $$;

CREATE FUNCTION pg_temp.reject_refund_transition(site uuid, booking uuid, prior text, next_state text, expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
        VALUES (site,booking,prior,next_state);
    RAISE EXCEPTION 'Invalid history accepted for %', expected;
EXCEPTION WHEN check_violation OR foreign_key_violation OR unique_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'Expected %, got %', expected, actual; END IF;
END $$;

DO $$
DECLARE
    a uuid := gen_random_uuid();
    b uuid := gen_random_uuid();
    site uuid;
    customer uuid := gen_random_uuid();
    booking uuid := gen_random_uuid();
    started timestamptz := '2030-01-01 08:00+09';
    deadline timestamptz := started + interval '15 minutes';
    creation uuid;
    refund uuid;
    recorded integer;
BEGIN
    INSERT INTO public.users(id) VALUES (customer);
    INSERT INTO public.facilities(id,name,time_zone) VALUES (a,'Synthetic A','Asia/Tokyo'),(b,'Synthetic B','Asia/Tokyo');
    FOREACH site IN ARRAY ARRAY[a,b] LOOP
        creation := gen_random_uuid();
        refund := gen_random_uuid();
        INSERT INTO public.cart_quotes VALUES (site,booking,customer,'JPY',100,started,deadline);
        INSERT INTO public.inventory_holds(facility_id,id,user_id,quote_id,request_id,created_at,expires_at,state)
            VALUES (site,booking,customer,booking,gen_random_uuid(),started,deadline,'pending_payment');
        INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor)
            VALUES (site,booking,customer,'pending_payment','JPY',100);
        INSERT INTO public.reservation_holds(facility_id,reservation_id,user_id,hold_id,reservation_status)
            VALUES (site,booking,customer,booking,'pending_payment');
        INSERT INTO public.checkout_attempts(facility_id,reservation_id,user_id,reservation_status,create_key,refund_key,
                                            currency,total_minor,expires_at,created_at)
            VALUES (site,booking,customer,'pending_payment',creation,refund,'JPY',100,deadline,started);
        UPDATE public.checkout_attempts SET state='open',session_id='cs_test_' || site::text
            WHERE facility_id=site AND reservation_id=booking;
        IF site = a THEN
            PERFORM pg_temp.reject_refund_transition(b,booking,'open','refunding','checkout_history_attempt_fk');
            PERFORM pg_temp.reject_refund_transition(a,booking,'open','refunded','checkout_history_transition_valid');
            PERFORM pg_temp.reject_refund_transition(a,booking,'paid_on_time','refunding','checkout_history_transition_valid');
            PERFORM pg_temp.reject_refund_transition(a,booking,'refund_pending','refund_pending','checkout_history_transition_valid');
            PERFORM pg_temp.reject_refund_transition(a,booking,'refund_failed','refunded','checkout_history_transition_valid');
        END IF;
        INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
            SELECT x.facility_id,x.reservation_id,x.state,'refunding'
            FROM public.checkout_attempts AS x
            WHERE x.facility_id=site AND x.reservation_id=booking AND x.user_id=customer
              AND x.reservation_status='pending_payment' AND x.create_key=creation AND x.refund_key=refund
            RETURNING 1::integer INTO STRICT recorded;
        PERFORM pg_temp.reject_refund_transition(site,booking,'open','refunding','checkout_refund_history_pkey');
    END LOOP;
    INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
        VALUES (a,booking,'refunding','refund_pending'),(a,booking,'refund_pending','refunded'),
               (b,booking,'refunding','refund_failed');
    PERFORM pg_temp.reject_refund_transition(a,booking,'refunding','refund_failed','checkout_history_one_outcome_idx');
    PERFORM pg_temp.reject_refund_transition(b,booking,'refunding','refunded','checkout_history_one_outcome_idx');
END $$;

ROLLBACK;
