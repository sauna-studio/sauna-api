BEGIN;

DO $$
DECLARE
    facility uuid := '24400000-0000-4000-8000-000000000001';
    other uuid := '24400000-0000-4000-8000-000000000002';
    manager uuid := '24400000-0000-4000-8000-000000000003';
    block uuid := '24400000-0000-4000-8000-000000000004';
    second uuid := '24400000-0000-4000-8000-000000000005';
    request uuid := '24400000-0000-4000-8000-000000000006';
    ended timestamptz;
    relation regclass;
    bad record;
    violated text;
BEGIN
    IF session_user <> 'sauna_app' OR current_user <> session_user THEN
        RAISE EXCEPTION 'Expected application login';
    END IF;
    FOREACH relation IN ARRAY ARRAY['public.inventory_blocks', 'public.inventory_block_registrations',
                                    'public.inventory_block_releases']::regclass[] LOOP
        IF NOT has_table_privilege(relation, 'SELECT')
           OR has_table_privilege(relation, 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN') THEN
            RAISE EXCEPTION 'Unexpected table privileges for block records';
        END IF;
    END LOOP;
    IF ARRAY(SELECT format('%s.%s:%s', c.relname, a.attname, p.name)
             FROM pg_attribute a JOIN pg_class c ON c.oid=a.attrelid
             CROSS JOIN (VALUES ('INSERT'), ('UPDATE')) AS p(name)
             WHERE c.oid IN ('public.inventory_blocks'::regclass, 'public.inventory_block_registrations'::regclass,
                             'public.inventory_block_releases'::regclass)
               AND a.attnum > 0 AND NOT a.attisdropped AND has_column_privilege(c.oid, a.attnum, p.name)
             ORDER BY c.relname, p.name, a.attnum)
       <> ARRAY['inventory_block_registrations.facility_id:INSERT', 'inventory_block_registrations.block_id:INSERT',
                'inventory_block_registrations.request_id:INSERT', 'inventory_block_registrations.user_id:INSERT',
                'inventory_block_registrations.reason:INSERT', 'inventory_block_releases.facility_id:INSERT',
                'inventory_block_releases.block_id:INSERT', 'inventory_block_releases.released_at:INSERT',
                'inventory_block_releases.user_id:INSERT', 'inventory_blocks.facility_id:INSERT',
                'inventory_blocks.id:INSERT', 'inventory_blocks.resource_id:INSERT', 'inventory_blocks.starts_at:INSERT',
                'inventory_blocks.ends_at:INSERT', 'inventory_blocks.released_at:UPDATE'] THEN
        RAISE EXCEPTION 'Unexpected column privileges for block records';
    END IF;

    INSERT INTO public.facilities(id, name, time_zone) VALUES
        (facility, 'Synthetic A', 'Asia/Tokyo'), (other, 'Synthetic B', 'Asia/Tokyo');
    INSERT INTO public.users(id) VALUES (manager);
    INSERT INTO public.inventory_blocks(facility_id, id, starts_at, ends_at) VALUES
        (facility, block, '2100-01-01Z', '2100-01-02Z'), (facility, second, '2100-01-01Z', '2100-01-02Z');
    INSERT INTO public.inventory_block_registrations(facility_id, block_id, request_id, user_id, reason)
        VALUES (facility, block, request, manager, 'flood');
    UPDATE public.inventory_blocks SET released_at=clock_timestamp() WHERE facility_id=facility AND id=block
        RETURNING released_at INTO ended;

    FOR bad IN SELECT * FROM (VALUES
        ('registration', facility, second, request, 'flood', NULL::timestamptz, 'inventory_block_request_unique'),
        ('registration', facility, second, gen_random_uuid(), 'party', NULL, 'inventory_block_reason_valid'),
        ('registration', other, second, gen_random_uuid(), 'flood', NULL, 'inventory_block_registration_fk'),
        ('registration', facility, block, gen_random_uuid(), 'flood', NULL, 'inventory_block_registrations_pkey'),
        ('release', facility, second, NULL, NULL, ended, 'inventory_block_release_fk'),
        ('release', facility, block, NULL, NULL, ended + interval '1 microsecond', 'inventory_block_release_fk'),
        ('release', other, block, NULL, NULL, ended, 'inventory_block_release_fk')
    ) AS v(kind, place, target, key, reason, instant, expected) LOOP
        BEGIN
            IF bad.kind = 'registration' THEN
                INSERT INTO public.inventory_block_registrations(facility_id, block_id, request_id, user_id, reason)
                    VALUES (bad.place, bad.target, bad.key, manager, bad.reason);
            ELSE
                INSERT INTO public.inventory_block_releases(facility_id, block_id, released_at, user_id)
                    VALUES (bad.place, bad.target, bad.instant, manager);
            END IF;
            RAISE EXCEPTION 'Unexpected block record';
        EXCEPTION WHEN integrity_constraint_violation OR unique_violation OR check_violation OR foreign_key_violation THEN
            GET STACKED DIAGNOSTICS violated = CONSTRAINT_NAME;
            IF violated <> bad.expected THEN RAISE EXCEPTION 'Expected %, got %', bad.expected, violated; END IF;
        END;
    END LOOP;

    INSERT INTO public.inventory_block_releases(facility_id, block_id, released_at, user_id)
        VALUES (facility, block, ended, manager);
    FOREACH ended IN ARRAY ARRAY[NULL, clock_timestamp()]::timestamptz[] LOOP
        BEGIN
            UPDATE public.inventory_blocks SET released_at=ended WHERE facility_id=facility AND id=block;
            RAISE EXCEPTION 'A recorded release must not change';
        EXCEPTION WHEN foreign_key_violation THEN NULL;
        END;
    END LOOP;
END $$;

ROLLBACK;
