-- Run after the read-only candidate and revocation checks.
UPDATE public.checkout_confirmation_roles SET enabled=true WHERE role_name='sauna_checkout_east';

-- Retain the same IDs across independent sessions without exporting any
-- private data. The visit has three seats, two tents and a free private slot.
DO $$
DECLARE
    site uuid := 'aaaaaaaa-0000-4000-8000-000000000001';
    start_time timestamptz := '2020-01-01 00:00:00+00';
    deadline timestamptz := start_time + interval '15 minutes';
    product_ids uuid[] := ARRAY[gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),gen_random_uuid()];
    kinds text[] := ARRAY['shared_sauna','overnight_tent','private_sauna','day_tent'];
    resources uuid[] := ARRAY[gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),gen_random_uuid()];
    booking uuid;
    hold uuid;
    quote uuid;
    customer uuid;
    item uuid;
    claim uuid;
    day_start timestamptz;
    begins timestamptz;
    ends timestamptz;
    unit_price bigint;
    units integer;
    capacity_count integer;
    product integer;
    session_ref text;
    payment_ref text;
BEGIN
    FOR r IN 1..4 LOOP
        INSERT INTO public.inventory_resources VALUES
            (site,resources[r],CASE WHEN r IN (1,4) THEN 'sauna' ELSE 'tent' END,'Resource',6,true);
    END LOOP;
    FOR i IN 1..4 LOOP
        INSERT INTO public.products(facility_id,id,kind,name,currency,unit_price_minor) VALUES
            (site,product_ids[i],kinds[i],'Renamed after issue','JPY',999);
        INSERT INTO public.product_offerings VALUES
            (site,product_ids[i],kinds[i],6,30,3000,
             CASE WHEN i=2 THEN 1 ELSE 0 END,CASE WHEN i=2 THEN 3 ELSE 0 END);
        IF i IN (2,4) THEN
            INSERT INTO public.inventory_product_resources VALUES
                (site,product_ids[i],kinds[i],resources[2],'tent'),
                (site,product_ids[i],kinds[i],resources[3],'tent');
        ELSE
            INSERT INTO public.inventory_product_resources VALUES
                (site,product_ids[i],kinds[i],resources[CASE WHEN i=1 THEN 1 ELSE 4 END],'sauna');
        END IF;
    END LOOP;

    FOR n IN 1..33 LOOP
        booking := ('20000000-0000-4000-8000-' || lpad(n::text,12,'0'))::uuid;
        hold := ('30000000-0000-4000-8000-' || lpad(n::text,12,'0'))::uuid;
        quote := ('40000000-0000-4000-8000-' || lpad(n::text,12,'0'))::uuid;
        customer := gen_random_uuid();
        session_ref := 'cs_test_effect_' || n;
        payment_ref := 'pi_effect_' || n;
        INSERT INTO public.users(id) VALUES (customer);
        INSERT INTO public.cart_quotes VALUES
            (site,quote,customer,'JPY',1000,start_time-interval '1 minute',start_time+interval '2 minutes');
        INSERT INTO public.inventory_holds(facility_id,id,user_id,quote_id,request_id,created_at,expires_at,state)
            VALUES (site,hold,customer,quote,gen_random_uuid(),start_time,deadline,'pending_payment');
        INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor,created_at)
            VALUES (site,booking,customer,'pending_payment','JPY',1000,start_time);
        INSERT INTO public.reservation_holds(facility_id,reservation_id,user_id,hold_id,reservation_status)
            VALUES (site,booking,customer,hold,'pending_payment');
        INSERT INTO public.checkout_attempts(facility_id,reservation_id,user_id,reservation_status,create_key,refund_key,
            currency,total_minor,expires_at,created_at,state,session_id,payment_id,paid_at)
            VALUES (site,booking,customer,'pending_payment',('50000000-0000-4000-8000-' || lpad(n::text,12,'0'))::uuid,
                    gen_random_uuid(),'JPY',1000,deadline,start_time+interval '123456 microseconds',
                    'paid_on_time',session_ref,payment_ref,start_time);
        INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id,recovered)
            VALUES ('evt_effect_'||n,site,booking,session_ref,'checkout.session.completed',true,payment_ref,n=5),
                   ('evt_again_'||n,site,booking,session_ref,'checkout.session.async_payment_succeeded',true,payment_ref,false),
                   ('evt_unpaid_'||n,site,booking,session_ref,'checkout.session.completed',false,payment_ref,false);

        day_start := start_time + n*interval '72 hours';
        FOR i IN 1..3 LOOP
            item := gen_random_uuid();
            product := CASE WHEN i=2 AND n IN (29,30) THEN 4 ELSE i END;
            begins := day_start + i*interval '2 hours';
            ends := begins + CASE WHEN product=2 THEN interval '48 hours' ELSE interval '1 hour' END;
            unit_price := CASE product WHEN 3 THEN 0 WHEN 4 THEN 200 ELSE 100 END;
            units := CASE product WHEN 1 THEN 6 WHEN 2 THEN 4 ELSE 2 END;
            capacity_count := CASE i WHEN 1 THEN 3 WHEN 2 THEN 2 ELSE 1 END;
            INSERT INTO public.cart_quote_items VALUES (site,quote,i-1,product_ids[product],kinds[product],begins,ends,3,
                CASE WHEN i=2 THEN 2 ELSE 0 END,unit_price,units,unit_price*units);
            INSERT INTO public.reservation_items(facility_id,id,reservation_id,product_id,product_name_snapshot,
                                                  quantity,unit_price_minor,starts_at,ends_at)
                VALUES (site,item,booking,product_ids[product],'At checkout',units,unit_price,begins,ends);
            INSERT INTO public.reservation_item_positions VALUES (site,booking,item,i-1);
            FOR j IN 1..capacity_count LOOP
                claim := gen_random_uuid();
                INSERT INTO public.inventory_claims(facility_id,id,product_id,product_kind,resource_id,resource_capacity,
                                                    starts_at,ends_at,seat_slots)
                    VALUES (site,claim,product_ids[product],kinds[product],
                        resources[CASE i WHEN 1 THEN 1 WHEN 2 THEN j+1 ELSE 4 END],6,begins,ends,
                        CASE WHEN i=1 THEN int4range(j-1,j) ELSE int4range(NULL,NULL) END);
                INSERT INTO public.inventory_hold_claims VALUES (site,hold,quote,i-1,claim);
            END LOOP;
        END LOOP;
    END LOOP;
END $$;
