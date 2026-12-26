-- Add a full page to the third synthetic customer, who already owns a
-- confirmed booking in the east. Both sites reuse the newest booking ID.
DO $$
DECLARE
    customer uuid := '02000002-0000-4000-8000-000000000003';
    east uuid := '02000000-0000-4000-8000-000000000001';
    west uuid := '02000000-0000-4000-8000-000000000002';
    site uuid;
    booking uuid;
    product uuid;
    resource uuid;
    held uuid;
    quote uuid;
    claim uuid;
    item uuid;
    base_time timestamptz := date_trunc('second',clock_timestamp());
    booked timestamptz;
    begins timestamptz;
    amount integer;
    price integer;
    status text;
BEGIN
    IF current_user<>'sauna_admin' OR session_user<>current_user
       OR NOT (current_database()='sauna_atlas_replay' OR
               (current_database()='sauna_cancellation_worker_test' AND
                current_setting('sauna.disposable_cancellation',true) IS NOT DISTINCT FROM 'on'))
       OR inet_client_addr() IS NOT NULL
       OR current_setting('listen_addresses')<>'' OR EXISTS (
           SELECT FROM pg_roles WHERE rolname=current_user AND
           (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
       ) THEN
        RAISE EXCEPTION 'Unexpected reservation history fixture context';
    END IF;
    INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor,created_at)
        VALUES (east,'03000001-0000-4000-8000-000000000099',customer,'draft','JPY',0,base_time);
    FOREACH site IN ARRAY ARRAY[east,west] LOOP
        product := gen_random_uuid();
        resource := gen_random_uuid();
        INSERT INTO public.products(facility_id,id,kind,name,currency,unit_price_minor)
            VALUES (site,product,'shared_sauna','Updated name','JPY',9000);
        INSERT INTO public.product_offerings VALUES (site,product,'shared_sauna',2,60,180,0,0);
        INSERT INTO public.inventory_resources VALUES (site,resource,'sauna','History room',2,true);
        INSERT INTO public.inventory_product_resources VALUES (site,product,'shared_sauna',resource,'sauna');
        FOR n IN 1..21 LOOP
            CONTINUE WHEN (site=east AND n=21) OR (site=west AND n NOT IN (1,21));
            booking := ('03000001-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid;
            status := CASE WHEN n=1 THEN 'pending_payment' WHEN n=21 THEN 'cancelled' ELSE 'expired' END;
            booked := base_time - CASE WHEN n=1 THEN interval '1 minute'
                                       WHEN n IN (2,3) THEN interval '2 days'
                                       ELSE interval '2 days 1 microsecond' END;
            amount := CASE WHEN site=east THEN 1500 ELSE 0 END;
            held := gen_random_uuid();
            quote := gen_random_uuid();
            INSERT INTO public.cart_quotes VALUES
                (site,quote,customer,'JPY',amount,booked-interval '1 minute',booked+interval '2 minutes');
            INSERT INTO public.inventory_holds(facility_id,id,user_id,quote_id,request_id,created_at,expires_at,state)
                VALUES (site,held,customer,quote,gen_random_uuid(),booked,booked+interval '1 hour',status);
            INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor,created_at)
                VALUES (site,booking,customer,status,'JPY',amount,booked);
            INSERT INTO public.reservation_holds VALUES (site,booking,customer,held,status,'not_started');
            FOR pos IN 0..1 LOOP
                item := gen_random_uuid();
                price := CASE pos WHEN 0 THEN amount ELSE 0 END;
                begins := date_trunc('day',base_time,'Asia/Tokyo')+interval '3 days 8 hours'
                          +(1-pos)*interval '1 hour';
                INSERT INTO public.cart_quote_items VALUES
                    (site,quote,pos,product,'shared_sauna',begins,begins+interval '1 hour',1,0,price,1,price);
                INSERT INTO public.reservation_items(facility_id,id,reservation_id,product_id,product_name_snapshot,
                                                     quantity,unit_price_minor,starts_at,ends_at)
                    VALUES (site,item,booking,product,CASE WHEN site=east THEN 'East' ELSE 'West' END,
                            1,price,begins,begins+interval '1 hour');
                INSERT INTO public.reservation_item_positions VALUES (site,booking,item,pos);
                IF n=1 THEN
                    claim := gen_random_uuid();
                    INSERT INTO public.inventory_claims(facility_id,id,product_id,product_kind,resource_id,
                                                        resource_capacity,starts_at,ends_at,seat_slots,created_at)
                        VALUES (site,claim,product,'shared_sauna',resource,2,begins,begins+interval '1 hour',
                                int4range(0,1),booked);
                    INSERT INTO public.inventory_hold_claims VALUES (site,held,quote,pos,claim);
                END IF;
            END LOOP;
        END LOOP;
    END LOOP;
END $$;
