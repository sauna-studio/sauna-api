#!/usr/bin/env bash
# The Swift worker fixtures do not run the socket-only role transition.
: "${run_dir:?Missing replay directory}" "${database:?Missing replay database}"
[[ $database == sauna_atlas_replay && $(id -un) == postgres ]]
[[ $run_dir =~ ^/tmp/sauna-migration-run\.[A-Za-z0-9]+$ && $HOME == "$run_dir" ]]
[[ $(readlink -f "$run_dir") == "$run_dir" && ! -L $run_dir/socket && ! -L $run_dir/cluster ]]
[[ $(stat -c %u "$run_dir") == "$(id -u)" && $(stat -c %a "$run_dir") == 700 ]]
assert_result sauna_admin "SELECT session_user=current_user AND session_user='sauna_admin'
    AND current_database()='sauna_atlas_replay' AND inet_client_addr() IS NULL" t
assert_result postgres "SELECT current_setting('listen_addresses')='' AND inet_client_addr() IS NULL
    AND current_setting('data_directory')='$run_dir/cluster'" t

query postgres <<'SQL'
CREATE ROLE sauna_assertion_owner NOLOGIN NOINHERIT;
CREATE ROLE sauna_assertion LOGIN NOINHERIT;
CREATE ROLE sauna_assertion_install LOGIN NOINHERIT;
CREATE ROLE sauna_assertion_extra NOLOGIN NOINHERIT;
GRANT sauna_assertion_owner TO sauna_assertion_install WITH INHERIT FALSE, SET TRUE, ADMIN FALSE;
SQL
for role in sauna_assertion sauna_assertion_install; do
    assert_result "$role" "SELECT current_user=session_user AND session_user='$role' AND inet_client_addr() IS NULL" t
    if psql --no-psqlrc --no-password --host="$run_dir/socket" --dbname=sauna_ci_dev --username="$role" \
            -c 'SELECT 1' > "$run_dir/assertion-denial.log" 2>&1; then exit 1; fi
    grep -Fq 'pg_hba.conf rejects connection' "$run_dir/assertion-denial.log"
done
assert_result sauna_admin "SELECT count(*)=1 AND bool_and(set_option AND NOT inherit_option AND NOT admin_option)
    FROM pg_auth_members WHERE roleid='sauna_assertion_owner'::regrole AND member='sauna_assertion_install'::regrole" t
query sauna_admin -c 'BEGIN;
    CREATE SCHEMA passkey_assertion;
    REVOKE ALL ON SCHEMA passkey_assertion FROM PUBLIC;
    GRANT CREATE ON SCHEMA passkey_assertion TO sauna_assertion_owner;
    COMMIT;'
grants=$(cat "$run_dir/db/assertion/001_grants.sql")
definitions=$(cat "$run_dir/db/assertion/002_verification.sql")
verify=$(cat "$run_dir/db/assertion/003_verify.sql")
install_assertion() {
    query sauna_admin -c "BEGIN; $grants COMMIT;"
    query sauna_assertion_install -c "BEGIN; SET LOCAL ROLE sauna_assertion_owner; $definitions COMMIT;"
}
assertion_definitions() {
    query sauna_admin -c "SELECT pg_get_functiondef(oid) FROM pg_proc
        WHERE pronamespace='passkey_assertion'::regnamespace ORDER BY proname"
}
# Exercise the old column grant even after the fresh bootstrap stopped granting it.
query sauna_admin -c 'GRANT SELECT (public_key_cose) ON public.passkey_credentials TO sauna_app'
assert_result sauna_admin "SELECT has_column_privilege('sauna_app','public.passkey_credentials','public_key_cose','SELECT')" t
install_assertion
assert_result sauna_admin "SELECT has_column_privilege('sauna_app','public.passkey_credentials','public_key_cose','SELECT')" f
original=$(assertion_definitions)
[[ -n $original ]]
install_assertion
reinstalled=$(assertion_definitions)
[[ $original == "$reinstalled" ]]
query sauna_admin -c 'REVOKE CREATE ON SCHEMA passkey_assertion FROM sauna_assertion_owner'
expect_denial sauna_assertion "SELECT count(*) FROM passkey_assertion.lock_account('40000000-0000-0000-0000-000000000001')"
query postgres <<'SQL'
REVOKE sauna_assertion_owner FROM sauna_assertion_install;
SQL
expect_denial sauna_assertion_install 'SET ROLE sauna_assertion_owner'
query postgres -c 'ALTER ROLE sauna_assertion_install NOLOGIN'
assert_result sauna_admin "$verify" t

# The reinstallation must not hide an extra grant inherited from an earlier definition.
query postgres -c 'ALTER ROLE sauna_assertion_install LOGIN;
    GRANT sauna_assertion_owner TO sauna_assertion_install WITH INHERIT FALSE, SET TRUE, ADMIN FALSE'
query sauna_admin -c 'GRANT CREATE ON SCHEMA passkey_assertion TO sauna_assertion_owner'
query sauna_assertion_install -c 'SET ROLE sauna_assertion_owner;
    GRANT EXECUTE ON FUNCTION passkey_assertion.lock_account(uuid) TO sauna_app'
install_assertion
query sauna_admin -c 'REVOKE CREATE ON SCHEMA passkey_assertion FROM sauna_assertion_owner'
query postgres -c 'REVOKE sauna_assertion_owner FROM sauna_assertion_install; ALTER ROLE sauna_assertion_install NOLOGIN'
assert_result sauna_admin "SELECT has_function_privilege('sauna_app','passkey_assertion.lock_account(uuid)','EXECUTE')" t
assert_result sauna_admin "$verify" f
query postgres -c 'ALTER ROLE sauna_assertion_install LOGIN;
    GRANT sauna_assertion_owner TO sauna_assertion_install WITH INHERIT FALSE, SET TRUE, ADMIN FALSE'
query sauna_assertion_install -c 'SET ROLE sauna_assertion_owner;
    REVOKE EXECUTE ON FUNCTION passkey_assertion.lock_account(uuid) FROM sauna_app'
query postgres -c 'REVOKE sauna_assertion_owner FROM sauna_assertion_install; ALTER ROLE sauna_assertion_install NOLOGIN'
assert_result sauna_admin "$verify" t

check_extra_grant() {
    assert_result sauna_admin "BEGIN; GRANT $1 TO $2; $verify ROLLBACK;" f
    assert_result sauna_admin "$verify" t
}
check_extra_grant 'SELECT (public_key_cose) ON public.passkey_credentials' sauna_app
check_extra_grant 'SELECT (public_key_cose) ON public.passkey_credentials' sauna_assertion
check_extra_grant 'SELECT (created_at) ON public.passkey_credentials' sauna_assertion_owner
check_extra_grant 'USAGE ON SCHEMA passkey_assertion' PUBLIC
check_extra_grant 'SELECT ON public.reservations' sauna_assertion
check_extra_grant 'SELECT ON public.passkey_credentials' sauna_app
check_extra_grant 'UPDATE (sign_count) ON public.passkey_credentials' PUBLIC
check_extra_grant 'SELECT (public_key_cose) ON public.passkey_credentials' sauna_checkout_east
check_extra_grant 'SELECT ON public.passkey_credentials' sauna_checkout_east
check_extra_grant 'CREATE ON SCHEMA public' sauna_app
check_extra_grant 'SELECT (challenge) ON public.workspace_link_intents' sauna_app
check_extra_grant 'INSERT (credential_id) ON public.workspace_link_authorizations' sauna_app
check_extra_grant 'SELECT (credential_id) ON public.workspace_link_authorizations' sauna_assertion
check_extra_grant 'INSERT (intent_id) ON public.workspace_link_handoffs' sauna_assertion
check_extra_grant 'SELECT (intent_id) ON public.workspace_link_consumptions' PUBLIC
check_extra_grant 'SELECT (user_id) ON public.workspace_link_authorizations' sauna_checkout_east
check_extra_grant 'SELECT ON public.workspace_link_handoffs' sauna_checkout_east
assert_result sauna_admin "BEGIN; GRANT SELECT (intent_id) ON public.workspace_link_handoffs TO sauna_app WITH GRANT OPTION;
    $verify ROLLBACK;" f
for missing in 'USAGE ON SCHEMA public FROM PUBLIC, sauna_app' \
    'INSERT (challenge) ON public.workspace_link_intents FROM sauna_app' \
    'SELECT (challenge) ON public.workspace_link_intents FROM sauna_assertion' \
    'INSERT (credential_id) ON public.workspace_link_authorizations FROM sauna_assertion' \
    'SELECT (intent_id) ON public.workspace_link_authorizations FROM sauna_assertion' \
    'SELECT (credential_id) ON public.workspace_link_authorizations FROM sauna_app'; do
    assert_result sauna_admin "BEGIN; REVOKE $missing; $verify ROLLBACK;" f
done
assert_result sauna_admin "$verify" t
assert_result sauna_admin "SELECT count(*) FROM pg_roles AS r WHERE rolname='sauna_assertion_install'
    AND NOT (rolcanlogin OR rolsuper OR rolinherit OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
    AND NOT has_schema_privilege(oid,'public','CREATE')
    AND NOT has_schema_privilege(oid,'passkey_assertion','USAGE,CREATE')
    AND NOT EXISTS (SELECT 1 FROM pg_auth_members m WHERE r.oid IN (m.roleid,m.member))" 1
assert_result postgres "SELECT count(*) FROM pg_stat_activity WHERE usename='sauna_assertion_install'" 0
if query sauna_assertion_install -c 'SELECT 1' > "$run_dir/assertion-denial.log" 2>&1; then exit 1; fi
grep -Fq 'role "sauna_assertion_install" is not permitted to log in' "$run_dir/assertion-denial.log"

user_a=41100000-0000-4000-8000-000000000001
user_b=41100000-0000-4000-8000-000000000002
id_a="decode('411001','hex')"
id_b="decode('411002','hex')"
id_c="decode('411003','hex')"
query sauna_app -c "BEGIN;
    INSERT INTO public.users(id) VALUES ('$user_a'),('$user_b');
    INSERT INTO public.passkey_accounts(user_id,user_handle)
        VALUES ('$user_a',decode(repeat('41',32),'hex')),('$user_b',decode(repeat('42',32),'hex'));
    INSERT INTO public.passkey_credentials(id,user_id,user_handle,public_key_cose,sign_count,backup_eligible,is_backed_up)
        VALUES ($id_a,'$user_a',decode(repeat('41',32),'hex'),decode('a0','hex'),42,true,false),
               ($id_b,'$user_b',decode(repeat('42',32),'hex'),decode('a1','hex'),2,false,false);
    COMMIT;"
add="INSERT INTO public.passkey_credentials(id,user_id,user_handle,public_key_cose,sign_count,backup_eligible,is_backed_up)
     VALUES ($id_c,'$user_a',decode(repeat('41',32),'hex'),decode('a2','hex'),0,false,false)"
expect_denial sauna_app "$add RETURNING public_key_cose IS NOT NULL"
expect_denial sauna_assertion "$add"
assert_result sauna_app "$add RETURNING id=$id_c" t
for role in sauna_app sauna_assertion; do
    assert_result "$role" "UPDATE public.passkey_credentials SET last_used_at=clock_timestamp() WHERE id=$id_a RETURNING id=$id_a" t
    expect_denial "$role" "UPDATE public.passkey_credentials SET last_used_at=clock_timestamp() WHERE id=$id_a RETURNING public_key_cose IS NOT NULL"
    expect_denial "$role" 'SELECT public_key_cose FROM public.passkey_credentials LIMIT 0'
    expect_denial "$role" 'SELECT * FROM public.passkey_credentials LIMIT 0'
    expect_denial "$role" 'SELECT passkey_assertion.require_verifier()'
    expect_denial "$role" 'SET ROLE sauna_assertion_owner'
    expect_denial "$role" 'SET ROLE sauna_admin'
done
expect_denial sauna_app 'SET ROLE sauna_assertion'
expect_denial sauna_assertion 'SET ROLE sauna_app'
expect_denial sauna_assertion 'SELECT id FROM public.reservations'
expect_denial sauna_assertion 'SELECT user_handle FROM public.passkey_accounts'
expect_denial sauna_assertion 'SELECT challenge FROM public.webauthn_challenges'
expect_denial sauna_assertion 'SELECT challenge FROM public.passkey_management_intents'
expect_denial sauna_assertion "UPDATE public.passkey_credentials SET public_key_cose=decode('a2','hex') WHERE id=$id_a"

account="SELECT count(*) FROM passkey_assertion.lock_account('$user_a')"
credential="SELECT count(*) FROM passkey_assertion.lock_credential('$user_a',$id_a)"
expect_denial sauna_app "$account"
expect_denial sauna_app "$credential"
expect_denial sauna_assertion "BEGIN ISOLATION LEVEL REPEATABLE READ; $credential"
assert_result sauna_assertion "SELECT count(*) FROM passkey_assertion.lock_account('$user_a')
    WHERE user_handle=decode(repeat('41',32),'hex')" 1
assert_result sauna_assertion "$credential WHERE user_id='$user_a' AND user_handle=decode(repeat('41',32),'hex')
    AND public_key_cose=decode('a0','hex') AND sign_count=42 AND backup_eligible" 1
assert_result sauna_assertion "SELECT count(*) FROM passkey_assertion.lock_credential('$user_a',$id_b)" 0
assert_result sauna_assertion "SELECT count(*) FROM passkey_assertion.lock_credential('$user_b',$id_a)" 0
assert_result sauna_assertion "SELECT count(*) FROM passkey_assertion.lock_credential(NULL,$id_a)" 0
assert_result sauna_assertion "SELECT count(*) FROM passkey_assertion.lock_credential('$user_a',NULL)" 0
assert_result sauna_assertion "SELECT count(*) FROM passkey_assertion.lock_credential('$user_a',decode('ff','hex'))" 0

# shellcheck source=scripts/workspace_link_replay.sh
source "$run_dir/scripts/workspace_link_replay.sh"

lock_user="SELECT 1 FROM public.passkey_accounts WHERE user_id='$user_a' FOR UPDATE"
lock_key="SELECT 1 FROM public.passkey_credentials WHERE id=$id_a FOR UPDATE"
revoke="UPDATE public.passkey_credentials SET revoked_at=clock_timestamp() WHERE id=$id_a"
race sauna_assertion "$account; $credential" $'1\n1' sauna_app "$lock_user" 1
race sauna_assertion "$account; $credential" $'1\n1' sauna_app "$lock_key" 1
race sauna_app "$lock_user" 1 sauna_assertion "$credential" 1 commit assertion_order
race sauna_app "$lock_user" 1 sauna_assertion "$account" assertion_revoked commit assertion_membership
assert_result sauna_admin "$verify" f
query postgres -c 'REVOKE sauna_assertion_extra FROM sauna_assertion'
assert_result sauna_admin "$verify" t
race sauna_app "$lock_key" 1 sauna_assertion "$credential" assertion_revoked commit assertion_membership
assert_result sauna_admin "$verify" f
query postgres -c 'REVOKE sauna_assertion_extra FROM sauna_assertion'
assert_result sauna_admin "$verify" t
race sauna_app "$revoke" '' sauna_assertion "$credential" 1 rollback
race sauna_app "$revoke" '' sauna_assertion "$credential" 0
assert_result sauna_assertion "$credential" 0
assert_result sauna_assertion "SELECT count(*) FROM passkey_assertion.lock_credential('$user_a',$id_c)" 1
printf 'Passkey assertion roles verified: restricted public keys, independent logins, account locks and revocation\n'
