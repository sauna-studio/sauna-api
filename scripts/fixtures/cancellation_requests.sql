-- This replay checks session binding, not WebAuthn. All references and
-- digests below are synthetic. No usable authenticator is provisioned.
DO $$
DECLARE
    east uuid := '02000000-0000-4000-8000-000000000001';
    west uuid := '02000000-0000-4000-8000-000000000002';
    site uuid;
    booking uuid;
    customer uuid;
    held uuid;
    quote uuid;
    item uuid;
    product uuid;
    resource uuid;
    claim uuid;
    handle bytea;
    credential bytea;
    observed timestamptz := date_trunc('second',clock_timestamp());
    booked timestamptz := observed-interval '4 days';
    paid timestamptz;
    deadline timestamptz := booked+interval '1 hour';
    use_at timestamptz;
    begins timestamptz;
    price integer;
    rule text;
    effective timestamptz;
    n text;
BEGIN
    IF current_user<>'sauna_admin' OR session_user<>current_user
       OR NOT (current_database()='sauna_atlas_replay' OR
               (current_database()='sauna_cancellation_worker_test' AND
                current_setting('sauna.disposable_cancellation',true) IS NOT DISTINCT FROM 'on'))
       OR inet_client_addr() IS NOT NULL OR current_setting('listen_addresses')<>''
       OR EXISTS (SELECT FROM pg_roles WHERE rolname=current_user AND
                  (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)) THEN
        RAISE EXCEPTION 'Unexpected cancellation fixture context';
    END IF;
    INSERT INTO public.facilities(id,name,time_zone) VALUES
        (east,'Synthetic cancellation east','Asia/Tokyo'), (west,'Synthetic cancellation west','Asia/Tokyo');
    INSERT INTO public.cancellation_request_roles(role_oid,role_name,facility_id,enabled)
        SELECT oid,rolname,CASE WHEN rolname='sauna_cancel_west' THEN west ELSE east END,true
        FROM pg_roles WHERE rolname IN ('sauna_cancel_east','sauna_cancel_west','sauna_cancel_unused');
    -- Cases 29 and 30 start within a day. The socket-only allocation replay changes them,
    -- and the worker tests cancel them over HTTP.
    -- Cases 31-44 exercise the receipt writer across two facilities.
    -- Cases 45-60 are for decisions by the facility, 49-56 and 60 within a day.
    FOR i IN 1..(CASE current_database() WHEN 'sauna_atlas_replay' THEN 60 ELSE 30 END) LOOP
        n := lpad(i::text,12,'0');
        site := CASE WHEN i IN (18,20,22,36,38,60) THEN west ELSE east END;
        booking := ('02000001-0000-4000-8000-'||n)::uuid;
        customer := ('02000002-0000-4000-8000-'||n)::uuid;
        held := gen_random_uuid();
        quote := gen_random_uuid();
        resource := gen_random_uuid();
        product := gen_random_uuid();
        handle := sha256(convert_to('handle-'||i,'UTF8'));
        credential := sha256(convert_to('credential-'||i,'UTF8'));
        -- Use increasing booking times and one immutable version per booking.
        booked := observed-interval '4 days'+i*interval '1 minute';
        IF i IN (25,26) THEN booked := booked+interval '900 milliseconds'; END IF;
        paid := CASE i WHEN 25 THEN booked-interval '100 milliseconds'
                       WHEN 26 THEN date_trunc('second',booked) ELSE booked END;
        deadline := booked+interval '1 hour';
        effective := booked-interval '5 seconds';
        rule := CASE i WHEN 4 THEN 'manual_review' WHEN 5 THEN 'before_start' ELSE 'at_least_24_hours_before' END;
        use_at := date_trunc('day',observed,'Asia/Tokyo')+interval '3 days 8 hours';
        IF i IN (5,6,29,30,60) OR i BETWEEN 49 AND 56 THEN
            use_at := date_trunc('day',observed,'Asia/Tokyo') +
                CASE WHEN extract(hour FROM observed AT TIME ZONE 'Asia/Tokyo')<12
                    THEN interval '15 hours' ELSE interval '25 hours' END;
        ELSIF i=7 THEN
            use_at := date_trunc('day',observed,'Asia/Tokyo')-interval '10 hours';
        ELSIF i=27 THEN
            -- Only the second visit exceeds the four-digit UTC year.
            use_at := timestamptz '9999-12-31 23:00:00+00';
        END IF;
        INSERT INTO public.users(id) VALUES (customer);
        INSERT INTO public.passkey_accounts(user_id,user_handle) VALUES (customer,handle);
        INSERT INTO public.passkey_credentials(id,user_id,user_handle,public_key_cose,sign_count,
                                                backup_eligible,is_backed_up,created_at)
            VALUES (credential,customer,handle,decode('00','hex'),0,false,false,booked-interval '1 day');
        INSERT INTO public.auth_sessions(token_hash,user_id,credential_id,origin,created_at,expires_at)
            VALUES (sha256(convert_to('customer-'||i,'UTF8')),customer,credential,'http://localhost:5173',
                    observed-interval '5 minutes',observed+interval '1 hour'),
                   (sha256(convert_to('staff-'||i,'UTF8')),customer,credential,'http://localhost:5174',
                    observed-interval '5 minutes',observed+interval '1 hour');

        INSERT INTO public.products(facility_id,id,kind,name,currency,unit_price_minor)
            VALUES (site,product,'shared_sauna','Synthetic visit','JPY',1000);
        INSERT INTO public.product_offerings VALUES (site,product,'shared_sauna',2,60,180,0,0);
        INSERT INTO public.inventory_resources VALUES (site,resource,'sauna','Synthetic room',2,true);
        INSERT INTO public.inventory_product_resources VALUES (site,product,'shared_sauna',resource,'sauna');
        INSERT INTO public.cart_quotes VALUES
            (site,quote,customer,'JPY',1000,booked-interval '1 minute',booked+interval '2 minutes');
        INSERT INTO public.inventory_holds(facility_id,id,user_id,quote_id,request_id,created_at,expires_at,state)
            VALUES (site,held,customer,quote,gen_random_uuid(),booked,deadline,'confirmed');
        INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor,created_at)
            VALUES (site,booking,customer,'confirmed','JPY',1000,booked);
        INSERT INTO public.reservation_holds VALUES (site,booking,customer,held,'confirmed','paid');
        IF i<>3 THEN
            INSERT INTO public.facility_cancellation_policies VALUES (site,effective,rule,'manual_review');
            INSERT INTO public.reservation_cancellation_terms VALUES (site,booking,customer,booked,effective,rule,'manual_review');
        END IF;
        FOR pos IN 0..1 LOOP
            item := gen_random_uuid();
            claim := gen_random_uuid();
            price := CASE pos WHEN 0 THEN 1000 ELSE 0 END;
            begins := use_at+(1-pos)*interval '1 hour';
            INSERT INTO public.cart_quote_items VALUES
                (site,quote,pos,product,'shared_sauna',begins,begins+interval '1 hour',1,0,price,1,price);
            INSERT INTO public.reservation_items(facility_id,id,reservation_id,product_id,product_name_snapshot,
                                                 quantity,unit_price_minor,starts_at,ends_at)
                VALUES (site,item,booking,product,'Visit',1,price,begins,begins+interval '1 hour');
            INSERT INTO public.reservation_item_positions VALUES (site,booking,item,pos);
            INSERT INTO public.inventory_claims(facility_id,id,product_id,product_kind,resource_id,resource_capacity,
                                                starts_at,ends_at,seat_slots,created_at)
                VALUES (site,claim,product,'shared_sauna',resource,2,begins,begins+interval '1 hour',int4range(0,1),booked);
            INSERT INTO public.inventory_hold_claims VALUES (site,held,quote,pos,claim);
        END LOOP;
        INSERT INTO public.checkout_attempts(facility_id,reservation_id,user_id,reservation_status,create_key,refund_key,
                                             currency,total_minor,expires_at,created_at,state,session_id,payment_id,paid_at)
            VALUES (site,booking,customer,'confirmed',gen_random_uuid(),gen_random_uuid(),
                    'JPY',1000,deadline,booked+interval '1 microsecond','paid_on_time',
                    'cs_test_accepted_'||i,'pi_accepted_'||i,paid);
        INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
            VALUES ('evt_accepted_'||i,site,booking,'cs_test_accepted_'||i,'checkout.session.completed',true,'pi_accepted_'||i);
        IF i<>8 THEN
            INSERT INTO public.checkout_confirmation_history VALUES
                (site,booking,'confirmed','evt_accepted_'||i,'cs_test_accepted_'||i,'pi_accepted_'||i,true,'JPY',1000,
                 booked+interval '1 microsecond',deadline,paid,'confirmed',booked+interval '1 second');
        END IF;
    END LOOP;
END $$;
