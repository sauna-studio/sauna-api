-- The two facilities deliberately share the same reservation UUIDs.
BEGIN;
SET LOCAL statement_timeout = '5s';
DO $$
DECLARE
    site uuid;
    eastern uuid := 'aaaaaaaa-0000-4000-8000-000000000001';
    western uuid := 'bbbbbbbb-0000-4000-8000-000000000001';
    customer uuid;
    booking uuid;
    start_time timestamptz;
    deadline timestamptz;
    settled timestamptz;
    current_status text;
    session_ref text;
    payment_ref text;
    event_ref text;
BEGIN
    FOREACH site IN ARRAY ARRAY[eastern,western] LOOP
        INSERT INTO public.facilities(id,name,time_zone) VALUES (site,'Synthetic','Asia/Tokyo');
        FOR n IN 1..(CASE WHEN site=eastern THEN 18 ELSE 1 END) LOOP
            customer := gen_random_uuid();
            INSERT INTO public.users(id) VALUES (customer);
            booking := ('10000000-0000-4000-8000-' || lpad(n::text,12,'0'))::uuid;
            current_status := CASE WHEN n=5 THEN 'confirmed' ELSE 'pending_payment' END;
            start_time := date_trunc('second',now()) - (CASE WHEN n=10 THEN interval '1 minute' ELSE interval '1 hour' END);
            deadline := start_time + interval '15 minutes';
            settled := CASE WHEN n=9 THEN start_time-interval '1 microsecond'
                            WHEN n=10 THEN deadline-interval '1 second' ELSE start_time END;
            session_ref := 'cs_test_' || left(site::text,1) || n;
            payment_ref := 'pi_' || left(site::text,1) || n;
            event_ref := 'evt_' || left(site::text,1) || n;
            INSERT INTO public.cart_quotes VALUES
                (site,booking,customer,'JPY',CASE WHEN n=16 THEN 101 ELSE 100 END,
                 start_time-interval '1 minute',start_time+interval '2 minutes');
            INSERT INTO public.inventory_holds(facility_id,id,user_id,quote_id,request_id,created_at,expires_at,state)
                VALUES (site,booking,customer,booking,gen_random_uuid(),start_time,
                        CASE WHEN n=15 THEN deadline+interval '1 second' ELSE deadline END,
                        CASE WHEN n=8 THEN 'cancelled' ELSE current_status END);
            INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor,created_at)
                VALUES (site,booking,customer,current_status,CASE WHEN n=7 THEN 'USD' ELSE 'JPY' END,
                        CASE WHEN n=6 THEN 101 ELSE 100 END,
                        CASE WHEN n=17 THEN start_time-interval '1 second'
                             WHEN n=18 THEN start_time+interval '1 second' ELSE start_time END);
            INSERT INTO public.reservation_holds(facility_id,reservation_id,user_id,hold_id,reservation_status,payment_status)
                VALUES (site,booking,customer,booking,current_status,
                        CASE WHEN n=5 THEN 'paid' WHEN n=14 THEN 'initiated' ELSE 'not_started' END);
            INSERT INTO public.checkout_attempts(facility_id,reservation_id,user_id,reservation_status,create_key,refund_key,
                currency,total_minor,expires_at,created_at,state,session_id,payment_id,paid_at)
                VALUES (site,booking,customer,current_status,gen_random_uuid(),gen_random_uuid(),
                        'JPY',100,deadline,start_time+interval '500 milliseconds','paid_on_time',session_ref,payment_ref,settled);
            INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
                VALUES (event_ref,site,booking,session_ref,'checkout.session.completed',n<>11,payment_ref),
                       (event_ref||'_other',site,booking,session_ref,'checkout.session.completed',true,payment_ref||'_other');
            IF site=eastern AND n IN (1,3,4) THEN
                INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
                    SELECT event_ref || CASE WHEN i%2=0 THEN '_Z' ELSE '_a' END || lpad(i::text,2,'0'),
                           site,booking,session_ref,'checkout.session.async_payment_succeeded',true,payment_ref
                    FROM generate_series(1,50) AS i;
            END IF;
            IF n IN (3,4,5) THEN
                INSERT INTO public.checkout_confirmation_history
                    (facility_id,reservation_id,kind,event_id,session_id,payment_id,currency,total_minor,created_at,
                     expires_at,paid_at,reservation_status)
                    VALUES (site,booking,CASE n WHEN 3 THEN 'refund_observed' WHEN 4 THEN 'dispute_observed'
                                              ELSE 'confirmed' END,event_ref,session_ref,payment_ref,'JPY',100,
                            start_time+interval '500 milliseconds',deadline,settled,CASE WHEN n=5 THEN 'confirmed' END);
            ELSIF n=12 THEN
                INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind) VALUES (site,booking,'observed');
            ELSIF n=13 THEN
                INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
                    VALUES (site,booking,'open','refunding');
            END IF;
        END LOOP;
    END LOOP;

    INSERT INTO public.checkout_confirmation_roles(role_oid,role_name,facility_id,enabled)
        SELECT oid::bigint,rolname,CASE WHEN rolname='sauna_checkout_west' THEN western ELSE eastern END,true
        FROM pg_catalog.pg_roles WHERE rolname IN ('sauna_checkout_east','sauna_checkout_west','sauna_checkout_unused');
END $$;
COMMIT;
