BEGIN;

DO $$
DECLARE
    facility uuid := '26000000-0000-4000-8000-000000000001';
    other uuid := '26000000-0000-4000-8000-000000000002';
    person uuid := '26000000-0000-4000-8000-000000000003';
    colleague uuid := '26000000-0000-4000-8000-000000000004';
    shift uuid := '26000000-0000-4000-8000-000000000010';
    t0 timestamptz := '2100-01-01 00:00:00+00';
    rights record;
    bad record;
    violated text;
BEGIN
    IF session_user <> 'sauna_app' OR current_user <> session_user THEN
        RAISE EXCEPTION 'Expected application login';
    END IF;
    FOR rights IN SELECT * FROM (VALUES
        ('public.facility_staff_names'::regclass, ARRAY['facility_id','user_id','name','updated_by'],
            ARRAY['name','revision','updated_by','updated_at']),
        ('public.staff_shifts', ARRAY['facility_id','id','user_id','kind','starts_at','ends_at','leave_category'],
            ARRAY['starts_at','ends_at','leave_category','cancelled_at']),
        ('public.staff_shift_changes', ARRAY['facility_id','shift_id','revision','request_id','user_id','starts_at','ends_at',
            'leave_category','cancelled'], ARRAY[]::text[])
    ) AS v(target, inserted, updated) LOOP
        IF NOT has_table_privilege(rights.target, 'SELECT')
           OR has_table_privilege(rights.target, 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
           OR has_any_column_privilege(rights.target, 'REFERENCES')
           OR ARRAY(SELECT attname::text FROM pg_attribute WHERE attrelid=rights.target AND attnum > 0
                    AND has_column_privilege(rights.target, attnum, 'INSERT') ORDER BY attnum) <> rights.inserted
           OR ARRAY(SELECT attname::text FROM pg_attribute WHERE attrelid=rights.target AND attnum > 0
                    AND has_column_privilege(rights.target, attnum, 'UPDATE') ORDER BY attnum) <> rights.updated THEN
            RAISE EXCEPTION 'Unexpected privileges on %', rights.target;
        END IF;
    END LOOP;

    INSERT INTO public.facilities(id, name, time_zone) VALUES
        (facility, 'Synthetic A', 'Asia/Tokyo'), (other, 'Synthetic B', 'Asia/Tokyo');
    INSERT INTO public.users(id) VALUES (person), (colleague);
    INSERT INTO public.facility_memberships(facility_id, user_id, role) VALUES
        (facility, person, 'manager'), (facility, colleague, 'staff'), (other, person, 'staff');

    INSERT INTO public.facility_staff_names(facility_id, user_id, name, updated_by) VALUES (facility, person, repeat('川', 40), person);
    FOR bad IN SELECT * FROM (VALUES
        (facility, '', 'facility_staff_name_valid'), (facility, ' a', 'facility_staff_name_valid'),
        (facility, repeat('川', 41), 'facility_staff_name_valid'), (facility, E'a\nb', 'facility_staff_name_valid'),
        (other, 'Name', 'facility_staff_name_member_fk')
    ) AS v(place, name, expected) LOOP
        BEGIN
            INSERT INTO public.facility_staff_names(facility_id, user_id, name, updated_by)
                VALUES (bad.place, colleague, bad.name, person);
            RAISE EXCEPTION 'Unexpected name %', bad.name;
        EXCEPTION WHEN check_violation OR foreign_key_violation THEN
            GET STACKED DIAGNOSTICS violated = CONSTRAINT_NAME;
            IF violated <> bad.expected THEN RAISE EXCEPTION 'Expected %, got %', bad.expected, violated; END IF;
        END;
    END LOOP;

    INSERT INTO public.staff_shifts(facility_id, id, user_id, kind, starts_at, ends_at)
        VALUES (facility, shift, person, 'work', t0, t0 + '24 hours');
    -- Adjacent entries, a colleague at the same time and the other facility are separate.
    INSERT INTO public.staff_shifts(facility_id, id, user_id, kind, starts_at, ends_at, leave_category) VALUES
        (facility, gen_random_uuid(), person, 'leave', t0 + '24 hours', t0 + '24 hours' + '93 days', 'paid'),
        (facility, gen_random_uuid(), colleague, 'work', t0, t0 + '1 hour', NULL),
        (other, gen_random_uuid(), person, 'work', t0, t0 + '1 hour', NULL);
    FOR bad IN SELECT * FROM (VALUES
        (facility, person, 'work', t0 + '23 hours', t0 + '24 hours', NULL, 'staff_shift_no_overlap'),
        (facility, person, 'leave', t0 - '1 hour'::interval, t0 + '1 minute', 'other', 'staff_shift_no_overlap'),
        (facility, colleague, 'work', t0 + '2 days', t0 + '3 days 1 minute', NULL, 'staff_shift_kind_valid'),
        (facility, colleague, 'leave', t0 + '2 days', t0 + '95 days 1 minute', 'paid', 'staff_shift_kind_valid'),
        (facility, colleague, 'leave', t0 + '2 days', t0 + '3 days', NULL, 'staff_shift_kind_valid'),
        (facility, colleague, 'leave', t0 + '2 days', t0 + '3 days', 'illness', 'staff_shift_kind_valid'),
        (facility, colleague, 'work', t0 + '2 days', t0 + '3 days', 'paid', 'staff_shift_kind_valid'),
        (facility, colleague, 'break', t0 + '2 days', t0 + '3 days', NULL, 'staff_shift_kind_valid'),
        (facility, colleague, 'work', t0 + '2 days', t0 + '2 days', NULL, 'staff_shift_period_valid'),
        (facility, colleague, 'work', t0 + '2 days 1 second', t0 + '3 days', NULL, 'staff_shift_minutes_valid'),
        (facility, colleague, 'work', t0 + '2 days', t0 + '2 days 90 seconds', NULL, 'staff_shift_minutes_valid'),
        (other, colleague, 'work', t0 + '2 days', t0 + '3 days', NULL, 'staff_shift_member_fk')
    ) AS v(place, who, kind, starts, ends, category, expected) LOOP
        BEGIN
            INSERT INTO public.staff_shifts(facility_id, id, user_id, kind, starts_at, ends_at, leave_category)
                VALUES (bad.place, gen_random_uuid(), bad.who, bad.kind, bad.starts, bad.ends, bad.category);
            RAISE EXCEPTION 'Unexpected entry, expected %', bad.expected;
        EXCEPTION WHEN exclusion_violation OR check_violation OR foreign_key_violation THEN
            GET STACKED DIAGNOSTICS violated = CONSTRAINT_NAME;
            IF violated <> bad.expected THEN RAISE EXCEPTION 'Expected %, got %', bad.expected, violated; END IF;
        END;
    END LOOP;

    INSERT INTO public.staff_shift_changes(facility_id, shift_id, revision, request_id, user_id, starts_at, ends_at, cancelled)
        VALUES (facility, shift, 1, shift, person, t0, t0 + '24 hours', false);
    FOR bad IN SELECT * FROM (VALUES
        (facility, 1, gen_random_uuid(), false, 'staff_shift_changes_pkey'),
        (facility, 2, gen_random_uuid(), false, 'staff_shift_change_valid'),
        (facility, 0, NULL::uuid, false, 'staff_shift_change_valid'),
        (other, 2, NULL, false, 'staff_shift_change_fk')
    ) AS v(place, revision, request, cancelled, expected) LOOP
        BEGIN
            INSERT INTO public.staff_shift_changes(facility_id, shift_id, revision, request_id, user_id, starts_at, ends_at, cancelled)
                VALUES (bad.place, shift, bad.revision, bad.request, person, t0, t0 + '1 hour', bad.cancelled);
            RAISE EXCEPTION 'Unexpected change, expected %', bad.expected;
        EXCEPTION WHEN unique_violation OR check_violation OR foreign_key_violation THEN
            GET STACKED DIAGNOSTICS violated = CONSTRAINT_NAME;
            IF violated <> bad.expected THEN RAISE EXCEPTION 'Expected %, got %', bad.expected, violated; END IF;
        END;
    END LOOP;

    BEGIN
        INSERT INTO public.staff_shift_changes(facility_id, shift_id, revision, user_id, starts_at, ends_at, leave_category, cancelled)
            VALUES (facility, shift, 2, person, t0, t0 + '1 hour', 'illness', false);
        RAISE EXCEPTION 'Unexpected category';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    INSERT INTO public.staff_shifts(facility_id, id, user_id, kind, starts_at, ends_at)
        VALUES (facility, colleague, colleague, 'work', t0 + '2 days', t0 + '3 days');
    BEGIN
        INSERT INTO public.staff_shift_changes(facility_id, shift_id, revision, request_id, user_id, starts_at, ends_at, cancelled)
            VALUES (facility, colleague, 1, shift, person, t0, t0 + '1 hour', false);
        RAISE EXCEPTION 'Unexpected request';
    EXCEPTION WHEN unique_violation THEN
        GET STACKED DIAGNOSTICS violated = CONSTRAINT_NAME;
        IF violated <> 'staff_shift_request_unique' THEN RAISE EXCEPTION 'Unexpected constraint %', violated; END IF;
    END;

    -- A cancelled entry frees the time.
    UPDATE public.staff_shifts SET cancelled_at = clock_timestamp() WHERE facility_id = facility AND id = shift;
    INSERT INTO public.staff_shifts(facility_id, id, user_id, kind, starts_at, ends_at)
        VALUES (facility, gen_random_uuid(), person, 'work', t0, t0 + '1 hour');
    BEGIN
        UPDATE public.staff_shifts SET cancelled_at = NULL WHERE facility_id = facility AND id = shift;
        RAISE EXCEPTION 'Unexpected restoration';
    EXCEPTION WHEN exclusion_violation THEN NULL;
    END;
END $$;

ROLLBACK;
