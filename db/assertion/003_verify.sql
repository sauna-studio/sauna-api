-- Check effective privileges as well as the grantees. A column REVOKE cannot
-- remove access inherited from a table grant, PUBLIC or another role.
WITH principals AS (
    SELECT * FROM pg_catalog.pg_roles WHERE rolname IN ('sauna_assertion', 'sauna_assertion_owner')
), allowed(actor, relation, readable, insertable, writable) AS (
    VALUES
    ('sauna_assertion_owner', 'passkey_accounts', 'user_id user_handle', '', 'user_id'),
    ('sauna_assertion_owner', 'passkey_credentials',
        'id user_id user_handle public_key_cose sign_count backup_eligible revoked_at', '', 'sign_count'),
    ('sauna_assertion', 'passkey_credentials', 'id user_id revoked_at', '',
        'sign_count is_backed_up last_used_at revoked_at'),
    ('sauna_assertion', 'auth_sessions', 'token_hash user_id credential_id origin created_at expires_at revoked_at',
        'token_hash user_id credential_id origin created_at expires_at', 'revoked_at'),
    ('sauna_assertion', 'passkey_management_intents', 'id user_id session_hash rp_id origin expires_at authorized_at',
        '', 'authorization_credential_id authorized_at registration_challenge'),
    ('sauna_app', 'workspace_link_intents',
        'intent_id user_id session_hash rp_id origin created_at expires_at',
        'intent_id user_id session_hash rp_id origin challenge created_at expires_at', ''),
    ('sauna_app', 'workspace_link_consumptions', 'intent_id', 'intent_id user_id created_at expires_at consumed_at', ''),
    ('sauna_app', 'workspace_link_authorizations', 'intent_id user_id expires_at credential_id authorized_at', '', ''),
    ('sauna_app', 'workspace_link_handoffs', 'intent_id', 'intent_id user_id authorized_at expires_at handed_off_at', ''),
    ('sauna_assertion', 'workspace_link_intents',
        'intent_id user_id session_hash rp_id origin challenge created_at expires_at', '', ''),
    ('sauna_assertion', 'workspace_link_consumptions', 'intent_id user_id created_at expires_at consumed_at', '', ''),
    ('sauna_assertion', 'workspace_link_authorizations', 'intent_id',
        'intent_id user_id consumed_at expires_at credential_id authorized_at', '')
), relations AS (
    SELECT c.oid, c.relname, c.relkind, c.relowner, c.relacl FROM pg_catalog.pg_class AS c
    WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r','p','v','m','f')
), link_tables AS (
    SELECT * FROM relations WHERE relname IN (SELECT relation FROM allowed WHERE actor = 'sauna_app')
), checked AS (
    SELECT r.oid AS actor, r.rolname, c.oid AS relation, c.relname
    FROM principals AS r CROSS JOIN relations AS c
    UNION ALL
    SELECT 'sauna_app'::regrole::oid, 'sauna_app'::name, oid, relname FROM link_tables
), api(signature, result, exposed) AS (
    VALUES
    ('passkey_assertion.require_verifier()'::regprocedure, 'void', false),
    ('passkey_assertion.lock_account(uuid)'::regprocedure, 'TABLE(user_handle bytea)', true),
    ('passkey_assertion.lock_credential(uuid,bytea)'::regprocedure,
     'TABLE(user_id uuid, user_handle bytea, public_key_cose bytea, sign_count bigint, backup_eligible boolean)', true)
), routines AS (
    SELECT p.*, api.result, api.exposed
    FROM pg_catalog.pg_proc AS p LEFT JOIN api ON api.signature = p.oid
    WHERE p.pronamespace = 'passkey_assertion'::regnamespace
), business AS (
    SELECT oid FROM pg_catalog.pg_namespace
    WHERE nspname IN ('checkout_confirmation','customer_cancellation','cancellation_refund','cancellation_release')
)
SELECT
    (SELECT count(*) = 2 AND bool_and(
        rolcanlogin = (rolname = 'sauna_assertion')
        AND NOT (rolsuper OR rolinherit OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
        AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_auth_members AS m WHERE r.oid IN (m.member,m.roleid))
        AND has_schema_privilege(r.oid, 'public', 'USAGE')
        AND NOT has_schema_privilege(r.oid, 'public', 'CREATE,USAGE WITH GRANT OPTION')
        AND NOT has_database_privilege(r.oid, current_database(), 'CREATE')
    ) FROM principals AS r)
    AND (SELECT nspowner = 'sauna_admin'::regrole AND NOT EXISTS (
        SELECT 1 FROM aclexplode(nspacl) AS a WHERE a.grantee <> nspowner
            AND (a.grantee NOT IN (SELECT oid FROM principals) OR a.privilege_type <> 'USAGE' OR a.is_grantable)
    ) FROM pg_catalog.pg_namespace WHERE nspname = 'passkey_assertion')
    AND (SELECT bool_and(has_schema_privilege(oid, 'passkey_assertion', 'USAGE')) FROM principals)
    AND NOT EXISTS (
        SELECT 1 FROM principals AS r CROSS JOIN business AS b
        WHERE has_schema_privilege(r.oid, b.oid, 'USAGE,CREATE')
    )
    AND NOT EXISTS (
        SELECT 1 FROM principals AS r CROSS JOIN pg_catalog.pg_proc AS p
        WHERE (p.pronamespace IN (SELECT oid FROM business) OR p.pronamespace = 'public'::regnamespace)
            AND has_function_privilege(r.oid, p.oid, 'EXECUTE')
    )
    AND (SELECT count(*) = 4 AND bool_and(relkind = 'r' AND relowner = 'sauna_admin'::regrole) FROM link_tables)
    AND has_schema_privilege('sauna_app','public','USAGE')
    AND NOT has_schema_privilege('sauna_app','public','CREATE,USAGE WITH GRANT OPTION')
    AND NOT EXISTS (
        SELECT 1 FROM link_tables AS c CROSS JOIN LATERAL aclexplode(c.relacl) AS e
        WHERE e.grantee <> c.relowner
    )
    AND NOT EXISTS (
        SELECT 1 FROM link_tables AS c JOIN pg_catalog.pg_attribute AS a ON a.attrelid = c.oid
        CROSS JOIN LATERAL aclexplode(a.attacl) AS e
        WHERE e.grantee <> c.relowner AND (e.is_grantable OR e.grantee NOT IN ('sauna_app'::regrole, 'sauna_assertion'::regrole))
    )
    AND NOT EXISTS (
        SELECT 1 FROM allowed AS g
        CROSS JOIN LATERAL unnest(string_to_array(concat_ws(' ',g.readable,g.insertable,g.writable),' ')) AS required(col)
        WHERE required.col <> '' AND NOT EXISTS (
            SELECT 1 FROM relations AS c JOIN pg_catalog.pg_attribute AS a ON a.attrelid = c.oid
            WHERE c.relname = g.relation AND a.attname = required.col AND a.attnum > 0 AND NOT a.attisdropped
        )
    )
    AND NOT EXISTS (
        SELECT 1 FROM checked AS r
        WHERE has_table_privilege(r.actor,r.relation,'SELECT,INSERT,UPDATE,DELETE,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN')
    )
    AND NOT EXISTS (
        SELECT 1 FROM checked AS r
        JOIN pg_catalog.pg_attribute AS a ON a.attrelid = r.relation AND a.attnum > 0 AND NOT a.attisdropped
        LEFT JOIN allowed AS g ON g.actor = r.rolname AND g.relation = r.relname
        WHERE has_column_privilege(r.actor,r.relation,a.attnum,'SELECT') IS DISTINCT FROM
                  (a.attname = ANY(string_to_array(coalesce(g.readable,''),' ')))
           OR has_column_privilege(r.actor,r.relation,a.attnum,'INSERT') IS DISTINCT FROM
                  (a.attname = ANY(string_to_array(coalesce(g.insertable,''),' ')))
           OR has_column_privilege(r.actor,r.relation,a.attnum,'UPDATE') IS DISTINCT FROM
                  (a.attname = ANY(string_to_array(coalesce(g.writable,''),' ')))
           OR has_column_privilege(r.actor,r.relation,a.attnum,
                  'REFERENCES,SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,UPDATE WITH GRANT OPTION')
    )
    AND (SELECT count(*) = 3 AND bool_and(
        result IS NOT NULL AND pg_get_function_result(p.oid) = result
        AND p.proowner = 'sauna_assertion_owner'::regrole AND p.provolatile = 'v'
        AND p.prosecdef = exposed AND p.proisstrict = exposed
        AND p.proconfig IS NOT DISTINCT FROM ARRAY['search_path=pg_catalog, pg_temp']
        AND has_function_privilege('sauna_assertion',p.oid,'EXECUTE') = exposed
        AND NOT EXISTS (
            SELECT 1 FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) AS a
            WHERE a.grantee <> p.proowner
              AND (a.grantee <> 'sauna_assertion'::regrole OR NOT exposed OR a.is_grantable)
        )
    ) FROM routines AS p)
    AND NOT EXISTS (
        SELECT 1 FROM relations AS c
        JOIN pg_catalog.pg_attribute AS a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
        CROSS JOIN LATERAL aclexplode(a.attacl) AS grant_entry
        WHERE c.relname IN (SELECT relation FROM allowed) AND grant_entry.grantee = 0
    )
    AND (SELECT c.relowner = 'sauna_admin'::regrole AND NOT EXISTS (
        SELECT 1 FROM aclexplode(c.relacl) AS g
        WHERE g.privilege_type = 'SELECT' AND g.grantee <> c.relowner
    ) AND NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_attribute AS a CROSS JOIN LATERAL aclexplode(a.attacl) AS g
        WHERE a.attrelid = c.oid AND a.attname = 'public_key_cose' AND g.privilege_type = 'SELECT'
          AND g.grantee NOT IN (c.relowner, 'sauna_assertion_owner'::regrole)
    ) FROM pg_catalog.pg_class AS c WHERE c.oid = 'public.passkey_credentials'::regclass)
    AND NOT has_table_privilege('sauna_app','public.passkey_credentials','SELECT')
    AND NOT has_column_privilege('sauna_app','public.passkey_credentials','public_key_cose','SELECT,UPDATE,REFERENCES')
    AND has_column_privilege('sauna_app','public.passkey_credentials','public_key_cose','INSERT')
    AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_auth_members AS m
                    WHERE 'sauna_app'::regrole IN (m.member,m.roleid));
