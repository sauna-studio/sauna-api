REVOKE SELECT (public_key_cose) ON public.passkey_credentials FROM PUBLIC, sauna_app;
GRANT USAGE ON SCHEMA public, passkey_assertion TO sauna_assertion_owner, sauna_assertion;

-- PostgreSQL requires UPDATE on at least one column for SELECT FOR UPDATE.
GRANT SELECT (user_id, user_handle), UPDATE (user_id)
    ON public.passkey_accounts TO sauna_assertion_owner;
GRANT SELECT (id, user_id, user_handle, public_key_cose, sign_count, backup_eligible, revoked_at),
    UPDATE (sign_count) ON public.passkey_credentials TO sauna_assertion_owner;

GRANT SELECT (id, user_id, revoked_at),
    UPDATE (sign_count, is_backed_up, last_used_at, revoked_at)
    ON public.passkey_credentials TO sauna_assertion;
GRANT SELECT (token_hash, user_id, credential_id, origin, created_at, expires_at, revoked_at),
    INSERT (token_hash, user_id, credential_id, origin, created_at, expires_at), UPDATE (revoked_at)
    ON public.auth_sessions TO sauna_assertion;
GRANT SELECT (id, user_id, session_hash, rp_id, origin, expires_at, authorized_at),
    UPDATE (authorization_credential_id, authorized_at, registration_challenge)
    ON public.passkey_management_intents TO sauna_assertion;

GRANT SELECT (intent_id, user_id, session_hash, rp_id, origin, challenge, created_at, expires_at)
    ON public.workspace_link_intents TO sauna_assertion;
GRANT SELECT (intent_id, user_id, created_at, expires_at, consumed_at)
    ON public.workspace_link_consumptions TO sauna_assertion;
GRANT SELECT (intent_id), INSERT (intent_id, user_id, consumed_at, expires_at, credential_id, authorized_at)
    ON public.workspace_link_authorizations TO sauna_assertion;
