BEGIN;
SET LOCAL statement_timeout = '5s';

DO $$
DECLARE target regclass := 'public.checkout_event_receipts';
BEGIN
    IF session_user <> 'sauna_app' OR current_user <> 'sauna_app' THEN
        RAISE EXCEPTION 'Restricted checkout receipt connection required';
    END IF;
    IF NOT has_table_privilege(target,'SELECT')
       OR has_table_privilege(target,'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
       OR has_any_column_privilege(target,'UPDATE,REFERENCES')
       OR EXISTS (
            SELECT 1 FROM pg_attribute WHERE attrelid=target AND attnum>0 AND NOT attisdropped
            AND has_column_privilege(target,attnum,'INSERT') IS DISTINCT FROM
                (attname IN ('event_id','facility_id','reservation_id','session_id','event_type','paid','payment_id','recovered'))
       ) THEN RAISE EXCEPTION 'Unexpected checkout receipt privileges';
    END IF;
END $$;

CREATE FUNCTION pg_temp.reject_receipt(entry public.checkout_event_receipts, changes jsonb, expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id,recovered)
        SELECT event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id,recovered
        FROM jsonb_populate_record(entry,changes);
    RAISE EXCEPTION 'Invalid receipt accepted for %', expected;
EXCEPTION WHEN check_violation OR foreign_key_violation OR unique_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'Expected %, got %', expected, actual; END IF;
END $$;

DO $$
DECLARE
    a uuid := gen_random_uuid();
    b uuid := gen_random_uuid();
    customer uuid := gen_random_uuid();
    other_customer uuid := gen_random_uuid();
    booking uuid := gen_random_uuid();
    other_booking uuid := gen_random_uuid();
    quote uuid;
    held uuid;
    started timestamptz := '2030-01-01 08:02+09';
    deadline timestamptz := started + interval '15 minutes';
    fixture record;
    entry public.checkout_event_receipts;
    actual text;
BEGIN
    INSERT INTO public.users(id) VALUES (customer),(other_customer);
    INSERT INTO public.facilities(id,name,time_zone) VALUES (a,'Synthetic A','Asia/Tokyo'),(b,'Synthetic B','Asia/Tokyo');
    FOR fixture IN SELECT * FROM (VALUES
        (a,booking,customer,'cs_test_a'),
        (a,other_booking,other_customer,'cs_test_other'),
        (b,booking,customer,'cs_test_b')
    ) AS checkouts(site,booking_id,customer_id,session) LOOP
        quote := gen_random_uuid();
        held := gen_random_uuid();
        INSERT INTO public.cart_quotes VALUES (fixture.site,quote,fixture.customer_id,'JPY',100,started,deadline);
        INSERT INTO public.inventory_holds(facility_id,id,user_id,quote_id,request_id,created_at,expires_at,state)
            VALUES (fixture.site,held,fixture.customer_id,quote,gen_random_uuid(),started,deadline,'pending_payment');
        INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor)
            VALUES (fixture.site,fixture.booking_id,fixture.customer_id,'pending_payment','JPY',100);
        INSERT INTO public.reservation_holds(facility_id,reservation_id,user_id,hold_id,reservation_status)
            VALUES (fixture.site,fixture.booking_id,fixture.customer_id,held,'pending_payment');
        INSERT INTO public.checkout_attempts(facility_id,reservation_id,user_id,reservation_status,create_key,refund_key,
                                             currency,total_minor,expires_at,created_at)
            VALUES (fixture.site,fixture.booking_id,fixture.customer_id,'pending_payment',gen_random_uuid(),
                    gen_random_uuid(),'JPY',100,deadline,started);
        UPDATE public.checkout_attempts SET state='open',session_id=fixture.session
            WHERE facility_id=fixture.site AND reservation_id=fixture.booking_id;
    END LOOP;

    -- A payment ID collision after receipt insertion must leave the event retryable.
    BEGIN
        UPDATE public.checkout_attempts SET state='payment_unresolved',payment_id='pi_retry'
            WHERE facility_id=b AND reservation_id=booking;
        INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
            VALUES ('evt_retry',a,booking,'cs_test_a','checkout.session.completed',true,'pi_retry');
        UPDATE public.checkout_attempts SET state='payment_unresolved',payment_id='pi_retry'
            WHERE facility_id=a AND reservation_id=booking;
        RAISE EXCEPTION 'Duplicate payment accepted';
    EXCEPTION WHEN unique_violation THEN
        GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
        IF actual IS DISTINCT FROM 'checkout_payment_unique' THEN RAISE; END IF;
    END;
    IF EXISTS (SELECT 1 FROM public.checkout_event_receipts WHERE event_id='evt_retry') THEN
        RAISE EXCEPTION 'Receipt survived a failed payment write';
    END IF;
    INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
        VALUES ('evt_retry',a,booking,'cs_test_a','checkout.session.completed',true,'pi_retry') RETURNING * INTO entry;
    UPDATE public.checkout_attempts SET state='payment_unresolved',payment_id='pi_retry'
        WHERE facility_id=a AND reservation_id=booking;
    IF entry.received_at IS NULL OR NOT isfinite(entry.received_at) THEN RAISE EXCEPTION 'Missing DB receipt time'; END IF;
    INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
        VALUES ('evt_retry',a,booking,'cs_test_a','checkout.session.completed',true,'pi_retry')
        ON CONFLICT (event_id) DO NOTHING;
    IF FOUND THEN RAISE EXCEPTION 'Duplicate receipt inserted'; END IF;
    PERFORM pg_temp.reject_receipt(entry,jsonb_build_object('facility_id',b,'session_id','cs_test_b','payment_id','pi_b'),
                                   'checkout_event_receipts_pkey');

    entry.event_id := 'evt_other';
    IF entry.recovered IS DISTINCT FROM false THEN RAISE EXCEPTION 'Incorrect receipt origin'; END IF;
    PERFORM pg_temp.reject_receipt(entry,'{"paid":false,"recovered":true}','checkout_recovery_paid');
    BEGIN
        INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id,recovered)
            VALUES ('evt_no_origin',a,booking,'cs_test_a','checkout.session.completed',true,'pi_retry',NULL);
        RAISE EXCEPTION 'Missing receipt origin accepted';
    EXCEPTION WHEN not_null_violation THEN
        GET STACKED DIAGNOSTICS actual = COLUMN_NAME;
        IF actual IS DISTINCT FROM 'recovered' THEN RAISE; END IF;
    END;
    INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id,recovered)
        VALUES ('evt_recovered',a,booking,'cs_test_a','checkout.session.completed',true,'pi_retry',true);
    IF NOT EXISTS (SELECT FROM public.checkout_event_receipts WHERE event_id='evt_recovered'
                   AND recovered AND isfinite(received_at)) THEN RAISE EXCEPTION 'Missing recovery receipt'; END IF;
    BEGIN
        UPDATE public.checkout_event_receipts SET recovered=false WHERE event_id='evt_recovered';
        RAISE EXCEPTION 'App rewrote the origin of a receipt';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    PERFORM pg_temp.reject_receipt(entry,jsonb_build_object('facility_id',b),'checkout_receipt_target_fk');
    PERFORM pg_temp.reject_receipt(entry,jsonb_build_object('reservation_id',other_booking),'checkout_receipt_target_fk');
    PERFORM pg_temp.reject_receipt(entry,'{"session_id":"cs_test_other"}','checkout_receipt_target_fk');
    PERFORM pg_temp.reject_receipt(entry,'{"session_id":"cs_live_a"}','checkout_receipt_identifiers_valid');
    PERFORM pg_temp.reject_receipt(entry,'{"event_id":"evt_"}','checkout_receipt_identifiers_valid');
    PERFORM pg_temp.reject_receipt(entry,jsonb_build_object('event_id','evt_'||repeat('a',252)),'checkout_receipt_identifiers_valid');
    PERFORM pg_temp.reject_receipt(entry,'{"payment_id":"pi_bad id"}','checkout_receipt_identifiers_valid');
    PERFORM pg_temp.reject_receipt(entry,'{"payment_id":null}','checkout_receipt_payment_valid');
    PERFORM pg_temp.reject_receipt(entry,'{"event_type":"charge.succeeded"}','checkout_receipt_payment_valid');
    PERFORM pg_temp.reject_receipt(entry,'{"event_type":"checkout.session.expired"}','checkout_receipt_payment_valid');
    PERFORM pg_temp.reject_receipt(entry,'{"event_type":"checkout.session.async_payment_failed"}','checkout_receipt_payment_valid');
    PERFORM pg_temp.reject_receipt(entry,'{"event_type":"checkout.session.async_payment_succeeded","paid":false}',
                                   'checkout_receipt_payment_valid');
    INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
        VALUES ('evt_async',a,booking,'cs_test_a','checkout.session.async_payment_succeeded',true,'pi_retry'),
               ('evt_failed',a,booking,'cs_test_a','checkout.session.async_payment_failed',false,'pi_retry'),
               ('evt_expired',b,booking,'cs_test_b','checkout.session.expired',false,NULL);

    BEGIN
        INSERT INTO public.checkout_event_receipts SELECT entry.*;
        RAISE EXCEPTION 'App supplied receipt time';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        UPDATE public.checkout_event_receipts SET paid=false WHERE event_id='evt_retry';
        RAISE EXCEPTION 'App altered a receipt';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        DELETE FROM public.checkout_event_receipts WHERE event_id='evt_retry';
        RAISE EXCEPTION 'App deleted a receipt';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        UPDATE public.checkout_attempts SET session_id='cs_test_changed' WHERE facility_id=a AND reservation_id=booking;
        RAISE EXCEPTION 'App changed the target of a recorded event';
    EXCEPTION WHEN foreign_key_violation THEN
        GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
        IF actual IS DISTINCT FROM 'checkout_receipt_target_fk' THEN RAISE; END IF;
    END;
END $$;

ROLLBACK;
