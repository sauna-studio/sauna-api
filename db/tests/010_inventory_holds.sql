BEGIN;
SET LOCAL statement_timeout = '5s';

DO $$
DECLARE relation regclass;
BEGIN
    IF session_user <> 'sauna_app' OR current_user <> 'sauna_app' THEN
        RAISE EXCEPTION 'Restricted hold fixture connection required';
    END IF;
    FOREACH relation IN ARRAY ARRAY['public.inventory_holds', 'public.inventory_hold_claims',
                                     'public.inventory_hold_expirations']::regclass[] LOOP
        IF NOT has_table_privilege(relation, 'SELECT') OR NOT has_table_privilege(relation, 'INSERT')
            OR has_table_privilege(relation, 'UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
            OR EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid=relation AND attnum>0 AND NOT attisdropped
                       AND has_column_privilege(relation,attnum,'UPDATE') IS DISTINCT FROM
                           (relation='public.inventory_holds'::regclass AND attname='state')) THEN
            RAISE EXCEPTION 'Unexpected hold privileges for %', relation;
        END IF;
    END LOOP;
END $$;

CREATE FUNCTION pg_temp.reject_hold(base_row public.inventory_holds, changes jsonb, expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    INSERT INTO public.inventory_holds SELECT * FROM jsonb_populate_record(base_row, changes);
    RAISE EXCEPTION 'Invalid hold accepted for %', expected;
EXCEPTION WHEN check_violation OR foreign_key_violation OR unique_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF actual <> expected THEN RAISE EXCEPTION 'Expected %, got %', expected, actual; END IF;
END $$;

CREATE FUNCTION pg_temp.reject_hold_claim(base_row public.inventory_hold_claims, changes jsonb, expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    INSERT INTO public.inventory_hold_claims SELECT * FROM jsonb_populate_record(base_row, changes);
    RAISE EXCEPTION 'Invalid hold claim accepted for %', expected;
EXCEPTION WHEN foreign_key_violation OR unique_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF actual <> expected THEN RAISE EXCEPTION 'Expected %, got %', expected, actual; END IF;
END $$;

DO $$
DECLARE
    a uuid := gen_random_uuid();
    b uuid := gen_random_uuid();
    customer uuid := gen_random_uuid();
    other_customer uuid := gen_random_uuid();
    first_quote uuid := gen_random_uuid();
    other_quote uuid := gen_random_uuid();
    product uuid := gen_random_uuid();
    resource uuid := gen_random_uuid();
    claim uuid := gen_random_uuid();
    other_claim uuid := gen_random_uuid();
    site uuid;
    entry public.inventory_holds;
    candidate public.inventory_holds;
    link public.inventory_hold_claims;
BEGIN
    INSERT INTO public.users(id) VALUES (customer), (other_customer);
    FOREACH site IN ARRAY ARRAY[a,b] LOOP
        INSERT INTO public.facilities(id, name, time_zone) VALUES (site, 'Synthetic', 'Asia/Tokyo');
        INSERT INTO public.products(facility_id, id, kind, name, currency, unit_price_minor)
            VALUES (site, product, 'shared_sauna', 'Shared', 'JPY', 100);
        INSERT INTO public.product_offerings VALUES (site, product, 'shared_sauna', 2, 60, 120, 0, 0);
        INSERT INTO public.inventory_resources(facility_id, id, kind, name, capacity, enabled)
            VALUES (site, resource, 'sauna', 'Sauna', 2, true);
        INSERT INTO public.inventory_product_resources VALUES (site, product, 'shared_sauna', resource, 'sauna');
        INSERT INTO public.inventory_claims(facility_id, id, product_id, product_kind, resource_id, resource_capacity, starts_at, ends_at, seat_slots)
            VALUES (site, CASE WHEN site=a THEN claim ELSE other_claim END, product, 'shared_sauna', resource, 2,
                    '2030-01-01 09:00+09', '2030-01-01 10:00+09', '[0,1)');
    END LOOP;
    INSERT INTO public.cart_quotes VALUES
        (a, first_quote, customer, 'JPY', 100, '2030-01-01 08:00+09', '2030-01-01 08:15+09'),
        (a, other_quote, customer, 'JPY', 100, '2030-01-01 08:00+09', '2030-01-01 08:15+09');
    INSERT INTO public.cart_quote_items
        SELECT facility_id,id,0,product,'shared_sauna','2030-01-01 09:00+09','2030-01-01 10:00+09',1,0,100,1,100
        FROM public.cart_quotes WHERE facility_id=a;
    entry := (a, gen_random_uuid(), customer, first_quote, gen_random_uuid(),
              '2030-01-01 08:01+09', '2030-01-01 08:06+09', 'held');
    PERFORM pg_temp.reject_hold(entry, jsonb_build_object('user_id', other_customer), 'inventory_holds_owner_fk');
    PERFORM pg_temp.reject_hold(entry, jsonb_build_object('facility_id', b), 'inventory_holds_owner_fk');
    PERFORM pg_temp.reject_hold(entry, jsonb_build_object('expires_at', entry.created_at), 'inventory_holds_time_valid');
    PERFORM pg_temp.reject_hold(entry, '{"expires_at":"infinity"}', 'inventory_holds_time_valid');
    PERFORM pg_temp.reject_hold(entry, '{"state":"unknown"}', 'inventory_holds_state_valid');
    INSERT INTO public.inventory_holds SELECT entry.*;
    candidate := (a, gen_random_uuid(), customer, other_quote, gen_random_uuid(),
                  entry.created_at, entry.expires_at, 'held');
    PERFORM pg_temp.reject_hold(candidate, '{}', 'inventory_holds_active_user_idx');
    PERFORM pg_temp.reject_hold(candidate, '{"state":"pending_payment"}', 'inventory_holds_active_user_idx');

    link := (a, entry.id, first_quote, 0, claim);
    PERFORM pg_temp.reject_hold_claim(link, jsonb_build_object('quote_id', other_quote), 'hold_claims_hold_fk');
    PERFORM pg_temp.reject_hold_claim(link, '{"position":1}', 'hold_claims_item_fk');
    PERFORM pg_temp.reject_hold_claim(link, jsonb_build_object('claim_id', other_claim), 'hold_claims_claim_fk');
    INSERT INTO public.inventory_hold_claims SELECT link.*;
    PERFORM pg_temp.reject_hold_claim(link, '{}', 'inventory_hold_claims_pkey');
    INSERT INTO public.inventory_hold_expirations VALUES (a, claim, entry.expires_at);
    UPDATE public.inventory_holds SET state='expired' WHERE facility_id=a AND id=entry.id AND state='held';
    IF NOT FOUND THEN RAISE EXCEPTION 'Could not update the held state'; END IF;

    -- Once inactive, the original hold blocks only reuse of its request or quote.
    PERFORM pg_temp.reject_hold(entry, jsonb_build_object('id',gen_random_uuid(),'quote_id',other_quote), 'inventory_holds_request_unique');
    PERFORM pg_temp.reject_hold(entry, jsonb_build_object('id',gen_random_uuid(),'request_id',gen_random_uuid()), 'inventory_holds_quote_unique');
    INSERT INTO public.inventory_holds SELECT candidate.*;
    UPDATE public.inventory_holds SET state='pending_payment' WHERE facility_id=a AND id=candidate.id;
    INSERT INTO public.cart_quotes VALUES
        (b, other_quote, customer, 'JPY', 100, '2030-01-01 08:00+09', '2030-01-01 08:15+09'),
        (a, gen_random_uuid(), other_customer, 'JPY', 100, '2030-01-01 08:00+09', '2030-01-01 08:15+09');
    INSERT INTO public.inventory_holds (facility_id, user_id, quote_id, request_id, created_at, expires_at)
        SELECT facility_id, user_id, id, candidate.request_id, entry.created_at, entry.expires_at
        FROM public.cart_quotes
        WHERE (facility_id=b AND user_id=customer) OR (facility_id=a AND user_id=other_customer);
    candidate.id := gen_random_uuid();
    candidate.request_id := gen_random_uuid();
    candidate.quote_id := gen_random_uuid();
    candidate.state := 'held';
    INSERT INTO public.cart_quotes VALUES
        (a, candidate.quote_id, customer, 'JPY', 100, '2030-01-01 08:00+09', '2030-01-01 08:15+09');
    PERFORM pg_temp.reject_hold(candidate, '{}', 'inventory_holds_active_user_idx');
END $$;
ROLLBACK;
