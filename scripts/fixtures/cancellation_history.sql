-- Only the non-superuser owner in the socket-only replay may set up paid
-- bookings. Neither the application nor a confirmation worker can authorize a cancellation.
DO $$
DECLARE
    target regclass;
    actor text;
BEGIN
    IF current_user <> 'sauna_admin' OR session_user <> current_user
       OR current_database() <> 'sauna_atlas_replay' OR inet_client_addr() IS NOT NULL
       OR EXISTS (SELECT FROM pg_roles WHERE rolname=current_user
                  AND (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)) THEN
        RAISE EXCEPTION 'Unexpected cancellation fixture context';
    END IF;
    FOREACH target IN ARRAY ARRAY['public.reservation_cancellations'::regclass,
                                  'public.cancellation_claim_snapshots'::regclass,
                                  'public.cancellation_refund_starts'::regclass,
                                  'public.cancellation_refund_results'::regclass,
                                  'public.cancellation_inventory_releases'::regclass] LOOP
        FOREACH actor IN ARRAY ARRAY['sauna_app','sauna_confirmation_test','sauna_confirmation_owner',
                                      'sauna_checkout_east','sauna_checkout_west','sauna_checkout_unused',
                                      'sauna_checkout_retired','sauna_checkout_install','sauna_audit_reviewer'] LOOP
            IF has_table_privilege(actor,target,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
               OR has_any_column_privilege(actor,target,'SELECT,INSERT,UPDATE,REFERENCES') THEN
                RAISE EXCEPTION 'Unexpected cancellation privilege for % on %', actor, target;
            END IF;
        END LOOP;
    END LOOP;
END $$;

CREATE TEMP TABLE samples (n integer PRIMARY KEY, entry public.reservation_cancellations);

DO $$
DECLARE
    booking uuid;
    site uuid;
    customer uuid;
    held uuid;
    quote uuid;
    first_item uuid;
    product uuid;
    booked timestamptz := '2026-03-05T10:00:00.900Z';
    attempted timestamptz := booked+interval '50 milliseconds';
    deadline timestamptz := '2026-03-05T10:15:00Z';
    confirmed timestamptz;
    first_use timestamptz;
    decision timestamptz := '2026-03-07T12:00:00Z';
    effective timestamptz := '2026-03-01T00:00:00Z';
    rule text;
    session_ref text;
    payment_ref text;
BEGIN
    FOR i IN 1..14 LOOP
        site := ('01900000-0000-4000-8000-' || lpad(i::text,12,'0'))::uuid;
        booking := gen_random_uuid();
        customer := gen_random_uuid();
        held := gen_random_uuid();
        quote := gen_random_uuid();
        first_item := gen_random_uuid();
        product := gen_random_uuid();
        session_ref := 'cs_test_cancel_'||i;
        payment_ref := 'pi_cancel_'||i;
        first_use := '2026-03-08T12:00:00Z'::timestamptz;
        IF i=10 THEN first_use := first_use+interval '1 microsecond'; END IF;
        confirmed := CASE WHEN i=9 THEN booked-interval '800 milliseconds' ELSE attempted END;
        rule := CASE i WHEN 6 THEN 'manual_review' WHEN 12 THEN 'before_start' ELSE 'at_least_24_hours_before' END;

        INSERT INTO public.facilities(id,name,time_zone) VALUES (site,'Synthetic cancellation','Asia/Tokyo');
        INSERT INTO public.users(id) VALUES (customer);
        INSERT INTO public.products(facility_id,id,kind,name,currency,unit_price_minor)
            VALUES (site,product,'shared_sauna','Synthetic visit','JPY',1000);
        INSERT INTO public.cart_quotes VALUES
            (site,quote,customer,'JPY',1000,booked-interval '1 minute',booked+interval '2 minutes');
        INSERT INTO public.inventory_holds(facility_id,id,user_id,quote_id,request_id,created_at,expires_at,state)
            VALUES (site,held,customer,quote,gen_random_uuid(),booked,deadline,'confirmed');
        INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor,created_at)
            VALUES (site,booking,customer,'confirmed','JPY',1000,booked);
        INSERT INTO public.reservation_holds VALUES (site,booking,customer,held,'confirmed','paid');
        INSERT INTO public.reservation_items(facility_id,id,reservation_id,product_id,product_name_snapshot,
                                             quantity,unit_price_minor,starts_at,ends_at)
            VALUES (site,first_item,booking,product,'Free first hour',1,0,first_use,first_use+interval '1 hour'),
                   (site,gen_random_uuid(),booking,product,'Visit',1,1000,first_use+interval '1 hour',first_use+interval '2 hours');
        INSERT INTO public.reservation_item_positions
            SELECT site,booking,id,CASE WHEN id=first_item THEN 1 ELSE 0 END FROM public.reservation_items
            WHERE facility_id=site AND reservation_id=booking AND (i<>8 OR id<>first_item);
        INSERT INTO public.facility_cancellation_policies VALUES (site,effective,rule,'manual_review');
        IF i<>7 THEN
            INSERT INTO public.reservation_cancellation_terms VALUES
                (site,booking,customer,booked,effective,rule,'manual_review');
        END IF;

        INSERT INTO public.checkout_attempts(facility_id,reservation_id,user_id,reservation_status,create_key,refund_key,
                                            currency,total_minor,expires_at,created_at,state,session_id,payment_id,paid_at)
            VALUES (site,booking,customer,'confirmed',gen_random_uuid(),gen_random_uuid(),
                    'JPY',1000,deadline,attempted,'paid_on_time',session_ref,payment_ref,date_trunc('second',booked));
        INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
            VALUES ('evt_cancel_'||i,site,booking,session_ref,'checkout.session.completed',true,payment_ref);
        INSERT INTO public.checkout_confirmation_history VALUES
            (site,booking,CASE WHEN i=11 THEN 'refund_observed' ELSE 'confirmed' END,'evt_cancel_'||i,
             session_ref,payment_ref,true,'JPY',1000,attempted,deadline,date_trunc('second',booked),
             CASE WHEN i<>11 THEN 'confirmed' END,confirmed);
        INSERT INTO samples VALUES
            (i,ROW(site,booking,gen_random_uuid(),customer,held,'confirmed',payment_ref,'JPY',1000,
                   booked,attempted,deadline,confirmed,effective,rule,first_item,first_use,decision,0,1000,NULL,NULL));
    END LOOP;
END $$;

CREATE FUNCTION pg_temp.reject(row_value anyelement, changes jsonb, expected text, rule text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    BEGIN
        EXECUTE format('INSERT INTO %s SELECT (jsonb_populate_record($1,$2)).*',pg_typeof(row_value))
            USING row_value,changes;
    EXCEPTION WHEN integrity_constraint_violation THEN
        GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
        IF SQLSTATE<>expected OR (rule IS NOT NULL AND actual IS DISTINCT FROM rule) THEN
            RAISE EXCEPTION 'Expected state % constraint %, got % constraint %',expected,rule,SQLSTATE,actual;
        END IF;
        RETURN;
    END;
    RAISE EXCEPTION 'Invalid cancellation row accepted for %',pg_typeof(row_value);
END $$;

-- Cross the daylight-saving boundary. The saved instants remain exactly
-- 86,400 seconds apart even though their local hours differ.
SET LOCAL TIME ZONE 'America/New_York';
DO $$
DECLARE
    a public.reservation_cancellations;
    b public.reservation_cancellations;
    x public.reservation_cancellations;
    started public.cancellation_refund_starts;
    second_start public.cancellation_refund_starts;
    binding public.refund_bindings;
    success public.cancellation_refund_results;
    waived public.cancellation_refund_results;
    released public.cancellation_inventory_releases;
    col text;
BEGIN
    SELECT (entry).* INTO STRICT a FROM samples WHERE n=1;
    SELECT (entry).* INTO STRICT b FROM samples WHERE n=2;
    PERFORM pg_temp.reject(a,jsonb_build_object('facility_id',b.facility_id),'23503');
    PERFORM pg_temp.reject(a,jsonb_build_object('user_id',b.user_id),'23503','cancellation_terms_fk');
    PERFORM pg_temp.reject(a,jsonb_build_object('hold_id',b.hold_id),'23503','cancellation_hold_fk');
    PERFORM pg_temp.reject(a,jsonb_build_object('first_item_id',b.first_item_id),'23503');
    PERFORM pg_temp.reject(a,jsonb_build_object('policy_effective_at',a.policy_effective_at-interval '1 microsecond'),
                           '23503','cancellation_terms_fk');
    PERFORM pg_temp.reject(a,'{"customer_rule":"before_start"}','23503','cancellation_terms_fk');
    PERFORM pg_temp.reject(a,jsonb_build_object('payment_id',b.payment_id),'23503','cancellation_payment_fk');
    PERFORM pg_temp.reject(a,'{"currency":"USD"}','23503','cancellation_payment_fk');
    PERFORM pg_temp.reject(a,'{"total_minor":999,"refund_minor":999}','23503','cancellation_payment_fk');
    PERFORM pg_temp.reject(a,'{"refund_minor":999,"fee_minor":1}','23514','cancellation_price_valid');
    PERFORM pg_temp.reject(a,'{"refund_minor":0,"fee_minor":1000}','23514','cancellation_price_valid');
    PERFORM pg_temp.reject(a,'{"refund_minor":9223372036854775807,"fee_minor":1}','23514','cancellation_price_valid');
    PERFORM pg_temp.reject(a,jsonb_build_object('first_use_at',a.first_use_at+interval '1 minute'),
                           '23503','cancellation_item_fk');
    PERFORM pg_temp.reject(a,jsonb_build_object('accepted_at',a.confirmed_at-interval '1 microsecond'),
                           '23514','cancellation_time_valid');
    PERFORM pg_temp.reject(a,jsonb_build_object('accepted_at',a.first_use_at,'fee_minor',1000,'refund_minor',0),
                           '23514','cancellation_time_valid');
    PERFORM pg_temp.reject(a,jsonb_build_object('accepted_at',a.accepted_at+interval '1 microsecond'),
                           '23514','cancellation_price_valid');
    SELECT (entry).* INTO STRICT x FROM samples WHERE n=6;
    PERFORM pg_temp.reject(x,'{}','23514','cancellation_source_valid');
    SELECT (entry).* INTO STRICT x FROM samples WHERE n=7;
    PERFORM pg_temp.reject(x,'{}','23503','cancellation_terms_fk');
    SELECT (entry).* INTO STRICT x FROM samples WHERE n=8;
    PERFORM pg_temp.reject(x,'{}','23503','cancellation_position_fk');
    SELECT (entry).* INTO STRICT x FROM samples WHERE n=9;
    PERFORM pg_temp.reject(x,jsonb_build_object('accepted_at',x.confirmed_at+interval '100 milliseconds'),
                           '23514','cancellation_time_valid');
    SELECT (entry).* INTO STRICT x FROM samples WHERE n=10;
    PERFORM pg_temp.reject(x,'{}','23514','cancellation_time_valid');
    SELECT (entry).* INTO STRICT x FROM samples WHERE n=11;
    PERFORM pg_temp.reject(x,'{}','23503','cancellation_payment_fk');
    PERFORM pg_temp.reject(x,'{"confirmation_kind":"refund_observed"}','23514','cancellation_source_valid');
    SELECT (entry).* INTO STRICT x FROM samples WHERE n=12;
    x.accepted_at := x.first_use_at-interval '1 microsecond';
    PERFORM pg_temp.reject(x,'{"fee_minor":1000,"refund_minor":0}','23514','cancellation_price_valid');
    INSERT INTO public.reservation_cancellations SELECT x.*;

    INSERT INTO public.reservation_cancellations SELECT a.*;
    PERFORM pg_temp.reject(a,jsonb_build_object('request_id',gen_random_uuid()),'23505','reservation_cancellations_pkey');
    PERFORM pg_temp.reject(b,jsonb_build_object('request_id',a.request_id),'23505');
    INSERT INTO public.reservation_cancellations SELECT b.*;
    SELECT (entry).* INTO STRICT x FROM samples WHERE n=3;
    x.accepted_at := x.accepted_at+interval '1 microsecond';
    x.fee_minor := 1000;
    x.refund_minor := 0;
    INSERT INTO public.reservation_cancellations SELECT x.*;

    started := ROW(a.facility_id,a.reservation_id,a.request_id,1000,a.accepted_at,gen_random_uuid(),
                   a.accepted_at+interval '500 milliseconds');
    success := ROW(a.facility_id,a.reservation_id,a.request_id,1000,a.accepted_at,'succeeded',
                   started.refund_key,started.started_at,'re_cancel_a',a.accepted_at+interval '1 second');
    released := ROW(a.facility_id,a.reservation_id,a.request_id,a.hold_id,success.resolved_at,success.resolved_at);
    -- A decision by the facility needs a person, a known reason and the full amount.
    PERFORM pg_temp.reject(a,jsonb_build_object('decided_by',b.user_id),'23514','cancellation_decision_valid');
    PERFORM pg_temp.reject(a,'{"closure_reason":"flood"}','23514','cancellation_decision_valid');
    PERFORM pg_temp.reject(a,jsonb_build_object('decided_by',a.user_id,'closure_reason','flood'),'23514','cancellation_decision_valid');
    PERFORM pg_temp.reject(a,jsonb_build_object('decided_by',b.user_id,'closure_reason','storm'),'23514','cancellation_decision_valid');
    PERFORM pg_temp.reject(a,jsonb_build_object('decided_by',b.user_id,'closure_reason','flood','fee_minor',1000,'refund_minor',0),
                           '23514','cancellation_price_valid');
    PERFORM pg_temp.reject(success,'{}','23503');
    PERFORM pg_temp.reject(released,'{}','23503','release_refund_result_fk');
    PERFORM pg_temp.reject(started,jsonb_build_object('request_id',b.request_id),'23503','refund_start_cancellation_fk');
    PERFORM pg_temp.reject(started,'{"refund_minor":999}','23503','refund_start_cancellation_fk');
    PERFORM pg_temp.reject(started,jsonb_build_object('started_at',a.accepted_at-interval '1 microsecond'),
                           '23514','cancellation_refund_start_valid');
    INSERT INTO public.cancellation_refund_starts SELECT started.*;
    PERFORM pg_temp.reject(success,'{}','23503','cancellation_refund_binding_fk');
    SELECT success.refund_id,t.facility_id,t.reservation_id,t.payment_id,t.paid_at,t.expires_at,NULL,started.request_id
    INTO STRICT binding
    FROM public.checkout_attempts t WHERE t.facility_id=a.facility_id AND t.reservation_id=a.reservation_id;
    PERFORM pg_temp.reject(binding,'{"request_id":null}','23514','refund_bindings_path_valid');
    PERFORM pg_temp.reject(binding,'{"late_refund_id":"re_cancel_a"}','23514','refund_bindings_path_valid');
    PERFORM pg_temp.reject(binding,'{"refund_id":"pi_cancel_a"}','23514','refund_bindings_path_valid');
    PERFORM pg_temp.reject(binding,jsonb_build_object('request_id',b.request_id),'23503','refund_bindings_request_fk');
    PERFORM pg_temp.reject(binding,jsonb_build_object('payment_id',b.payment_id),'23503','refund_bindings_payment_fk');
    INSERT INTO public.refund_bindings SELECT binding.*;
    PERFORM pg_temp.reject(started,jsonb_build_object('refund_key',gen_random_uuid()),'23505');
    second_start := ROW(b.facility_id,b.reservation_id,b.request_id,1000,b.accepted_at,gen_random_uuid(),
                        b.accepted_at+interval '500 milliseconds');
    PERFORM pg_temp.reject(second_start,jsonb_build_object('refund_key',started.refund_key),'23505');
    INSERT INTO public.cancellation_refund_starts SELECT second_start.*;
    FOREACH col IN ARRAY ARRAY['refund_id','refund_key','started_at'] LOOP
        PERFORM pg_temp.reject(success,jsonb_build_object(col,NULL),'23514','cancellation_result_valid');
    END LOOP;
    PERFORM pg_temp.reject(success,'{"refund_id":"pi_cancel_a"}','23514','cancellation_result_valid');
    PERFORM pg_temp.reject(success,jsonb_build_object('refund_key',second_start.refund_key),'23503','refund_result_start_fk');
    PERFORM pg_temp.reject(success,jsonb_build_object('started_at',started.started_at+interval '1 microsecond'),
                           '23503','refund_result_start_fk');
    PERFORM pg_temp.reject(success,jsonb_build_object('resolved_at',started.started_at-interval '1 microsecond'),
                           '23514','cancellation_result_valid');
    PERFORM pg_temp.reject(success,'{"result":"not_required","refund_key":null,"refund_id":null,"started_at":null}',
                           '23514','cancellation_result_valid');
    INSERT INTO public.cancellation_refund_results SELECT success.*;
    PERFORM pg_temp.reject(success,'{"refund_id":"re_other"}','23505');
    PERFORM pg_temp.reject(success,jsonb_build_object('facility_id',b.facility_id,'reservation_id',b.reservation_id,
        'request_id',b.request_id,'refund_key',second_start.refund_key),'23505');
    PERFORM pg_temp.reject(released,jsonb_build_object('hold_id',b.hold_id),'23503','release_cancellation_fk');
    PERFORM pg_temp.reject(released,jsonb_build_object('request_id',b.request_id),'23503');
    PERFORM pg_temp.reject(released,jsonb_build_object('resolved_at',success.resolved_at-interval '1 microsecond'),
                           '23503','release_refund_result_fk');
    PERFORM pg_temp.reject(released,jsonb_build_object('released_at',success.resolved_at-interval '1 microsecond'),
                           '23514','cancellation_release_time_valid');
    INSERT INTO public.cancellation_inventory_releases SELECT released.*;
    PERFORM pg_temp.reject(released,'{}','23505');

    started := ROW(x.facility_id,x.reservation_id,x.request_id,0,x.accepted_at,gen_random_uuid(),x.accepted_at);
    PERFORM pg_temp.reject(started,'{}','23514','cancellation_refund_start_valid');
    waived := ROW(x.facility_id,x.reservation_id,x.request_id,0,x.accepted_at,'not_required',NULL,NULL,NULL,x.accepted_at);
    PERFORM pg_temp.reject(waived,'{"refund_id":"re_other"}','23514','cancellation_result_valid');
    PERFORM pg_temp.reject(waived,jsonb_build_object('refund_key',gen_random_uuid()),'23514','cancellation_result_valid');
    PERFORM pg_temp.reject(waived,jsonb_build_object('started_at',x.accepted_at),'23514','cancellation_result_valid');
    INSERT INTO public.cancellation_refund_results SELECT waived.*;
    INSERT INTO public.cancellation_inventory_releases VALUES
        (x.facility_id,x.reservation_id,x.request_id,x.hold_id,x.accepted_at,x.accepted_at);
END $$;
