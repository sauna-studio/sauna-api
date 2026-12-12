BEGIN;
SET LOCAL statement_timeout = '5s';

DO $$
DECLARE relation regclass;
BEGIN
    IF session_user <> 'sauna_app' OR current_user <> 'sauna_app' THEN
        RAISE EXCEPTION 'Restricted reservation fixture connection required';
    END IF;
    FOREACH relation IN ARRAY ARRAY['public.reservation_holds', 'public.reservation_item_positions']::regclass[] LOOP
        IF NOT has_table_privilege(relation, 'SELECT')
            OR has_table_privilege(relation, 'DELETE,TRUNCATE,REFERENCES,TRIGGER')
            OR has_any_column_privilege(relation, 'UPDATE')
            OR EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid=relation AND attnum>0 AND NOT attisdropped
                       AND has_column_privilege(relation,attnum,'INSERT') IS DISTINCT FROM (attname<>'payment_status')) THEN
            RAISE EXCEPTION 'Unexpected reservation link privileges for %', relation;
        END IF;
    END LOOP;
END $$;

CREATE FUNCTION pg_temp.reject_link(entry public.reservation_holds, changes jsonb, expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    INSERT INTO public.reservation_holds(facility_id,reservation_id,user_id,hold_id,reservation_status)
        SELECT facility_id,reservation_id,user_id,hold_id,reservation_status FROM jsonb_populate_record(entry,changes);
    RAISE EXCEPTION 'Invalid reservation link accepted for %', expected;
EXCEPTION WHEN check_violation OR foreign_key_violation OR unique_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF actual <> expected THEN RAISE EXCEPTION 'Expected %, got %', expected, actual; END IF;
END $$;

CREATE FUNCTION pg_temp.reject_position(entry public.reservation_item_positions, changes jsonb, expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    INSERT INTO public.reservation_item_positions SELECT * FROM jsonb_populate_record(entry,changes);
    RAISE EXCEPTION 'Invalid reservation position accepted for %', expected;
EXCEPTION WHEN check_violation OR foreign_key_violation OR unique_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF actual <> expected THEN RAISE EXCEPTION 'Expected %, got %', expected, actual; END IF;
END $$;

CREATE FUNCTION pg_temp.reject_change(site uuid, booking uuid, target text, expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    UPDATE public.reservations SET status=target WHERE facility_id=site AND id=booking;
    RAISE EXCEPTION 'Invalid state accepted for %', expected;
EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF actual <> expected THEN RAISE EXCEPTION 'Expected %, got %', expected, actual; END IF;
END $$;

DO $$
DECLARE
    a uuid := gen_random_uuid();
    b uuid := gen_random_uuid();
    customer uuid := gen_random_uuid();
    other_customer uuid := gen_random_uuid();
    first_hold uuid := gen_random_uuid();
    second_hold uuid := gen_random_uuid();
    product uuid := gen_random_uuid();
    booking uuid := gen_random_uuid();
    duplicate uuid := gen_random_uuid();
    other_booking uuid := gen_random_uuid();
    item uuid := gen_random_uuid();
    another_item uuid := gen_random_uuid();
    wrong_item uuid := gen_random_uuid();
    entry public.reservation_holds;
    line public.reservation_item_positions;
BEGIN
    INSERT INTO public.facilities(id,name,time_zone) VALUES (a,'Synthetic A','Asia/Tokyo'),(b,'Synthetic B','Asia/Tokyo');
    INSERT INTO public.users(id) VALUES (customer),(other_customer);
    INSERT INTO public.products(facility_id,id,kind,name,currency,unit_price_minor)
        VALUES (a,product,'private_sauna','Synthetic','JPY',100);
    INSERT INTO public.cart_quotes VALUES
        (a,gen_random_uuid(),customer,'JPY',200,'2030-01-01 08:00+09','2030-01-01 08:10+09'),
        (a,gen_random_uuid(),other_customer,'JPY',100,'2030-01-01 08:00+09','2030-01-01 08:10+09');
    INSERT INTO public.inventory_holds(facility_id,id,user_id,quote_id,request_id,created_at,expires_at,state)
        SELECT facility_id, CASE WHEN user_id=customer THEN first_hold ELSE second_hold END, user_id, id,
               gen_random_uuid(), '2030-01-01 08:02+09', '2030-01-01 08:17+09', 'pending_payment'
        FROM public.cart_quotes WHERE facility_id=a;
    INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor) VALUES
        (a,booking,customer,'pending_payment','JPY',200),
        (a,duplicate,customer,'pending_payment','JPY',200),
        (b,booking,customer,'pending_payment','JPY',200),
        (a,other_booking,other_customer,'pending_payment','JPY',100);
    entry := (a,booking,customer,first_hold,'pending_payment','not_started');
    PERFORM pg_temp.reject_link(entry,jsonb_build_object('facility_id',b),'reservation_holds_owner_fk');
    PERFORM pg_temp.reject_link(entry,jsonb_build_object('hold_id',second_hold),'reservation_holds_owner_fk');
    PERFORM pg_temp.reject_link(entry,jsonb_build_object('reservation_id',other_booking),'reservation_holds_reservation_fk');
    PERFORM pg_temp.reject_link(entry,'{"reservation_status":"cancelled"}','reservation_holds_reservation_fk');
    BEGIN
        INSERT INTO public.reservation_holds VALUES (a,booking,customer,first_hold,'pending_payment','paid');
        RAISE EXCEPTION 'App could create a paid reservation link';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    INSERT INTO public.reservation_holds(facility_id,reservation_id,user_id,hold_id,reservation_status)
        VALUES (a,booking,customer,first_hold,'pending_payment'),
               (a,other_booking,other_customer,second_hold,'pending_payment');
    PERFORM pg_temp.reject_link(entry,jsonb_build_object('reservation_id',duplicate),'reservation_holds_hold_unique');
    BEGIN
        UPDATE public.reservation_holds SET payment_status='paid' WHERE facility_id=a AND reservation_id=booking;
        RAISE EXCEPTION 'App could mark a reservation paid';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;

    INSERT INTO public.reservation_items(facility_id,id,reservation_id,product_id,product_name_snapshot,quantity,
                                         unit_price_minor,starts_at,ends_at)
        VALUES (a,item,booking,product,'Synthetic',1,100,'2030-01-01 09:00+09','2030-01-01 10:00+09'),
               (a,another_item,booking,product,'Synthetic',1,100,'2030-01-01 10:00+09','2030-01-01 11:00+09'),
               (a,wrong_item,other_booking,product,'Synthetic',1,100,'2030-01-01 11:00+09','2030-01-01 12:00+09');
    line := (a,booking,item,0);
    PERFORM pg_temp.reject_position(line,jsonb_build_object('item_id',wrong_item),'reservation_positions_item_fk');
    PERFORM pg_temp.reject_position(line,'{"position":16}','reservation_positions_range_valid');
    INSERT INTO public.reservation_item_positions SELECT line.*;
    PERFORM pg_temp.reject_position(line,'{"position":1}','reservation_positions_item_unique');
    PERFORM pg_temp.reject_position(line,jsonb_build_object('item_id',another_item),'reservation_item_positions_pkey');
    INSERT INTO public.reservation_item_positions VALUES (a,booking,another_item,1);

    PERFORM pg_temp.reject_change(a,booking,'confirmed','reservation_holds_confirmation_valid');
    PERFORM pg_temp.reject_change(a,other_booking,'confirmed','reservation_holds_confirmation_valid');
    -- Exercise the same payment CHECKs without granting payment writes to the app.
    CREATE TEMP TABLE payment_checks (LIKE public.reservation_holds INCLUDING CONSTRAINTS) ON COMMIT DROP;
    BEGIN
        INSERT INTO payment_checks VALUES (a,booking,customer,first_hold,'pending_payment','invalid');
        RAISE EXCEPTION 'Invalid payment status accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    INSERT INTO payment_checks VALUES (a,booking,customer,first_hold,'pending_payment','initiated');
    BEGIN
        UPDATE payment_checks SET reservation_status='cancelled';
        RAISE EXCEPTION 'Initiated payment allowed cancellation';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        UPDATE payment_checks SET reservation_status='expired';
        RAISE EXCEPTION 'Initiated payment allowed release';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    UPDATE public.reservations SET status='cancelled' WHERE facility_id=a AND id=booking;
    IF NOT EXISTS (SELECT 1 FROM public.reservation_holds WHERE facility_id=a AND reservation_id=booking
                   AND reservation_status='cancelled' AND payment_status='not_started')
       OR EXISTS (SELECT 1 FROM public.reservations WHERE facility_id=b AND id=booking AND status<>'pending_payment') THEN
        RAISE EXCEPTION 'Local cancellation failed or crossed facility boundary';
    END IF;
END $$;
ROLLBACK;
