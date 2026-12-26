BEGIN;

DO $$
DECLARE
    facility uuid := '26000000-0000-4000-8000-000000000001';
    other uuid := '26000000-0000-4000-8000-000000000002';
    product uuid := '26000000-0000-4000-8000-000000000003';
    manager uuid := '26000000-0000-4000-8000-000000000004';
    expected record;
    attempt text;
    violated text;
BEGIN
    IF session_user <> 'sauna_app' OR current_user <> session_user THEN
        RAISE EXCEPTION 'Expected application login';
    END IF;
    -- Table privileges, then the columns that may be inserted and updated.
    FOR expected IN SELECT * FROM (VALUES
        ('public.product_sales_rules'::regclass, 'SELECT,INSERT',
         'facility_id,product_id,kind,slot_minutes,check_in_minute,check_out_minute', 'slot_minutes,check_in_minute,check_out_minute'),
        ('public.product_openings', 'SELECT,INSERT,DELETE', 'facility_id,product_id,opens_at,closes_at', 'opens_at,closes_at'),
        ('public.product_schedule_changes', 'SELECT', 'facility_id,product_id,revision,user_id', ''),
        ('public.product_rule_changes', 'SELECT,INSERT', 'facility_id,product_id,revision,previously_set,previous_slot_minutes,'
         'previous_check_in_minute,previous_check_out_minute,slot_minutes,check_in_minute,check_out_minute', ''),
        ('public.product_day_changes', 'SELECT,INSERT', 'facility_id,product_id,revision,day,previous_opens_minute,'
         'previous_closes_minute,opens_minute,closes_minute', '')
    ) AS v(target, privileges, inserts, updates) LOOP
        IF ARRAY(SELECT p FROM unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN'])
                 WITH ORDINALITY AS v(p, n) WHERE has_table_privilege(expected.target, p) ORDER BY n) <> string_to_array(expected.privileges, ',')
           OR has_any_column_privilege(expected.target, 'REFERENCES')
           OR ARRAY(SELECT attname::text FROM pg_attribute WHERE attrelid=expected.target AND attnum > 0
                    AND has_column_privilege(expected.target, attnum, 'INSERT') ORDER BY attnum) <> string_to_array(expected.inserts, ',')
           OR ARRAY(SELECT attname::text FROM pg_attribute WHERE attrelid=expected.target AND attnum > 0
                    AND has_column_privilege(expected.target, attnum, 'UPDATE') ORDER BY attnum) <> string_to_array(expected.updates, ',') THEN
            RAISE EXCEPTION 'Unexpected privileges on %', expected.target;
        END IF;
    END LOOP;

    INSERT INTO public.facilities(id, name, time_zone) VALUES
        (facility, 'Synthetic A', 'Asia/Tokyo'), (other, 'Synthetic B', 'Asia/Tokyo');
    INSERT INTO public.users(id) VALUES (manager);
    INSERT INTO public.products(facility_id, id, kind, name, currency, unit_price_minor)
        VALUES (facility, product, 'private_sauna', 'Synthetic', 'JPY', 100);
    INSERT INTO public.product_offerings(facility_id, product_id, kind, capacity, minimum_duration_minutes, maximum_duration_minutes,
                                         minimum_nights, maximum_nights)
        VALUES (facility, product, 'private_sauna', 2, 60, 120, 0, 0);
    INSERT INTO public.product_schedule_changes(facility_id, product_id, revision, user_id) VALUES (facility, product, 1, manager);
    INSERT INTO public.product_rule_changes(facility_id, product_id, revision, previously_set, slot_minutes) VALUES (facility, product, 1, false, 60);
    INSERT INTO public.product_day_changes(facility_id, product_id, revision, day, opens_minute, closes_minute)
        VALUES (facility, product, 1, '2031-01-01', 0, 1440);

    -- What the application does to the current settings must work with these privileges.
    INSERT INTO public.product_sales_rules(facility_id, product_id, kind, slot_minutes) VALUES (facility, product, 'private_sauna', 60)
        ON CONFLICT (facility_id, product_id) DO UPDATE SET slot_minutes=EXCLUDED.slot_minutes;
    FOR i IN 1..2 LOOP
        INSERT INTO public.product_openings(facility_id, product_id, opens_at, closes_at)
            VALUES (facility, product, '2031-01-01 00:00+09'::timestamptz + i * interval '1 hour', '2031-01-02 00:00+09')
            ON CONFLICT (facility_id, product_id, ((opens_at AT TIME ZONE 'Asia/Tokyo')::date))
            DO UPDATE SET opens_at=EXCLUDED.opens_at, closes_at=EXCLUDED.closes_at;
    END LOOP;
    IF ARRAY(SELECT opens_at FROM public.product_openings WHERE facility_id=facility) <> ARRAY['2031-01-01 02:00+09'::timestamptz] THEN
        RAISE EXCEPTION 'Expected one opening for the day';
    END IF;
    DELETE FROM public.product_openings WHERE facility_id=facility;

    FOREACH attempt IN ARRAY ARRAY[
        'DELETE FROM public.product_sales_rules', 'UPDATE public.product_sales_rules SET kind=kind',
        'UPDATE public.product_openings SET product_id=product_id', 'DELETE FROM public.product_schedule_changes',
        'UPDATE public.product_schedule_changes SET recorded_at=recorded_at', 'DELETE FROM public.product_rule_changes',
        'UPDATE public.product_rule_changes SET slot_minutes=1', 'DELETE FROM public.product_day_changes',
        'UPDATE public.product_day_changes SET opens_minute=1',
        'INSERT INTO public.product_schedule_changes(facility_id, product_id, revision, user_id, recorded_at) SELECT facility_id, product_id, 2, user_id, recorded_at FROM public.product_schedule_changes'
    ] LOOP
        BEGIN
            EXECUTE attempt;
            RAISE EXCEPTION 'Expected a refusal: %', attempt;
        EXCEPTION WHEN insufficient_privilege THEN NULL;
        END;
    END LOOP;

    FOR expected IN SELECT * FROM (VALUES
        (format('INSERT INTO public.product_schedule_changes(facility_id,product_id,revision,user_id) VALUES (%L,%L,1,%L)', facility, product, manager), 'product_schedule_changes_pkey'),
        (format('INSERT INTO public.product_schedule_changes(facility_id,product_id,revision,user_id) VALUES (%L,%L,0,%L)', facility, product, manager), 'product_schedule_change_valid'),
        (format('INSERT INTO public.product_schedule_changes(facility_id,product_id,revision,user_id) VALUES (%L,%L,1,%L)', other, product, manager), 'product_schedule_change_product_fk'),
        (format('INSERT INTO public.product_rule_changes(facility_id,product_id,revision,previously_set) VALUES (%L,%L,2,false)', facility, product), 'product_rule_change_fk'),
        (format('INSERT INTO public.product_rule_changes(facility_id,product_id,revision,previously_set) VALUES (%L,%L,2,true)', facility, product), 'product_rule_change_differs'),
        (format('INSERT INTO public.product_rule_changes(facility_id,product_id,revision,previously_set,previous_slot_minutes,slot_minutes) VALUES (%L,%L,2,false,30,60)', facility, product), 'product_rule_change_previous_valid'),
        (format('INSERT INTO public.product_day_changes(facility_id,product_id,revision,day,opens_minute,closes_minute) VALUES (%L,%L,2,%L,1,2)', facility, product, '2031-01-02'), 'product_day_change_fk'),
        (format('INSERT INTO public.product_day_changes(facility_id,product_id,revision,day,opens_minute,closes_minute) VALUES (%L,%L,1,%L,1,2)', facility, product, '2031-01-01'), 'product_day_changes_pkey'),
        (format('INSERT INTO public.product_day_changes(facility_id,product_id,revision,day) VALUES (%L,%L,1,%L)', facility, product, '2031-01-02'), 'product_day_change_differs'),
        (format('INSERT INTO public.product_day_changes(facility_id,product_id,revision,day,opens_minute) VALUES (%L,%L,1,%L,1)', facility, product, '2031-01-02'), 'product_day_change_valid'),
        (format('INSERT INTO public.product_day_changes(facility_id,product_id,revision,day,opens_minute,closes_minute) VALUES (%L,%L,1,%L,2,2)', facility, product, '2031-01-02'), 'product_day_change_valid'),
        (format('INSERT INTO public.product_day_changes(facility_id,product_id,revision,day,previous_closes_minute) VALUES (%L,%L,1,%L,1441)', facility, product, '2031-01-02'), 'product_day_change_previous_valid')
    ) AS v(statement, name) LOOP
        BEGIN
            EXECUTE expected.statement;
            RAISE EXCEPTION 'Unexpected change: %', expected.statement;
        EXCEPTION WHEN unique_violation OR check_violation OR foreign_key_violation THEN
            GET STACKED DIAGNOSTICS violated = CONSTRAINT_NAME;
            IF violated <> expected.name THEN RAISE EXCEPTION 'Expected %, got %', expected.name, violated; END IF;
        END;
    END LOOP;
END $$;

ROLLBACK;
