BEGIN;
SET LOCAL statement_timeout = '5s';

DO $$
DECLARE target regclass := 'public.checkout_attempts';
BEGIN
    IF session_user <> 'sauna_app' OR current_user <> 'sauna_app' THEN
        RAISE EXCEPTION 'Restricted checkout fixture connection required';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conrelid=target AND conname='checkout_release_valid'
          AND contype='c' AND convalidated AND conenforced
    ) THEN RAISE EXCEPTION 'Checkout status check must cover existing and new rows'; END IF;
    IF NOT has_table_privilege(target,'SELECT')
       OR has_table_privilege(target,'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
       OR EXISTS (
            SELECT 1 FROM pg_attribute WHERE attrelid=target AND attnum>0 AND NOT attisdropped AND (
                has_column_privilege(target,attnum,'INSERT') IS DISTINCT FROM
                    (attname IN ('facility_id','reservation_id','user_id','reservation_status','create_key',
                                 'refund_key','currency','total_minor','expires_at','created_at'))
                OR has_column_privilege(target,attnum,'UPDATE') IS DISTINCT FROM
                    (attname IN ('state','session_id','payment_id','paid_at','refund_id','refund_started_at'))
            )
       ) THEN RAISE EXCEPTION 'Unexpected checkout attempt privileges';
    END IF;
    target := 'public.checkout_completion_observations';
    IF has_table_privilege(target,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
       OR EXISTS (
            SELECT 1 FROM pg_attribute WHERE attrelid=target AND attnum>0 AND NOT attisdropped AND (
                has_column_privilege(target,attnum,'SELECT') IS DISTINCT FROM (attname IN ('facility_id','reservation_id'))
                OR has_column_privilege(target,attnum,'INSERT') IS DISTINCT FROM (attname IN ('facility_id','reservation_id'))
                OR has_column_privilege(target,attnum,'UPDATE,REFERENCES')
            )
       ) THEN RAISE EXCEPTION 'Unexpected checkout observation privileges';
    END IF;
    target := 'public.checkout_refund_evidence';
    IF has_table_privilege(target,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
       OR EXISTS (
            SELECT 1 FROM pg_attribute WHERE attrelid=target AND attnum>0 AND NOT attisdropped AND (
                has_column_privilege(target,attnum,'SELECT') IS DISTINCT FROM
                    (attname IN ('facility_id','reservation_id','kind','charge_digest'))
                OR has_column_privilege(target,attnum,'INSERT') IS DISTINCT FROM
                    (attname IN ('facility_id','reservation_id','kind','charge_digest'))
                OR has_column_privilege(target,attnum,'UPDATE,REFERENCES')
            )
       ) THEN RAISE EXCEPTION 'Unexpected refund evidence privileges';
    END IF;
END $$;

CREATE FUNCTION pg_temp.reject_evidence(site uuid, booking uuid, evidence_kind text, digest bytea, expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind,charge_digest)
        VALUES (site,booking,evidence_kind,digest);
    RAISE EXCEPTION 'Invalid refund evidence accepted for %', expected;
EXCEPTION WHEN check_violation OR foreign_key_violation OR unique_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF actual <> expected THEN RAISE EXCEPTION 'Expected %, got %', expected, actual; END IF;
END $$;

CREATE FUNCTION pg_temp.reject_checkout(entry public.checkout_attempts, changes jsonb, expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    INSERT INTO public.checkout_attempts(facility_id,reservation_id,user_id,reservation_status,create_key,refund_key,
                                         currency,total_minor,expires_at,created_at)
        SELECT facility_id,reservation_id,user_id,reservation_status,create_key,refund_key,currency,total_minor,expires_at,created_at
        FROM jsonb_populate_record(entry,changes);
    RAISE EXCEPTION 'Invalid checkout accepted for %', expected;
EXCEPTION WHEN check_violation OR foreign_key_violation OR unique_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF actual <> expected THEN RAISE EXCEPTION 'Expected %, got %', expected, actual; END IF;
END $$;

CREATE FUNCTION pg_temp.reject_result(site uuid, changes jsonb, expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    UPDATE public.checkout_attempts AS a
    SET (state,session_id,payment_id,paid_at,refund_id,refund_started_at) = (
        SELECT c.state,c.session_id,c.payment_id,c.paid_at,c.refund_id,c.refund_started_at
        FROM jsonb_populate_record(a,changes) AS c
    )
    WHERE a.facility_id=site;
    RAISE EXCEPTION 'Invalid provider result accepted for %', expected;
EXCEPTION WHEN check_violation OR unique_violation OR foreign_key_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF actual <> expected THEN RAISE EXCEPTION 'Expected %, got %', expected, actual; END IF;
END $$;

-- Copy the real checks so a failing foreign key cannot mask the status check.
CREATE TEMP TABLE checkout_checks (LIKE public.checkout_attempts INCLUDING CONSTRAINTS) ON COMMIT DROP;
CREATE FUNCTION pg_temp.check_confirmation(site uuid, expected_state text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    entry public.checkout_attempts;
    actual text;
BEGIN
    SELECT * INTO STRICT entry FROM public.checkout_attempts WHERE facility_id=site;
    IF entry.state <> expected_state THEN RAISE EXCEPTION 'Expected %', expected_state; END IF;
    entry.reservation_status := 'confirmed';
    INSERT INTO checkout_checks SELECT entry.*;
    IF expected_state <> 'paid_on_time' THEN RAISE EXCEPTION 'Confirmation with % succeeded', expected_state; END IF;
EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF actual <> 'checkout_release_valid' OR expected_state = 'paid_on_time' THEN
        RAISE EXCEPTION 'Unexpected confirmation failure for % on %', expected_state, actual;
    END IF;
END $$;

CREATE FUNCTION pg_temp.reject_expiration(site uuid)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
    UPDATE public.reservations SET status='expired' WHERE facility_id=site;
    RAISE EXCEPTION 'Reservation released while payment could still settle';
EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
    IF actual <> 'checkout_release_valid' THEN RAISE EXCEPTION 'Unexpected expiry constraint %', actual; END IF;
END $$;

DO $$
DECLARE
    a uuid := gen_random_uuid();
    b uuid := gen_random_uuid();
    c uuid := gen_random_uuid();
    unlinked uuid := gen_random_uuid();
    site uuid;
    customer uuid := gen_random_uuid();
    other_customer uuid := gen_random_uuid();
    booking uuid := gen_random_uuid();
    quote uuid := gen_random_uuid();
    held uuid := gen_random_uuid();
    started timestamptz := '2030-01-01 08:02+09';
    deadline timestamptz := started + interval '15 minutes';
    before_deadline timestamptz := deadline - interval '1 microsecond';
    charge bytea := decode(repeat('ab',32),'hex');
    entry public.checkout_attempts;
    reverse_id text;
    actual text;
BEGIN
    INSERT INTO public.users(id) VALUES (customer), (other_customer);
    FOREACH site IN ARRAY ARRAY[a,b,c,unlinked] LOOP
        INSERT INTO public.facilities(id,name,time_zone) VALUES (site,'Synthetic','Asia/Tokyo');
        INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor)
            VALUES (site,booking,customer,'pending_payment','JPY',100);
        IF site=unlinked THEN CONTINUE; END IF;
        INSERT INTO public.cart_quotes VALUES (site,quote,customer,'JPY',100,started,started + interval '10 minutes');
        INSERT INTO public.inventory_holds(facility_id,id,user_id,quote_id,request_id,created_at,expires_at,state)
            VALUES (site,held,customer,quote,gen_random_uuid(),started,deadline,'pending_payment');
        INSERT INTO public.reservation_holds(facility_id,reservation_id,user_id,hold_id,reservation_status)
            VALUES (site,booking,customer,held,'pending_payment');
    END LOOP;
    INSERT INTO public.checkout_attempts(facility_id,reservation_id,user_id,reservation_status,create_key,refund_key,
                                         currency,total_minor,expires_at,created_at)
        VALUES (a,booking,customer,'pending_payment',gen_random_uuid(),gen_random_uuid(),'JPY',100,deadline,started)
        RETURNING * INTO entry;
    IF entry.state <> 'creating' THEN RAISE EXCEPTION 'Unexpected initial state'; END IF;
    PERFORM pg_temp.check_confirmation(a,'creating');
    PERFORM pg_temp.reject_evidence(b,booking,'observed',NULL,'checkout_evidence_attempt_fk');
    PERFORM pg_temp.reject_evidence(a,booking,'other',NULL,'checkout_evidence_kind_valid');
    PERFORM pg_temp.reject_evidence(a,booking,'charge',NULL,'checkout_evidence_kind_valid');
    PERFORM pg_temp.reject_evidence(a,booking,'charge',substring(charge for 31),'checkout_evidence_kind_valid');
    PERFORM pg_temp.reject_evidence(a,booking,'observed',charge,'checkout_evidence_kind_valid');
    BEGIN
        INSERT INTO public.checkout_refund_evidence VALUES (a,booking,'observed',NULL,started);
        RAISE EXCEPTION 'App supplied the refund observation time';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind,charge_digest)
        VALUES (a,booking,'charge',charge), (a,booking,'observed',NULL);
    PERFORM pg_temp.reject_evidence(a,booking,'observed',NULL,'checkout_refund_evidence_pkey');
    PERFORM pg_temp.reject_evidence(a,booking,'charge',decode(repeat('cd',32),'hex'),'checkout_refund_evidence_pkey');
    BEGIN
        UPDATE public.checkout_refund_evidence SET charge_digest=NULL WHERE facility_id=a AND kind='observed';
        RAISE EXCEPTION 'App modified refund evidence';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        DELETE FROM public.checkout_refund_evidence WHERE facility_id=a;
        RAISE EXCEPTION 'App removed refund evidence';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        INSERT INTO public.checkout_completion_observations(facility_id,reservation_id) VALUES (b,booking);
        RAISE EXCEPTION 'Observed an attempt from another facility';
    EXCEPTION WHEN foreign_key_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO public.checkout_completion_observations VALUES (a,booking,started);
        RAISE EXCEPTION 'App supplied the observation time';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    INSERT INTO public.checkout_completion_observations(facility_id,reservation_id) VALUES (a,booking);
    BEGIN
        INSERT INTO public.checkout_completion_observations(facility_id,reservation_id) VALUES (a,booking);
        RAISE EXCEPTION 'Duplicate observation accepted';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
    BEGIN
        DELETE FROM public.checkout_completion_observations WHERE facility_id=a;
        RAISE EXCEPTION 'App deleted an observation';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        UPDATE public.checkout_completion_observations SET observed_at=started WHERE facility_id=a;
        RAISE EXCEPTION 'App changed an observation';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    PERFORM pg_temp.reject_expiration(a);
    PERFORM pg_temp.reject_checkout(entry,jsonb_build_object('create_key',gen_random_uuid(),'refund_key',gen_random_uuid()),
                                    'checkout_attempts_pkey');
    entry.facility_id := b;
    PERFORM pg_temp.reject_checkout(entry,jsonb_build_object('refund_key',gen_random_uuid()),'checkout_create_key_unique');
    PERFORM pg_temp.reject_checkout(entry,jsonb_build_object('create_key',gen_random_uuid()),'checkout_refund_key_unique');
    entry.create_key := gen_random_uuid();
    entry.refund_key := gen_random_uuid();
    PERFORM pg_temp.reject_checkout(entry,jsonb_build_object('create_key',entry.refund_key),'checkout_keys_distinct');
    PERFORM pg_temp.reject_checkout(entry,jsonb_build_object('facility_id',unlinked),'checkout_hold_fk');
    PERFORM pg_temp.reject_checkout(entry,jsonb_build_object('user_id',other_customer),'checkout_reservation_fk');
    PERFORM pg_temp.reject_checkout(entry,'{"total_minor":0}','checkout_amount_valid');
    PERFORM pg_temp.reject_checkout(entry,'{"currency":"jpy"}','checkout_amount_valid');
    PERFORM pg_temp.reject_checkout(entry,jsonb_build_object('created_at',deadline),'checkout_times_valid');
    PERFORM pg_temp.reject_checkout(entry,'{"expires_at":"infinity"}','checkout_times_valid');
    BEGIN
        INSERT INTO public.checkout_attempts SELECT entry.*;
        RAISE EXCEPTION 'App supplied the initial provider state';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        UPDATE public.checkout_attempts SET total_minor=1 WHERE facility_id=a;
        RAISE EXCEPTION 'App changed a checkout amount';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        DELETE FROM public.checkout_attempts WHERE facility_id=a;
        RAISE EXCEPTION 'App deleted a checkout key';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;

    INSERT INTO public.checkout_attempts(facility_id,reservation_id,user_id,reservation_status,create_key,refund_key,
                                         currency,total_minor,expires_at,created_at)
        SELECT facility_id,reservation_id,user_id,reservation_status,gen_random_uuid(),gen_random_uuid(),'JPY',100,deadline,started
        FROM public.reservation_holds WHERE facility_id IN (b,c);
    PERFORM pg_temp.reject_evidence(b,booking,'charge',charge,'checkout_evidence_charge_unique');
    INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind) VALUES (b,booking,'observed');
    PERFORM pg_temp.reject_expiration(a);
    PERFORM pg_temp.reject_result(a,'{"state":"open"}','checkout_session_valid');
    PERFORM pg_temp.reject_result(a,'{"state":"payment_unresolved"}','checkout_session_valid');
    PERFORM pg_temp.reject_result(a,'{"state":"open","session_id":"bad id"}','checkout_identifiers_valid');
    PERFORM pg_temp.reject_result(a,jsonb_build_object('state','open','session_id',repeat('a',256)),'checkout_identifiers_valid');
    UPDATE public.checkout_attempts SET state='open',session_id='synthetic_a' WHERE facility_id=a;
    PERFORM pg_temp.check_confirmation(a,'open');
    PERFORM pg_temp.reject_expiration(a);
    PERFORM pg_temp.reject_result(b,'{"state":"open","session_id":"synthetic_a"}','checkout_session_unique');
    UPDATE public.checkout_attempts SET state='open',session_id='synthetic_b' WHERE facility_id=b;
    UPDATE public.checkout_attempts SET state='open',session_id='synthetic_c' WHERE facility_id=c;
    UPDATE public.checkout_attempts SET state='payment_unresolved' WHERE facility_id=a;
    PERFORM pg_temp.reject_expiration(a);
    PERFORM pg_temp.reject_result(a,jsonb_build_object('paid_at',before_deadline),'checkout_payment_valid');
    PERFORM pg_temp.reject_result(a,'{"refund_id":"refund_a"}','checkout_refund_valid');
    PERFORM pg_temp.reject_result(a,jsonb_build_object('refund_started_at',deadline),'checkout_refund_valid');
    UPDATE public.checkout_attempts SET payment_id='payment_a' WHERE facility_id=a;
    PERFORM pg_temp.reject_expiration(a);
    PERFORM pg_temp.reject_result(a,jsonb_build_object('paid_at',before_deadline),'checkout_payment_valid');
    PERFORM pg_temp.reject_result(a,'{"state":"paid_on_time","payment_id":"payment_a"}','checkout_payment_valid');
    PERFORM pg_temp.reject_result(a,jsonb_build_object('state','paid_on_time','payment_id','payment_a','paid_at',deadline),
                                  'checkout_payment_valid');
    UPDATE public.checkout_attempts SET state='paid_on_time',payment_id='payment_a',paid_at=before_deadline WHERE facility_id=a;
    PERFORM pg_temp.check_confirmation(a,'paid_on_time');
    BEGIN
        UPDATE public.reservation_holds SET payment_status='paid' WHERE facility_id=a AND reservation_id=booking;
        RAISE EXCEPTION 'App marked a linked reservation as paid';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        UPDATE public.reservations SET status='confirmed' WHERE facility_id=a AND id=booking;
        RAISE EXCEPTION 'App confirmed a booking using the attempt alone';
    EXCEPTION WHEN check_violation THEN
        GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
        IF actual <> 'reservation_holds_confirmation_valid' THEN
            RAISE EXCEPTION 'Unexpected confirmation constraint %', actual;
        END IF;
    END;
    IF (SELECT count(*) FROM public.reservation_holds
        WHERE facility_id IN (a,b,c) AND reservation_id=booking
          AND payment_status='not_started' AND reservation_status='pending_payment') <> 3 THEN
        RAISE EXCEPTION 'Rejected confirmation modified a reservation';
    END IF;
    PERFORM pg_temp.reject_expiration(a);
    PERFORM pg_temp.reject_result(b,jsonb_build_object('state','paid_on_time','payment_id','payment_a','paid_at',before_deadline),
                                  'checkout_payment_unique');
    UPDATE public.checkout_attempts SET state='payment_unresolved',payment_id='payment_b' WHERE facility_id=b;
    PERFORM pg_temp.check_confirmation(b,'payment_unresolved');
    PERFORM pg_temp.reject_expiration(b);
    PERFORM pg_temp.reject_result(b,jsonb_build_object('state','refunding','payment_id','payment_b','paid_at',before_deadline,
                                  'refund_started_at',deadline),'checkout_payment_valid');
    PERFORM pg_temp.reject_result(b,jsonb_build_object('state','refunding','payment_id','payment_b','paid_at',deadline),
                                  'checkout_refund_valid');
    UPDATE public.checkout_attempts SET state='refunding',payment_id='payment_b',paid_at=deadline,refund_started_at=deadline
        WHERE facility_id=b;
    PERFORM pg_temp.check_confirmation(b,'refunding');
    PERFORM pg_temp.reject_expiration(b);
    PERFORM pg_temp.reject_result(b,'{"state":"refunded"}','checkout_refund_valid');
    UPDATE public.checkout_attempts SET state='refund_failed' WHERE facility_id=b;
    PERFORM pg_temp.check_confirmation(b,'refund_failed');
    PERFORM pg_temp.reject_expiration(b);
    IF has_table_privilege('public.refund_bindings','SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
       OR has_any_column_privilege('public.refund_bindings','SELECT,UPDATE,REFERENCES,INSERT WITH GRANT OPTION')
       OR has_column_privilege('public.refund_bindings','request_id','INSERT') THEN
        RAISE EXCEPTION 'Unexpected access to refund bindings';
    END IF;
    PERFORM pg_temp.reject_result(b,'{"state":"refund_pending","refund_id":"refund_b"}','checkout_refund_binding_fk');
    FOREACH reverse_id IN ARRAY ARRAY[NULL,'other_id'] LOOP
        BEGIN
            INSERT INTO public.refund_bindings(refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,late_refund_id)
            SELECT 'refund_b',facility_id,reservation_id,payment_id,paid_at,expires_at,reverse_id
            FROM public.checkout_attempts WHERE facility_id=b;
            RAISE EXCEPTION 'Late refund was claimed with an invalid reverse ID';
        EXCEPTION WHEN check_violation THEN
            GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
            IF actual <> 'refund_bindings_path_valid' THEN RAISE EXCEPTION 'Unexpected binding check %',actual; END IF;
        END;
    END LOOP;
    BEGIN
        INSERT INTO public.refund_bindings(refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,late_refund_id)
        SELECT 'refund_b',facility_id,reservation_id,payment_id,paid_at,expires_at,'refund_b'
        FROM public.checkout_attempts WHERE facility_id=b;
        RAISE EXCEPTION 'Late refund was claimed without recording its ID on the attempt';
    EXCEPTION WHEN foreign_key_violation THEN
        GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
        IF actual <> 'refund_bindings_late_fk' THEN RAISE EXCEPTION 'Unexpected binding constraint %',actual; END IF;
    END;
    WITH bound AS (
        INSERT INTO public.refund_bindings(refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,late_refund_id)
        SELECT 'refund_b',facility_id,reservation_id,payment_id,paid_at,expires_at,'refund_b'
        FROM public.checkout_attempts WHERE facility_id=b
        ON CONFLICT DO NOTHING
    )
    UPDATE public.checkout_attempts SET state='refund_pending',refund_id='refund_b' WHERE facility_id=b;
    PERFORM pg_temp.reject_result(b,'{"state":"refund_failed","refund_id":null}','refund_bindings_late_fk');
    PERFORM pg_temp.check_confirmation(b,'refund_pending');
    PERFORM pg_temp.reject_expiration(b);
    UPDATE public.checkout_attempts SET state='refunded' WHERE facility_id=b;
    PERFORM pg_temp.check_confirmation(b,'refunded');
    PERFORM pg_temp.reject_result(c,jsonb_build_object('state','refund_pending','payment_id','payment_c','paid_at',deadline,
                                  'refund_started_at',deadline,'refund_id','refund_b'),'checkout_refund_unique');
    UPDATE public.checkout_attempts SET state='expired' WHERE facility_id=c;
    PERFORM pg_temp.check_confirmation(c,'expired');
    UPDATE public.reservations SET status='expired' WHERE facility_id IN (b,c) AND id=booking;
    IF (SELECT count(*) FROM public.checkout_attempts WHERE reservation_id=booking AND reservation_status='expired') <> 2
       OR NOT EXISTS (SELECT 1 FROM public.checkout_attempts WHERE facility_id=a AND reservation_status='pending_payment') THEN
        RAISE EXCEPTION 'Expiry cascade failed or crossed facility boundary';
    END IF;
END $$;
ROLLBACK;
