BEGIN;
SET LOCAL statement_timeout = '5s';
SET LOCAL TIME ZONE 'America/Los_Angeles';

DO $$
DECLARE relation regclass;
BEGIN
    IF session_user <> 'sauna_app' OR current_user <> 'sauna_app' THEN
        RAISE EXCEPTION 'Restricted quote fixture connection required';
    END IF;
    FOREACH relation IN ARRAY ARRAY['public.cart_quotes', 'public.cart_quote_items']::regclass[] LOOP
        IF NOT has_table_privilege(relation, 'SELECT') OR NOT has_table_privilege(relation, 'INSERT')
            OR has_table_privilege(relation, 'UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
            OR has_any_column_privilege(relation, 'UPDATE') THEN
            RAISE EXCEPTION 'Only SELECT and INSERT are allowed for %', relation;
        END IF;
    END LOOP;
END $$;

CREATE FUNCTION pg_temp.reject_quote_change(base_row public.cart_quotes, changes jsonb, expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    INSERT INTO public.cart_quotes SELECT * FROM jsonb_populate_record(base_row, changes);
    RAISE EXCEPTION 'Invalid quote accepted for %', expected;
EXCEPTION WHEN check_violation OR foreign_key_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF actual <> expected THEN RAISE EXCEPTION 'Expected %, got %', expected, actual; END IF;
END $$;

CREATE FUNCTION pg_temp.reject_item_change(base_row public.cart_quote_items, changes jsonb, expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    INSERT INTO public.cart_quote_items SELECT * FROM jsonb_populate_record(base_row, changes);
    RAISE EXCEPTION 'Invalid item accepted for %', expected;
EXCEPTION WHEN check_violation OR foreign_key_violation OR unique_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF actual <> expected THEN RAISE EXCEPTION 'Expected %, got %', expected, actual; END IF;
END $$;

DO $$
DECLARE
    first_facility uuid := gen_random_uuid();
    second_facility uuid := gen_random_uuid();
    customer uuid := gen_random_uuid();
    sauna uuid := gen_random_uuid();
    tent uuid := gen_random_uuid();
    quote public.cart_quotes;
    item public.cart_quote_items;
BEGIN
    INSERT INTO public.facilities(id, name, time_zone) VALUES
        (first_facility, 'Synthetic A', 'Asia/Tokyo'), (second_facility, 'Synthetic B', 'Asia/Tokyo');
    INSERT INTO public.users(id) VALUES (customer);
    INSERT INTO public.products(facility_id, id, kind, name, currency, unit_price_minor) VALUES
        (first_facility, sauna, 'shared_sauna', 'Synthetic A', 'JPY', 100),
        (second_facility, tent, 'day_tent', 'Synthetic B', 'JPY', 0);
    quote := (first_facility, gen_random_uuid(), customer, 'JPY', 400, '2030-01-01 08:00+09', '2030-01-01 08:05+09');
    PERFORM pg_temp.reject_quote_change(quote, jsonb_build_object('facility_id', gen_random_uuid()), 'cart_quotes_facility_fk');
    PERFORM pg_temp.reject_quote_change(quote, jsonb_build_object('user_id', gen_random_uuid()), 'cart_quotes_user_fk');
    PERFORM pg_temp.reject_quote_change(quote, '{"currency":"jpy"}', 'cart_quotes_currency_valid');
    PERFORM pg_temp.reject_quote_change(quote, '{"total_minor":-1}', 'cart_quotes_total_valid');
    PERFORM pg_temp.reject_quote_change(quote, '{"expires_at":"infinity"}', 'cart_quotes_lifetime_valid');
    PERFORM pg_temp.reject_quote_change(quote, jsonb_build_object('expires_at', quote.issued_at), 'cart_quotes_lifetime_valid');
    INSERT INTO public.cart_quotes SELECT quote.*;

    item := (first_facility, quote.id, 0, sauna, 'shared_sauna',
             '2030-01-01 09:00+09', '2030-01-01 11:00+09', 2, 0, 100, 4, 400);
    PERFORM pg_temp.reject_item_change(item, '{"position":-1}', 'cart_items_position_valid');
    PERFORM pg_temp.reject_item_change(item, '{"position":16}', 'cart_items_position_valid');
    PERFORM pg_temp.reject_item_change(item, '{"people":0}', 'cart_items_people_valid');
    PERFORM pg_temp.reject_item_change(item, '{"tents":1}', 'cart_items_tents_valid');
    PERFORM pg_temp.reject_item_change(item, '{"kind":"overnight_tent"}', 'cart_items_tents_valid');
    PERFORM pg_temp.reject_item_change(item, '{"kind":"day_tent","tents":-1}', 'cart_items_tents_valid');
    PERFORM pg_temp.reject_item_change(item, '{"kind":"other"}', 'cart_items_tents_valid');
    PERFORM pg_temp.reject_item_change(item, '{"units":0,"total_minor":0}', 'cart_items_total_valid');
    PERFORM pg_temp.reject_item_change(item, '{"unit_price_minor":-10,"total_minor":-40}', 'cart_items_total_valid');
    PERFORM pg_temp.reject_item_change(item, '{"total_minor":401}', 'cart_items_total_valid');
    PERFORM pg_temp.reject_item_change(item, '{"unit_price_minor":9223372036854775807}', 'cart_items_total_valid');
    PERFORM pg_temp.reject_item_change(item, '{"ends_at":"infinity"}', 'cart_items_period_valid');
    PERFORM pg_temp.reject_item_change(item, jsonb_build_object('ends_at', item.starts_at), 'cart_items_period_valid');
    PERFORM pg_temp.reject_item_change(item, jsonb_build_object('starts_at', item.starts_at + interval '1 second'), 'cart_items_period_valid');
    PERFORM pg_temp.reject_item_change(item, jsonb_build_object('ends_at', item.starts_at + interval '366 days 1 minute'), 'cart_items_period_valid');
    PERFORM pg_temp.reject_item_change(item, jsonb_build_object('product_id', tent, 'kind', 'day_tent', 'tents', 1), 'cart_items_product_fk');
    PERFORM pg_temp.reject_item_change(item, jsonb_build_object('facility_id', second_facility, 'product_id', tent, 'kind', 'day_tent', 'tents', 1), 'cart_items_quote_fk');
    INSERT INTO public.cart_quote_items SELECT item.*;
    PERFORM pg_temp.reject_item_change(item, '{}', 'cart_quote_items_pkey');

    -- The same product UUID in two facilities must resolve against the quoted facility.
    INSERT INTO public.products(facility_id, id, kind, name, currency, unit_price_minor)
        VALUES (first_facility, tent, 'day_tent', 'Synthetic C', 'JPY', 0);
    INSERT INTO public.cart_quote_items VALUES
        (first_facility, quote.id, 15, tent, 'day_tent', item.starts_at, item.ends_at, 2, 1, 0, 1, 0);
    IF (SELECT sum(total_minor) FROM public.cart_quote_items
        WHERE facility_id = first_facility AND quote_id = quote.id) IS DISTINCT FROM quote.total_minor THEN
        RAISE EXCEPTION 'Mixed quote totals differ';
    END IF;
END $$;
ROLLBACK;
