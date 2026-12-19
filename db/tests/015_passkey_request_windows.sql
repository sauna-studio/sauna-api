BEGIN;
DO $$
DECLARE target regclass := 'public.passkey_request_windows';
BEGIN
 IF session_user <> 'sauna_app' OR current_user <> 'sauna_app' THEN RAISE EXCEPTION 'Requires real app-role connection'; END IF;
 IF has_table_privilege(target,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
    OR EXISTS (
     SELECT 1 FROM pg_attribute WHERE attrelid=target AND attnum>0 AND NOT attisdropped AND (
       has_column_privilege(target,attnum,'SELECT') IS DISTINCT FROM (attname IN ('profile','started_at','attempts'))
       OR has_column_privilege(target,attnum,'INSERT') IS DISTINCT FROM (attname='profile')
       OR has_column_privilege(target,attnum,'UPDATE') IS DISTINCT FROM (attname IN ('started_at','attempts'))
       OR has_column_privilege(target,attnum,'REFERENCES')
     )
    ) THEN RAISE EXCEPTION 'Unexpected passkey request window privileges';
 END IF;
 INSERT INTO public.passkey_request_windows(profile) VALUES ('staff'),('customer');
 IF (SELECT count(*) FROM public.passkey_request_windows WHERE attempts=0 AND isfinite(started_at)) <> 2 THEN
   RAISE EXCEPTION 'Unexpected request window defaults';
 END IF;
 BEGIN
   INSERT INTO public.passkey_request_windows(profile) VALUES ('other');
   RAISE EXCEPTION 'Untrusted profile accepted';
 EXCEPTION WHEN check_violation THEN NULL;
 END;
 BEGIN
   INSERT INTO public.passkey_request_windows(profile) VALUES ('staff');
   RAISE EXCEPTION 'Duplicate window accepted';
 EXCEPTION WHEN unique_violation THEN NULL;
 END;
 UPDATE public.passkey_request_windows SET attempts=240, started_at=clock_timestamp() WHERE profile='staff';
 BEGIN
   UPDATE public.passkey_request_windows SET attempts=241 WHERE profile='staff';
   RAISE EXCEPTION 'Excess attempts accepted';
 EXCEPTION WHEN check_violation THEN NULL;
 END;
 BEGIN
   UPDATE public.passkey_request_windows SET attempts=-1 WHERE profile='customer';
   RAISE EXCEPTION 'Negative attempts accepted';
 EXCEPTION WHEN check_violation THEN NULL;
 END;
 BEGIN
   UPDATE public.passkey_request_windows SET started_at='infinity' WHERE profile='customer';
   RAISE EXCEPTION 'Unbounded window accepted';
 EXCEPTION WHEN check_violation THEN NULL;
 END;
END $$;
ROLLBACK;
