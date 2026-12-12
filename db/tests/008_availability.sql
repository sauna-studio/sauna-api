BEGIN;
SET LOCAL statement_timeout='5s';
SET LOCAL TIME ZONE 'America/Los_Angeles';
DO $$ BEGIN
    IF session_user <> 'sauna_app' OR current_user <> 'sauna_app' THEN
        RAISE EXCEPTION 'Restricted availability fixture connection required';
    END IF;
END $$;

CREATE FUNCTION pg_temp.expect_availability_failure(statement text, expected_state text, expected_constraint text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual_constraint text;
BEGIN
    BEGIN EXECUTE statement;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS actual_constraint=CONSTRAINT_NAME;
        IF SQLSTATE <> expected_state OR actual_constraint <> expected_constraint THEN
            RAISE EXCEPTION 'Unexpected rejection: state %, constraint %', SQLSTATE,actual_constraint;
        END IF;
        RETURN;
    END;
    RAISE EXCEPTION 'Availability constraint % did not reject invalid input',expected_constraint;
END $$;

INSERT INTO public.facilities(id,name,time_zone) VALUES
    ('80000000-0000-0000-0000-000000000001','Synthetic A','Asia/Tokyo'),
    ('80000000-0000-0000-0000-000000000002','Synthetic B','Asia/Tokyo');
INSERT INTO public.products(facility_id,id,kind,name,currency,unit_price_minor)
SELECT '80000000-0000-0000-0000-000000000001',gen_random_uuid(),kind,'Synthetic product','JPY',0
FROM unnest(ARRAY['private_sauna','shared_sauna','day_tent','overnight_tent']) AS t(kind);
INSERT INTO public.product_offerings
SELECT facility_id,id,kind,4,1,2880,
       CASE WHEN kind='overnight_tent' THEN 1 ELSE 0 END,CASE WHEN kind='overnight_tent' THEN 2 ELSE 0 END
FROM public.products WHERE facility_id='80000000-0000-0000-0000-000000000001';
INSERT INTO public.product_sales_rules
SELECT facility_id,product_id,kind,CASE WHEN kind IN ('private_sauna','shared_sauna') THEN 60 END,
       CASE WHEN kind='overnight_tent' THEN 1439 END,CASE WHEN kind='overnight_tent' THEN 0 END
FROM public.product_offerings WHERE facility_id='80000000-0000-0000-0000-000000000001';
SELECT pg_temp.expect_availability_failure($q$UPDATE public.product_sales_rules SET slot_minutes=NULL WHERE kind='private_sauna'$q$,'23514','sales_rule_times_valid');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.product_sales_rules SET slot_minutes=0 WHERE kind='shared_sauna'$q$,'23514','sales_rule_times_valid');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.product_sales_rules SET slot_minutes=60 WHERE kind='day_tent'$q$,'23514','sales_rule_times_valid');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.product_sales_rules SET check_in_minute=NULL WHERE kind='overnight_tent'$q$,'23514','sales_rule_times_valid');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.product_sales_rules SET check_out_minute=1440 WHERE kind='overnight_tent'$q$,'23514','sales_rule_times_valid');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.product_sales_rules SET kind='shared_sauna' WHERE kind='private_sauna'$q$,'23503','sales_rule_offering_fk');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.product_sales_rules SET facility_id='80000000-0000-0000-0000-000000000002'$q$,'23503','sales_rule_offering_fk');

-- Adjacent days are distinct in Tokyo even if the connection sees one US date.
INSERT INTO public.product_openings
SELECT facility_id,product_id,'2030-01-01 20:00+09','2030-01-02 00:00+09' FROM public.product_sales_rules;
INSERT INTO public.product_openings
SELECT facility_id,product_id,'2030-01-02 00:00+09','2030-01-02 03:00+09' FROM public.product_sales_rules;
SELECT pg_temp.expect_availability_failure($q$INSERT INTO public.product_openings SELECT facility_id,product_id,'2030-01-01 09:00+09','2030-01-01 10:00+09' FROM public.product_sales_rules$q$,'23505','product_opening_one_per_day');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.product_openings SET closes_at=opens_at$q$,'23514','product_opening_hours_valid');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.product_openings SET closes_at='2030-01-02 00:01+09' WHERE opens_at='2030-01-01 20:00+09'$q$,'23514','product_opening_hours_valid');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.product_openings SET opens_at=opens_at+interval '1 second'$q$,'23514','product_opening_hours_valid');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.product_openings SET closes_at=closes_at-interval '1 microsecond'$q$,'23514','product_opening_hours_valid');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.product_openings SET facility_id='80000000-0000-0000-0000-000000000002'$q$,'23503','product_opening_rule_fk');

INSERT INTO public.inventory_resources(facility_id,kind,name,capacity)
VALUES ('80000000-0000-0000-0000-000000000001','sauna','Synthetic resource',2);
INSERT INTO public.inventory_product_resources
SELECT r.facility_id,o.product_id,o.kind,r.id,r.kind
FROM public.inventory_resources r JOIN public.product_offerings o ON r.facility_id=o.facility_id
WHERE o.kind='private_sauna';
INSERT INTO public.inventory_claims(facility_id,product_id,product_kind,resource_id,resource_capacity,starts_at,ends_at,seat_slots)
SELECT facility_id,product_id,product_kind,resource_id,2,'2030-01-01 20:00+09','2030-01-01 21:00+09','(,)'
FROM public.inventory_product_resources;
INSERT INTO public.inventory_hold_expirations
SELECT facility_id,id,'2030-01-01 19:30+09' FROM public.inventory_claims;
SELECT pg_temp.expect_availability_failure($q$UPDATE public.inventory_hold_expirations SET facility_id='80000000-0000-0000-0000-000000000002'$q$,'23503','inventory_hold_claim_fk');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.inventory_hold_expirations SET expires_at='infinity'$q$,'23514','inventory_hold_expiry_valid');
INSERT INTO public.inventory_blocks(facility_id,resource_id,starts_at,ends_at)
SELECT facility_id,id,'2030-01-01 21:00+09','2030-01-01 22:00+09' FROM public.inventory_resources;
INSERT INTO public.inventory_blocks(facility_id,starts_at,ends_at)
VALUES ('80000000-0000-0000-0000-000000000002','2030-01-01 20:00+09','2030-01-01 22:00+09');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.inventory_blocks SET facility_id='80000000-0000-0000-0000-000000000002' WHERE resource_id IS NOT NULL$q$,'23503','inventory_block_resource_fk');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.inventory_blocks SET starts_at=ends_at$q$,'23514','inventory_block_period_valid');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.inventory_blocks SET ends_at='infinity'$q$,'23514','inventory_block_period_valid');
SELECT pg_temp.expect_availability_failure($q$UPDATE public.inventory_blocks SET released_at='infinity'$q$,'23514','inventory_block_release_valid');
ROLLBACK;
