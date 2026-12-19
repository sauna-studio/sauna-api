-- Synthetic shape/TTL constraints only; cryptographic values are not credentials.
BEGIN;
DO $$
DECLARE target regclass := 'public.webauthn_challenges';
BEGIN
 IF session_user <> 'sauna_app' OR current_user <> 'sauna_app' THEN RAISE EXCEPTION 'Requires real app-role connection'; END IF;
 IF has_table_privilege(target,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
    OR EXISTS (
     SELECT 1 FROM pg_attribute WHERE attrelid=target AND attnum>0 AND NOT attisdropped AND (
       has_column_privilege(target,attnum,'SELECT') IS DISTINCT FROM
         (attname IN ('id','challenge','binding_hash','rp_id','origin','purpose','created_at','expires_at','consumed_at'))
       OR has_column_privilege(target,attnum,'INSERT') IS DISTINCT FROM
         (attname IN ('id','challenge','binding_hash','rp_id','origin','purpose','created_at','expires_at'))
       OR has_column_privilege(target,attnum,'UPDATE') IS DISTINCT FROM (attname='consumed_at')
       OR has_column_privilege(target,attnum,'REFERENCES')
     )
    ) THEN RAISE EXCEPTION 'Unexpected challenge privileges';
 END IF;
END $$;
CREATE FUNCTION pg_temp.expect_challenge_check(sql text, expected_constraint text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE constraint_name text;
BEGIN
 BEGIN
  EXECUTE sql;
 EXCEPTION WHEN check_violation THEN
  GET STACKED DIAGNOSTICS constraint_name = CONSTRAINT_NAME;
  IF constraint_name IS DISTINCT FROM expected_constraint THEN RAISE EXCEPTION 'Unexpected constraint'; END IF;
  RETURN;
 END;
 RAISE EXCEPTION 'Expected check rejection';
END $$;
CREATE FUNCTION pg_temp.reject_challenge(entry public.webauthn_challenges, changes jsonb, expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual text;
BEGIN
 INSERT INTO public.webauthn_challenges(id,challenge,binding_hash,rp_id,origin,purpose,created_at,expires_at)
 SELECT gen_random_uuid(),challenge,binding_hash,rp_id,origin,purpose,created_at,expires_at
 FROM jsonb_populate_record(entry,changes);
 RAISE EXCEPTION 'Expected challenge rejection for %', expected;
EXCEPTION WHEN check_violation THEN
 GET STACKED DIAGNOSTICS actual = CONSTRAINT_NAME;
 IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'Unexpected challenge constraint'; END IF;
END $$;
DO $$
DECLARE entry public.webauthn_challenges;
BEGIN
INSERT INTO public.webauthn_challenges(id,challenge,binding_hash,rp_id,origin,purpose,created_at,expires_at)
VALUES ('30000000-0000-0000-0000-000000000001',decode(repeat('ab',32),'hex'),decode(repeat('cd',32),'hex'),'localhost','http://localhost:5173','authentication',clock_timestamp(),clock_timestamp()+interval '1 minute')
RETURNING * INTO entry;
PERFORM pg_temp.reject_challenge(entry,jsonb_build_object('challenge',decode('ab','hex')),'webauthn_challenge_length');
PERFORM pg_temp.reject_challenge(entry,jsonb_build_object('binding_hash',decode('ab','hex')),'webauthn_binding_length');
PERFORM pg_temp.reject_challenge(entry,'{"purpose":"other"}','webauthn_purpose_valid');
PERFORM pg_temp.reject_challenge(entry,jsonb_build_object('expires_at',entry.created_at),'webauthn_expiry_valid');
PERFORM pg_temp.reject_challenge(entry,jsonb_build_object('expires_at',entry.created_at+interval '6 minutes'),'webauthn_expiry_valid');
PERFORM pg_temp.reject_challenge(entry,'{"expires_at":"infinity"}','webauthn_expiry_valid');
BEGIN
 UPDATE public.webauthn_challenges SET rp_id='other.invalid' WHERE id=entry.id;
 RAISE EXCEPTION 'Changed a challenge RP';
EXCEPTION WHEN insufficient_privilege THEN NULL;
END;
BEGIN
 INSERT INTO public.webauthn_challenges SELECT gen_random_uuid(),entry.challenge,entry.binding_hash,
     entry.rp_id,entry.origin,entry.purpose,entry.created_at,entry.expires_at,entry.created_at;
 RAISE EXCEPTION 'Supplied initial consumption';
EXCEPTION WHEN insufficient_privilege THEN NULL;
END;
BEGIN
 DELETE FROM public.webauthn_challenges WHERE id=entry.id;
 RAISE EXCEPTION 'Deleted a challenge';
EXCEPTION WHEN insufficient_privilege THEN NULL;
END;
END $$;
SELECT pg_temp.expect_challenge_check('UPDATE public.webauthn_challenges SET consumed_at=expires_at','webauthn_consumed_valid');
SELECT pg_temp.expect_challenge_check('UPDATE public.webauthn_challenges SET consumed_at=created_at-interval ''1 second''','webauthn_consumed_valid');
DO $$
DECLARE modified integer;
BEGIN
 PERFORM id FROM public.webauthn_challenges WHERE consumed_at IS NULL FOR UPDATE;
 UPDATE public.webauthn_challenges SET consumed_at=created_at
 WHERE id='30000000-0000-0000-0000-000000000001' AND consumed_at IS NULL;
 GET DIAGNOSTICS modified = ROW_COUNT;
 IF modified <> 1 THEN RAISE EXCEPTION 'Failed to consume a challenge'; END IF;
END $$;
ROLLBACK;
SELECT 'Challenge shape/TTL constraints passed; synthetic fixtures rolled back';
