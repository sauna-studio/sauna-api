BEGIN;

DO $$
DECLARE
    relation regclass;
    applicant uuid := '23000000-0000-4000-8000-000000000001';
    other_user uuid := '23000000-0000-4000-8000-000000000002';
    request_id uuid := '23000000-0000-4000-8000-000000000003';
    staff bytea := decode(repeat('33', 32), 'hex');
    customer bytea := decode(repeat('34', 32), 'hex');
    nonce bytea := decode(repeat('35', 32), 'hex');
    staff_origin text := 'http://localhost:5174';
    issued timestamptz := '2026-12-19 12:00:00+00';
    deadline timestamptz := issued + interval '5 minutes';
    bad record;
    reason text;
    saved uuid;
BEGIN
    IF session_user <> 'sauna_app' OR current_user <> session_user THEN
        RAISE EXCEPTION 'Expected application login';
    END IF;
    FOREACH relation IN ARRAY ARRAY[
        'public.workspace_link_intents', 'public.workspace_link_consumptions',
        'public.workspace_link_authorizations', 'public.workspace_link_handoffs'
    ]::regclass[] LOOP
        IF has_table_privilege(relation,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
           OR has_any_column_privilege(relation,'UPDATE,REFERENCES,SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION') THEN
            RAISE EXCEPTION 'Workspace link records must be append-only';
        END IF;
    END LOOP;
    IF has_any_column_privilege('public.workspace_link_authorizations','INSERT')
       OR has_column_privilege('public.workspace_link_intents','challenge','SELECT')
       OR has_column_privilege('public.workspace_link_consumptions','consumed_at','SELECT')
       OR has_column_privilege('public.workspace_link_handoffs','handed_off_at','SELECT') THEN
        RAISE EXCEPTION 'Unexpected application privileges for Workspace links';
    END IF;

    INSERT INTO public.users (id) VALUES (applicant), (other_user);
    INSERT INTO public.passkey_accounts (user_id,user_handle) VALUES (applicant, decode(repeat('36',32),'hex'));
    INSERT INTO public.passkey_credentials
        (id,user_id,user_handle,public_key_cose,sign_count,backup_eligible,is_backed_up)
        VALUES (decode('2301','hex'),applicant,decode(repeat('36',32),'hex'),decode('a0','hex'),0,false,false);
    INSERT INTO public.auth_sessions (token_hash,user_id,credential_id,origin,created_at,expires_at) VALUES
        (staff,applicant,decode('2301','hex'),staff_origin,issued,deadline),
        (customer,applicant,decode('2301','hex'),'http://localhost:5173',issued,deadline);

    FOR bad IN SELECT * FROM (VALUES
        (other_user,staff,'localhost',staff_origin,nonce,deadline,'workspace_link_intent_session_fk'),
        (applicant,customer,'localhost',staff_origin,nonce,deadline,'workspace_link_intent_session_fk'),
        (applicant,customer,'localhost','http://localhost:5173',nonce,deadline,'workspace_link_intent_staff'),
        (applicant,staff,'wrong.invalid',staff_origin,nonce,deadline,'workspace_link_intent_staff'),
        (applicant,staff,'localhost',staff_origin,substring(nonce FOR 31),deadline,'workspace_link_intent_challenge'),
        (applicant,staff,'localhost',staff_origin,nonce,issued,'workspace_link_intent_expiry'),
        (applicant,staff,'localhost',staff_origin,nonce,deadline + interval '1 microsecond','workspace_link_intent_expiry'),
        (applicant,staff,'localhost',staff_origin,nonce,'infinity'::timestamptz,'workspace_link_intent_expiry')
    ) AS v(owner_id,session_digest,party,site,challenge,expires,expected) LOOP
        BEGIN
            INSERT INTO public.workspace_link_intents VALUES
                (request_id,bad.owner_id,bad.session_digest,bad.party,bad.site,bad.challenge,issued,bad.expires);
            RAISE EXCEPTION 'Unexpected Workspace link issuance';
        EXCEPTION WHEN check_violation OR foreign_key_violation THEN
            GET STACKED DIAGNOSTICS reason = CONSTRAINT_NAME;
            IF reason IS DISTINCT FROM bad.expected THEN RAISE; END IF;
        END;
    END LOOP;

    INSERT INTO public.workspace_link_intents VALUES
        (request_id,applicant,staff,'localhost',staff_origin,nonce,issued,deadline)
        RETURNING intent_id INTO STRICT saved;
    IF saved IS DISTINCT FROM request_id THEN RAISE EXCEPTION 'Unexpected intent'; END IF;
    BEGIN
        INSERT INTO public.workspace_link_intents VALUES
            (gen_random_uuid(),applicant,staff,'localhost',staff_origin,nonce,issued,deadline);
        RAISE EXCEPTION 'Duplicate Workspace challenge accepted';
    EXCEPTION WHEN unique_violation THEN
        GET STACKED DIAGNOSTICS reason = CONSTRAINT_NAME;
        IF reason <> 'workspace_link_intents_challenge_key' THEN RAISE; END IF;
    END;

    INSERT INTO public.workspace_link_consumptions (intent_id,user_id,created_at,expires_at,consumed_at)
        SELECT intent_id,user_id,created_at,expires_at,issued FROM public.workspace_link_intents
        WHERE intent_id=request_id AND user_id=applicant AND session_hash=staff AND origin=staff_origin
        RETURNING intent_id INTO STRICT saved;
    BEGIN
        INSERT INTO public.workspace_link_authorizations VALUES
            (request_id,applicant,issued,deadline,decode('2301','hex'),issued);
        RAISE EXCEPTION 'Application login authorized its own challenge';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        INSERT INTO public.workspace_link_handoffs VALUES (request_id,applicant,issued,deadline,issued);
        RAISE EXCEPTION 'Handoff without authorization';
    EXCEPTION WHEN foreign_key_violation THEN
        GET STACKED DIAGNOSTICS reason = CONSTRAINT_NAME;
        IF reason <> 'workspace_link_handoff_authorization_fk' THEN RAISE; END IF;
    END;
END $$;

ROLLBACK;
