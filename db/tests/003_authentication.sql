BEGIN;
DO $$
DECLARE target regclass := 'public.passkey_credentials';
BEGIN
 IF session_user <> 'sauna_app' OR current_user <> 'sauna_app' THEN RAISE EXCEPTION 'Requires real app-role connection'; END IF;
 IF has_table_privilege(target,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
    OR EXISTS (
     SELECT 1 FROM pg_attribute WHERE attrelid=target AND attnum>0 AND NOT attisdropped AND (
       has_column_privilege(target,attnum,'SELECT') IS DISTINCT FROM
         (attname IN ('id','user_id','user_handle','sign_count','backup_eligible','created_at','last_used_at','revoked_at'))
       OR has_column_privilege(target,attnum,'INSERT') IS DISTINCT FROM
         (attname IN ('id','user_id','user_handle','public_key_cose','sign_count','backup_eligible','is_backed_up'))
       OR has_column_privilege(target,attnum,'UPDATE') IS DISTINCT FROM
         (attname IN ('sign_count','is_backed_up','last_used_at','revoked_at'))
       OR has_column_privilege(target,attnum,'REFERENCES')
     )
    ) THEN RAISE EXCEPTION 'Unexpected credential privileges';
 END IF;
END $$;
CREATE FUNCTION pg_temp.expect_auth_failure(sql text, expected_state text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE observed text;
BEGIN
 BEGIN EXECUTE sql;
 EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS observed = RETURNED_SQLSTATE;
  IF observed <> expected_state THEN RAISE EXCEPTION 'Unexpected authentication constraint state'; END IF;
  RETURN;
 END;
 RAISE EXCEPTION 'Expected authentication constraint rejection';
END $$;
INSERT INTO public.users(id) VALUES ('40000000-0000-0000-0000-000000000001'),('40000000-0000-0000-0000-000000000002');
INSERT INTO public.passkey_accounts(user_id,user_handle) VALUES
 ('40000000-0000-0000-0000-000000000001',decode(repeat('11',32),'hex')),
 ('40000000-0000-0000-0000-000000000002',decode(repeat('22',32),'hex'));
INSERT INTO public.passkey_credentials(id,user_id,user_handle,public_key_cose,sign_count,backup_eligible,is_backed_up)
VALUES (decode('01','hex'),'40000000-0000-0000-0000-000000000001',decode(repeat('11',32),'hex'),decode('a0','hex'),0,false,false);
SELECT pg_temp.expect_auth_failure('UPDATE public.passkey_accounts SET user_handle=decode(''01'',''hex'')','23514');
SELECT pg_temp.expect_auth_failure($sql$
 INSERT INTO public.passkey_credentials(id,user_id,user_handle,public_key_cose,sign_count,backup_eligible,is_backed_up)
 VALUES (decode('02','hex'),'40000000-0000-0000-0000-000000000002',decode(repeat('11',32),'hex'),decode('a0','hex'),0,false,false)
$sql$,'23503');
SELECT pg_temp.expect_auth_failure('UPDATE public.passkey_credentials SET user_id=''40000000-0000-0000-0000-000000000002''','42501');
SELECT pg_temp.expect_auth_failure('UPDATE public.passkey_credentials SET public_key_cose=decode(''a1'',''hex'')','42501');
SELECT pg_temp.expect_auth_failure('UPDATE public.passkey_credentials SET backup_eligible=true','42501');
SELECT pg_temp.expect_auth_failure('SELECT is_backed_up FROM public.passkey_credentials','42501');
SELECT pg_temp.expect_auth_failure('SELECT public_key_cose FROM public.passkey_credentials','42501');
SELECT pg_temp.expect_auth_failure('UPDATE public.passkey_credentials SET sign_count=0 RETURNING public_key_cose IS NOT NULL','42501');
SELECT pg_temp.expect_auth_failure('DELETE FROM public.passkey_credentials','42501');
SELECT pg_temp.expect_auth_failure($sql$
 INSERT INTO public.passkey_credentials(id,user_id,user_handle,public_key_cose,sign_count,backup_eligible,is_backed_up,revoked_at)
 VALUES (decode('02','hex'),'40000000-0000-0000-0000-000000000001',decode(repeat('11',32),'hex'),decode('a0','hex'),0,false,false,now())
$sql$,'42501');
SELECT pg_temp.expect_auth_failure('UPDATE public.passkey_credentials SET sign_count=-1','23514');
SELECT pg_temp.expect_auth_failure('UPDATE public.passkey_credentials SET sign_count=4294967296','23514');
SELECT pg_temp.expect_auth_failure('UPDATE public.passkey_credentials SET is_backed_up=true','23514');
INSERT INTO public.auth_sessions(token_hash,user_id,credential_id,origin,created_at,expires_at)
VALUES (decode(repeat('aa',32),'hex'),'40000000-0000-0000-0000-000000000001',decode('01','hex'),'http://localhost:5173',clock_timestamp(),clock_timestamp()+interval '1 hour');
SELECT pg_temp.expect_auth_failure('UPDATE public.auth_sessions SET user_id=''40000000-0000-0000-0000-000000000002''','23503');
SELECT pg_temp.expect_auth_failure('UPDATE public.auth_sessions SET token_hash=decode(''aa'',''hex'')','23514');
SELECT pg_temp.expect_auth_failure('UPDATE public.auth_sessions SET origin=''https://attacker.invalid''','23514');
SELECT pg_temp.expect_auth_failure('UPDATE public.auth_sessions SET expires_at=created_at','23514');
SELECT pg_temp.expect_auth_failure('UPDATE public.auth_sessions SET expires_at=created_at+interval ''2 days''','23514');
SELECT pg_temp.expect_auth_failure('UPDATE public.auth_sessions SET expires_at=''infinity''','23514');
SELECT pg_temp.expect_auth_failure('UPDATE public.auth_sessions SET revoked_at=created_at-interval ''1 second''','23514');
DO $$
BEGIN
 PERFORM id FROM public.passkey_credentials
 WHERE id=decode('01','hex') AND revoked_at IS NULL FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Credential lock unavailable'; END IF;
 UPDATE public.passkey_credentials SET sign_count=1,is_backed_up=false,last_used_at=clock_timestamp()
 WHERE id=decode('01','hex') AND revoked_at IS NULL;
 IF NOT FOUND THEN RAISE EXCEPTION 'Credential counter update unavailable'; END IF;
 UPDATE public.passkey_credentials SET revoked_at=clock_timestamp() WHERE id=decode('01','hex') AND revoked_at IS NULL;
 IF NOT FOUND THEN RAISE EXCEPTION 'Credential revocation unavailable'; END IF;
END $$;
ROLLBACK;
SELECT 'Authentication owner, token, counter and deadline constraints passed; fixtures rolled back';
