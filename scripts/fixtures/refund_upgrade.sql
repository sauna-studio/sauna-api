-- Cases 1-6 predate the shared identity. Cases 7-14 supply four
-- independent pairs for concurrent writers after the upgrade.
DO $fixture$
DECLARE
    site uuid;
    booking uuid;
    customer uuid;
    held uuid;
    quote uuid;
    product uuid;
    item uuid;
    application uuid;
    refund_key uuid;
    created constant timestamptz := '2026-04-04 01:00:00+00';
    deadline constant timestamptz := created+interval '20 minutes';
    confirmed constant timestamptz := created+interval '2 minutes';
    accepted constant timestamptz := created+interval '3 minutes';
    effective constant timestamptz := created-interval '1 day';
    first_use timestamptz;
    late boolean;
    status text;
    payment text;
    session_ref text;
BEGIN
    IF current_database()<>'sauna_ci_refund_upgrade' OR inet_client_addr() IS NOT NULL
       OR current_setting('listen_addresses')<>'' OR session_user<>'sauna_admin' OR current_user<>session_user
       OR current_setting('sauna.disposable_refund_upgrade',true) IS DISTINCT FROM 'on'
       OR to_regclass('public.refund_bindings') IS NOT NULL
       OR EXISTS (SELECT FROM pg_roles WHERE rolname=current_user AND
                  (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)) THEN
        RAISE EXCEPTION 'Unexpected upgrade fixture context';
    END IF;
    FOR i IN 1..14 LOOP
        site := gen_random_uuid();
        booking := gen_random_uuid();
        customer := gen_random_uuid();
        held := gen_random_uuid();
        quote := gen_random_uuid();
        product := gen_random_uuid();
        item := gen_random_uuid();
        application := gen_random_uuid();
        refund_key := gen_random_uuid();
        payment := 'pi_upgrade_'||i;
        session_ref := 'cs_test_upgrade_'||i;
        late := i<=4 OR (i>=7 AND i%2=1);
        status := CASE WHEN late THEN 'pending_payment' ELSE 'confirmed' END;
        first_use := created + CASE WHEN i=6 THEN interval '2 hours' ELSE interval '2 days' END;
        INSERT INTO public.facilities(id,name,time_zone) VALUES (site,'Synthetic upgrade','Asia/Tokyo');
        INSERT INTO public.users(id) VALUES (customer);
        INSERT INTO public.cart_quotes VALUES
            (site,quote,customer,'JPY',1000,created-interval '1 minute',created+interval '1 minute');
        INSERT INTO public.inventory_holds(facility_id,id,user_id,quote_id,request_id,created_at,expires_at,state)
            VALUES (site,held,customer,quote,gen_random_uuid(),created,deadline,status);
        INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor,created_at)
            VALUES (site,booking,customer,status,'JPY',1000,created);
        INSERT INTO public.reservation_holds VALUES
            (site,booking,customer,held,status,CASE WHEN late THEN 'not_started' ELSE 'paid' END);
        IF late THEN
            INSERT INTO public.checkout_attempts VALUES
                (site,booking,customer,status,gen_random_uuid(),refund_key,'JPY',1000,deadline,created,
                 CASE i WHEN 1 THEN 'refund_pending' WHEN 2 THEN 'refunded' WHEN 3 THEN 'refund_failed'
                        WHEN 4 THEN 'refund_failed' ELSE 'refunding' END,
                 session_ref,payment,deadline,
                 CASE i WHEN 1 THEN 'legacy_pending' WHEN 2 THEN 're_legacy_success' WHEN 3 THEN 'legacy_failure' END,
                 deadline);
            CONTINUE;
        END IF;
        INSERT INTO public.products(facility_id,id,kind,name,currency,unit_price_minor)
            VALUES (site,product,'shared_sauna','Synthetic visit','JPY',1000);
        INSERT INTO public.reservation_items(facility_id,id,reservation_id,product_id,product_name_snapshot,
                                             quantity,unit_price_minor,starts_at,ends_at)
            VALUES (site,item,booking,product,'Visit',1,1000,first_use,first_use+interval '1 hour');
        INSERT INTO public.reservation_item_positions VALUES (site,booking,item,0);
        INSERT INTO public.facility_cancellation_policies VALUES (site,effective,'at_least_24_hours_before','manual_review');
        INSERT INTO public.reservation_cancellation_terms VALUES
            (site,booking,customer,created,effective,'at_least_24_hours_before','manual_review');
        INSERT INTO public.checkout_attempts VALUES
            (site,booking,customer,status,gen_random_uuid(),gen_random_uuid(),'JPY',1000,deadline,created,
             'paid_on_time',session_ref,payment,confirmed,NULL,NULL);
        INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
            VALUES ('evt_upgrade_'||i,site,booking,session_ref,'checkout.session.completed',true,payment);
        INSERT INTO public.checkout_confirmation_history VALUES
            (site,booking,'confirmed','evt_upgrade_'||i,session_ref,payment,true,'JPY',1000,created,deadline,
             confirmed,'confirmed',confirmed);
        INSERT INTO public.reservation_cancellations VALUES
            (site,booking,application,customer,held,'confirmed',payment,'JPY',1000,created,created,deadline,confirmed,
             effective,'at_least_24_hours_before',item,first_use,accepted,
             CASE WHEN i=6 THEN 1000 ELSE 0 END,CASE WHEN i=6 THEN 0 ELSE 1000 END);
        IF i=6 THEN
            INSERT INTO public.cancellation_refund_results VALUES
                (site,booking,application,0,accepted,'not_required',NULL,NULL,NULL,accepted);
        ELSE
            INSERT INTO public.cancellation_refund_starts VALUES
                (site,booking,application,1000,accepted,refund_key,accepted);
            IF i=5 THEN
                INSERT INTO public.cancellation_refund_results VALUES
                    (site,booking,application,1000,accepted,'succeeded',refund_key,accepted,'re_legacy_cancel',accepted);
            END IF;
        END IF;
    END LOOP;
END;
$fixture$;
