CREATE OR REPLACE FUNCTION passkey_assertion.require_verifier()
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $function$
BEGIN
    IF session_user <> 'sauna_assertion' OR current_user <> 'sauna_assertion_owner'
       OR current_setting('transaction_isolation') <> 'read committed'
       OR (SELECT count(*) FROM pg_catalog.pg_roles AS r
           WHERE r.rolname IN (session_user, current_user)
             AND r.rolcanlogin = (r.rolname = session_user)
             AND NOT (r.rolsuper OR r.rolinherit OR r.rolcreatedb OR r.rolcreaterole
                      OR r.rolreplication OR r.rolbypassrls)
             AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_auth_members AS m
                             WHERE r.oid IN (m.roleid, m.member))) <> 2 THEN
        RAISE EXCEPTION 'Passkey verification unavailable' USING ERRCODE = '42501';
    END IF;
END
$function$;
REVOKE ALL ON FUNCTION passkey_assertion.require_verifier() FROM PUBLIC;

CREATE OR REPLACE FUNCTION passkey_assertion.lock_account(requested_user uuid)
RETURNS TABLE (user_handle bytea)
LANGUAGE plpgsql STRICT VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $function$
BEGIN
    PERFORM passkey_assertion.require_verifier();
    RETURN QUERY
        SELECT a.user_handle FROM public.passkey_accounts AS a
        WHERE a.user_id = requested_user FOR UPDATE OF a;
    PERFORM passkey_assertion.require_verifier();
END
$function$;
REVOKE ALL ON FUNCTION passkey_assertion.lock_account(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION passkey_assertion.lock_account(uuid) TO sauna_assertion;

CREATE OR REPLACE FUNCTION passkey_assertion.lock_credential(requested_user uuid, requested_id bytea)
RETURNS TABLE (user_id uuid, user_handle bytea, public_key_cose bytea, sign_count bigint, backup_eligible boolean)
LANGUAGE plpgsql STRICT VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $function$
BEGIN
    -- A caller that skipped the explicit account lock must still use the same lock order.
    PERFORM 1 FROM passkey_assertion.lock_account(requested_user);
    IF NOT FOUND THEN RETURN; END IF;
    RETURN QUERY
        SELECT c.user_id, c.user_handle, c.public_key_cose, c.sign_count, c.backup_eligible
        FROM public.passkey_credentials AS c
        WHERE c.user_id = requested_user AND c.id = requested_id AND c.revoked_at IS NULL
        FOR UPDATE OF c;
    PERFORM passkey_assertion.require_verifier();
END
$function$;
REVOKE ALL ON FUNCTION passkey_assertion.lock_credential(uuid,bytea) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION passkey_assertion.lock_credential(uuid,bytea) TO sauna_assertion;
