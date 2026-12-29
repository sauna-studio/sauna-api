BEGIN;

DO $$
DECLARE
    facility uuid := '27000000-0000-4000-8000-000000000001';
    other uuid := '27000000-0000-4000-8000-000000000002';
    person uuid := '27000000-0000-4000-8000-000000000003';
    booking uuid := '27000000-0000-4000-8000-000000000010';
    quiet uuid := '27000000-0000-4000-8000-000000000011';
    request uuid := '27000000-0000-4000-8000-000000000020';
    t0 timestamptz := '2100-01-01 00:00:00.123456+00';
    rights record;
    bad record;
    violated text;
BEGIN
    IF session_user <> 'sauna_app' OR current_user <> session_user THEN
        RAISE EXCEPTION 'Expected application login';
    END IF;
    FOR rights IN SELECT * FROM (VALUES
        ('public.booking_conversations'::regclass, ARRAY['facility_id','reservation_id'],
            ARRAY['last_number','last_customer_number','handled_number','last_message_at','dismissed_by','dismissed_at']),
        ('public.booking_messages', ARRAY['facility_id','reservation_id','number','request_id','sender_id','from_customer',
            'body','sent_at'], ARRAY[]::text[])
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
    INSERT INTO public.users(id) VALUES (person);
    INSERT INTO public.reservations(facility_id, id, user_id, currency, total_minor) VALUES
        (facility, booking, person, 'JPY', 0), (facility, quiet, person, 'JPY', 0);
    INSERT INTO public.booking_conversations(facility_id, reservation_id) VALUES (facility, booking);
    BEGIN
        INSERT INTO public.booking_conversations(facility_id, reservation_id) VALUES (other, booking);
        RAISE EXCEPTION 'Unexpected conversation of another facility';
    EXCEPTION WHEN foreign_key_violation THEN NULL;
    END;

    UPDATE public.booking_conversations SET last_number=2, last_customer_number=1, handled_number=2 WHERE reservation_id=booking;
    FOR bad IN SELECT * FROM (VALUES
        (2, 3, 0, NULL::uuid, NULL::timestamptz, 'booking_conversation_numbers_valid'),
        (2, 1, 3, NULL, NULL, 'booking_conversation_numbers_valid'),
        (2, -1, 0, NULL, NULL, 'booking_conversation_numbers_valid'),
        (2, 1, -1, NULL, NULL, 'booking_conversation_numbers_valid'),
        (2, 1, 1, person, NULL, 'booking_conversation_times_valid'),
        (2, 1, 1, NULL, t0, 'booking_conversation_times_valid'),
        (2, 1, 1, person, 'infinity', 'booking_conversation_times_valid')
    ) AS v(latest, customer, handled, marked_by, marked_at, expected) LOOP
        BEGIN
            UPDATE public.booking_conversations SET last_number=bad.latest, last_customer_number=bad.customer,
                handled_number=bad.handled, dismissed_by=bad.marked_by, dismissed_at=bad.marked_at WHERE reservation_id=booking;
            RAISE EXCEPTION 'Unexpected summary, expected %', bad.expected;
        EXCEPTION WHEN check_violation THEN
            GET STACKED DIAGNOSTICS violated = CONSTRAINT_NAME;
            IF violated <> bad.expected THEN RAISE EXCEPTION 'Expected %, got %', bad.expected, violated; END IF;
        END;
    END LOOP;

    INSERT INTO public.booking_messages(facility_id, reservation_id, number, request_id, sender_id, from_customer, body, sent_at) VALUES
        (facility, booking, 1, request, person, true, repeat('川', 1000), t0),
        -- A joined emoji and line breaks are ordinary text.
        (facility, booking, 2, gen_random_uuid(), person, false, E'👨‍👩‍👧\n\nhttps://example.invalid', t0);
    FOR bad IN SELECT * FROM (VALUES
        (booking, 2, gen_random_uuid(), 'a', t0, 'booking_messages_pkey'),
        (booking, 3, request, 'a', t0, 'booking_message_request_unique'),
        (quiet, 1, gen_random_uuid(), 'a', t0, 'booking_message_conversation_fk'),
        (booking, 0, gen_random_uuid(), 'a', t0, 'booking_message_number_valid'),
        (booking, 3, gen_random_uuid(), 'a', 'infinity', 'booking_message_number_valid'),
        (booking, 3, gen_random_uuid(), '', t0, 'booking_message_body_valid'),
        (booking, 3, gen_random_uuid(), ' a', t0, 'booking_message_body_valid'),
        (booking, 3, gen_random_uuid(), E'a\tb', t0, 'booking_message_body_valid'),
        (booking, 3, gen_random_uuid(), E'a\r\nb', t0, 'booking_message_body_valid'),
        (booking, 3, gen_random_uuid(), repeat('川', 1001), t0, 'booking_message_body_valid')
    ) AS v(place, number, request, body, at, expected) LOOP
        BEGIN
            INSERT INTO public.booking_messages(facility_id, reservation_id, number, request_id, sender_id, from_customer, body, sent_at)
                VALUES (facility, bad.place, bad.number, bad.request, person, true, bad.body, bad.at);
            RAISE EXCEPTION 'Unexpected message, expected %', bad.expected;
        EXCEPTION WHEN unique_violation OR check_violation OR foreign_key_violation THEN
            GET STACKED DIAGNOSTICS violated = CONSTRAINT_NAME;
            IF violated <> bad.expected THEN RAISE EXCEPTION 'Expected %, got %', bad.expected, violated; END IF;
        END;
    END LOOP;
END
$$;

ROLLBACK;
