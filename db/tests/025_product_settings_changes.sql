BEGIN;

DO $$
DECLARE
    facility uuid := '27000000-0000-4000-8000-000000000001';
    other uuid := '27000000-0000-4000-8000-000000000002';
    product uuid := '27000000-0000-4000-8000-000000000003';
    manager uuid := '27000000-0000-4000-8000-000000000004';
    target regclass := 'public.product_settings_changes';
    bad record;
    violated text;
BEGIN
    IF session_user <> 'sauna_app' OR current_user <> session_user THEN
        RAISE EXCEPTION 'Expected application login';
    END IF;
    IF NOT has_table_privilege(target, 'SELECT')
       OR has_table_privilege(target, 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
       OR has_any_column_privilege(target, 'UPDATE,REFERENCES')
       OR ARRAY(SELECT attname::text FROM pg_attribute WHERE attrelid=target AND attnum > 0
                AND has_column_privilege(target, attnum, 'INSERT') ORDER BY attnum)
          <> string_to_array('facility_id,product_id,revision,user_id,kind,previous_name,name,previous_published,published,previous_capacity,previous_minimum_duration_minutes,previous_maximum_duration_minutes,previous_minimum_nights,previous_maximum_nights,capacity,minimum_duration_minutes,maximum_duration_minutes,minimum_nights,maximum_nights', ',') THEN
        RAISE EXCEPTION 'Settings changes must be append-only';
    END IF;

    INSERT INTO public.facilities(id, name, time_zone) VALUES
        (facility, 'Synthetic A', 'Asia/Tokyo'), (other, 'Synthetic B', 'Asia/Tokyo');
    INSERT INTO public.users(id) VALUES (manager);
    INSERT INTO public.products(facility_id, id, kind, name, currency, unit_price_minor)
        VALUES (facility, product, 'private_sauna', 'Synthetic', 'JPY', 100);
    -- The first conditions, a rename of a product without any, and one with a stray publication mark.
    INSERT INTO public.product_settings_changes(facility_id, product_id, revision, user_id, kind, previous_name, name, previous_published, published, previous_capacity, previous_minimum_duration_minutes, previous_maximum_duration_minutes, previous_minimum_nights, previous_maximum_nights, capacity, minimum_duration_minutes, maximum_duration_minutes, minimum_nights, maximum_nights) VALUES
        (facility, product, 1, manager, 'private_sauna', 'A', 'B', false, false, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL),
        (facility, product, 2, manager, 'private_sauna', 'B', 'B', false, true, NULL, NULL, NULL, NULL, NULL, 6, 60, 120, 0, 0),
        (facility, product, 3, manager, 'private_sauna', 'B', 'C', true, true, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);

    FOR bad IN SELECT * FROM (VALUES
        (facility, 1, 'private_sauna', 'A', false, false, NULL::integer[], NULL::integer[], 'product_settings_changes_pkey'),
        (facility, 0, 'private_sauna', 'A', false, false, NULL, NULL, 'product_settings_change_revision_valid'),
        (other, 1, 'private_sauna', 'A', false, false, NULL, NULL, 'product_settings_change_product_fk'),
        (facility, 4, 'day_tent', 'A', false, false, NULL, NULL, 'product_settings_change_product_fk'),
        (facility, 4, 'private_sauna', '  ', false, false, NULL, NULL, 'product_settings_change_name_valid'),
        (facility, 4, 'private_sauna', repeat('a', 201), false, false, NULL, NULL, 'product_settings_change_name_valid'),
        (facility, 4, 'private_sauna', 'Synthetic', false, false, NULL, NULL, 'product_settings_change_differs'),
        (facility, 4, 'private_sauna', 'Synthetic', false, false, ARRAY[6,60,120,0,0], ARRAY[6,60,120,0,0], 'product_settings_change_differs'),
        (facility, 4, 'private_sauna', 'Synthetic', false, true, NULL, NULL, 'product_settings_change_published_valid'),
        (facility, 4, 'private_sauna', 'A', false, false, ARRAY[6,60,120,0,0], NULL, 'product_settings_change_conditions_complete'),
        (facility, 4, 'private_sauna', 'A', false, false, NULL, ARRAY[6,60,120,0], 'product_settings_change_conditions_complete'),
        (facility, 4, 'private_sauna', 'A', false, false, ARRAY[6], ARRAY[6,60,120,0,0], 'product_settings_change_previous_complete'),
        (facility, 4, 'private_sauna', 'A', false, false, NULL, ARRAY[0,60,120,0,0], 'product_settings_change_conditions_valid'),
        (facility, 4, 'private_sauna', 'A', false, false, NULL, ARRAY[6,121,120,0,0], 'product_settings_change_conditions_valid'),
        (facility, 4, 'private_sauna', 'A', false, false, NULL, ARRAY[6,60,120,1,1], 'product_settings_change_conditions_valid')
    ) AS v(place, revision, kind, name, was_published, published, old, new, expected) LOOP
        BEGIN
            INSERT INTO public.product_settings_changes(facility_id, product_id, revision, user_id, kind, previous_name, name, previous_published, published, previous_capacity, previous_minimum_duration_minutes, previous_maximum_duration_minutes, previous_minimum_nights, previous_maximum_nights, capacity, minimum_duration_minutes, maximum_duration_minutes, minimum_nights, maximum_nights)
                VALUES (bad.place, product, bad.revision, manager, bad.kind, 'Synthetic', bad.name, bad.was_published, bad.published,
                        bad.old[1], bad.old[2], bad.old[3], bad.old[4], bad.old[5], bad.new[1], bad.new[2], bad.new[3], bad.new[4], bad.new[5]);
            RAISE EXCEPTION 'Unexpected settings change';
        EXCEPTION WHEN unique_violation OR check_violation OR foreign_key_violation THEN
            GET STACKED DIAGNOSTICS violated = CONSTRAINT_NAME;
            IF violated <> bad.expected THEN RAISE EXCEPTION 'Expected %, got %', bad.expected, violated; END IF;
        END;
    END LOOP;
END $$;

ROLLBACK;
