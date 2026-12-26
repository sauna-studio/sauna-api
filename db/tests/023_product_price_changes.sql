BEGIN;

DO $$
DECLARE
    facility uuid := '25000000-0000-4000-8000-000000000001';
    other uuid := '25000000-0000-4000-8000-000000000002';
    product uuid := '25000000-0000-4000-8000-000000000003';
    manager uuid := '25000000-0000-4000-8000-000000000004';
    target regclass := 'public.product_price_changes';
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
          <> ARRAY['facility_id', 'product_id', 'revision', 'user_id', 'currency', 'previous_minor', 'price_minor'] THEN
        RAISE EXCEPTION 'Price changes must be append-only';
    END IF;

    INSERT INTO public.facilities(id, name, time_zone) VALUES
        (facility, 'Synthetic A', 'Asia/Tokyo'), (other, 'Synthetic B', 'Asia/Tokyo');
    INSERT INTO public.users(id) VALUES (manager);
    INSERT INTO public.products(facility_id, id, kind, name, currency, unit_price_minor)
        VALUES (facility, product, 'private_sauna', 'Synthetic', 'JPY', 100);
    INSERT INTO public.product_price_changes(facility_id, product_id, revision, user_id, currency, previous_minor, price_minor)
        VALUES (facility, product, 1, manager, 'JPY', 100, 0), (facility, product, 2, manager, 'JPY', 0, 1000000000);

    FOR bad IN SELECT * FROM (VALUES
        (facility, 1, 'JPY', 0::bigint, 1::bigint, 'product_price_changes_pkey'),
        (facility, 0, 'JPY', 0, 1, 'product_price_change_revision_valid'),
        (facility, 3, 'yen', 0, 1, 'product_price_change_currency_valid'),
        (facility, 3, 'JPY', 5, 5, 'product_price_change_amount_valid'),
        (facility, 3, 'JPY', 0, 1000000001, 'product_price_change_amount_valid'),
        (facility, 3, 'JPY', -1, 1, 'product_price_change_amount_valid'),
        (facility, 3, 'JPY', 1, -1, 'product_price_change_amount_valid'),
        (other, 1, 'JPY', 100, 200, 'product_price_change_product_fk')
    ) AS v(place, revision, currency, previous, price, expected) LOOP
        BEGIN
            INSERT INTO public.product_price_changes(facility_id, product_id, revision, user_id, currency, previous_minor, price_minor)
                VALUES (bad.place, product, bad.revision, manager, bad.currency, bad.previous, bad.price);
            RAISE EXCEPTION 'Unexpected price change';
        EXCEPTION WHEN unique_violation OR check_violation OR foreign_key_violation THEN
            GET STACKED DIAGNOSTICS violated = CONSTRAINT_NAME;
            IF violated <> bad.expected THEN RAISE EXCEPTION 'Expected %, got %', bad.expected, violated; END IF;
        END;
    END LOOP;
END $$;

ROLLBACK;
