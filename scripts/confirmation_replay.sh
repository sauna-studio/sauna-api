#!/usr/bin/env bash
set -euo pipefail
umask 077

run_dir=${1:?Expected migration replay directory}
[[ $(id -un) == postgres && $run_dir =~ ^/tmp/sauna-migration-run\.[A-Za-z0-9]+$ ]]
[[ $HOME == "$run_dir" && $(readlink -f "$run_dir") == "$run_dir" ]]
[[ $(stat -c %u "$run_dir") == "$(id -u)" && $(stat -c %a "$run_dir") == 700 ]]
[[ ! -L $run_dir/socket && ! -L $run_dir/cluster ]]
for variable in $(compgen -v); do
    case "$variable" in PG*|ATLAS*) unset "$variable" ;; esac
done
query() {
    psql --no-psqlrc --no-password --host="$run_dir/socket" --username="$1" --dbname=sauna_atlas_replay \
        --set=ON_ERROR_STOP=1 --set=VERBOSITY=verbose --quiet --tuples-only --no-align "${@:2}"
}
[[ $(query postgres -c 'SHOW data_directory') == "$run_dir/cluster" ]]
[[ $(query postgres -c 'SHOW listen_addresses') == '' ]]

# Only the fixed role lifecycle uses the bootstrap user. Neither the grants
# file nor the function definitions are evaluated by a superuser.
query postgres <<'SQL'
CREATE ROLE sauna_confirmation_owner NOLOGIN NOINHERIT;
CREATE ROLE sauna_checkout_install LOGIN NOINHERIT;
GRANT sauna_confirmation_owner TO sauna_checkout_install WITH INHERIT FALSE, SET TRUE, ADMIN FALSE;
CREATE ROLE sauna_checkout_east LOGIN NOINHERIT;
CREATE ROLE sauna_checkout_west LOGIN NOINHERIT;
CREATE ROLE sauna_checkout_unused LOGIN NOINHERIT;
SQL
[[ $(query sauna_admin -c "SELECT count(*) FROM pg_auth_members
    WHERE member='sauna_checkout_install'::regrole AND roleid='sauna_confirmation_owner'::regrole
      AND set_option AND NOT inherit_option AND NOT admin_option") == 1 ]]
query sauna_admin -c "BEGIN;
    CREATE SCHEMA checkout_confirmation;
    REVOKE ALL ON SCHEMA checkout_confirmation FROM PUBLIC;
    GRANT CREATE ON SCHEMA checkout_confirmation TO sauna_confirmation_owner;
    COMMIT;"
grant_reader() {
    query sauna_admin -c "BEGIN; $(cat "$run_dir/db/confirmation/001_reader_grants.sql") COMMIT;"
}
verify_reader() {
    local restricted
    restricted=$(query sauna_admin -c "
        WITH allowed(rel,cols) AS (VALUES
            ('checkout_confirmation_roles','role_oid role_name facility_id enabled'),
            ('checkout_attempts','facility_id reservation_id user_id create_key currency total_minor reservation_status state session_id payment_id created_at expires_at paid_at'),
            ('checkout_event_receipts','facility_id reservation_id event_id event_type paid session_id payment_id'),
            ('reservation_holds','facility_id reservation_id hold_id user_id reservation_status payment_status'),
            ('reservations','facility_id id user_id currency total_minor status created_at'),
            ('inventory_holds','facility_id id user_id state quote_id created_at expires_at'),
            ('cart_quotes','facility_id id user_id currency total_minor'),
            ('checkout_confirmation_history','facility_id reservation_id'),
            ('checkout_refund_evidence','facility_id reservation_id'),
            ('checkout_refund_history','facility_id reservation_id')
        ), tables AS (
            SELECT oid,relname::text AS rel,relowner FROM pg_class
            WHERE relnamespace='public'::regnamespace AND relkind IN ('r','v','m','p','f')
        ), expected AS (
            SELECT rel,unnest(string_to_array(cols,' ')) AS col FROM allowed
        ), actual AS (
            SELECT t.rel,a.attname::text AS col FROM tables t JOIN pg_attribute a ON a.attrelid=t.oid
            WHERE a.attnum>0 AND NOT a.attisdropped
              AND has_column_privilege('sauna_confirmation_owner',t.oid,a.attnum,'SELECT')
        )
        SELECT NOT EXISTS (SELECT FROM tables t
            WHERE t.relowner='sauna_confirmation_owner'::regrole OR
              has_table_privilege('sauna_confirmation_owner',t.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
              OR has_any_column_privilege('sauna_confirmation_owner',t.oid,'INSERT,UPDATE,REFERENCES,SELECT WITH GRANT OPTION'))
          AND NOT EXISTS (TABLE actual EXCEPT TABLE expected)
          AND NOT EXISTS (TABLE expected EXCEPT TABLE actual)")
    [[ $restricted == t ]]
}
grant_reader
verify_reader
query sauna_admin -c 'GRANT UPDATE (status) ON public.reservations TO sauna_confirmation_owner'
grant_reader
if verify_reader; then exit 1; fi
query sauna_admin -c 'REVOKE UPDATE (status) ON public.reservations FROM sauna_confirmation_owner'
verify_reader
query sauna_admin -c "SET statement_timeout='10s';
    $(cat "$run_dir/scripts/fixtures/confirmation_candidates.sql")"
# Leave the mapping intact, then give the replacement role the same EXECUTE
# permission. Its login name alone must not grant it the former facility.
query postgres <<'SQL'
ALTER ROLE sauna_checkout_unused RENAME TO sauna_checkout_retired;
ALTER ROLE sauna_checkout_retired NOLOGIN;
CREATE ROLE sauna_checkout_unused LOGIN NOINHERIT;
SQL
query sauna_admin -c 'GRANT USAGE ON SCHEMA checkout_confirmation TO sauna_checkout_east, sauna_checkout_west, sauna_checkout_unused'

signature='checkout_confirmation.candidates(uuid,uuid,text,integer)'
install_functions() {
    query sauna_checkout_install -c "BEGIN;
        SET LOCAL ROLE sauna_confirmation_owner;
        $(cat "$run_dir/db/confirmation/001_candidates.sql")
        GRANT EXECUTE ON FUNCTION $signature TO sauna_checkout_east, sauna_checkout_west, sauna_checkout_unused;
        COMMIT;"
}
definition() {
    query sauna_admin -c "SELECT pg_get_functiondef(oid) FROM pg_proc
        WHERE pronamespace='checkout_confirmation'::regnamespace ORDER BY proname"
}
verify_functions() {
    local verified
    verified=$(query sauna_admin -c "
        WITH procedures AS (
            SELECT p.* FROM pg_proc p WHERE pronamespace='checkout_confirmation'::regnamespace
        ), access AS (
            SELECT p.oid, array_agg(a.grantee ORDER BY a.grantee) AS grantees,
                   bool_and(a.privilege_type='EXECUTE' AND NOT a.is_grantable AND a.grantor=p.proowner) AS restricted
            FROM procedures p, aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a GROUP BY p.oid
        )
        SELECT (SELECT count(*) FROM procedures)=2 AND count(*)=2 AND bool_and((
            p.proowner='sauna_confirmation_owner'::regrole
            AND p.proconfig IS NOT DISTINCT FROM ARRAY['search_path=pg_catalog, pg_temp']
            AND p.prolang=(SELECT oid FROM pg_language WHERE lanname='plpgsql')
            AND a.restricted AND NOT p.proleakproof
            AND CASE p.oid
                WHEN 'checkout_confirmation.require_facility(uuid)'::regprocedure THEN
                    NOT p.prosecdef AND p.provolatile='s' AND p.prorettype='uuid'::regtype
                    AND a.grantees=ARRAY[p.proowner]
                WHEN '$signature'::regprocedure THEN
                    p.prosecdef AND p.provolatile='v' AND p.proretset AND p.prorettype='record'::regtype
                    AND p.proargnames=ARRAY['requested','after_reservation','after_event','page_size',
                        'facility_id','reservation_id','hold_id','quote_id','create_key','event_id','event_type',
                        'session_id','payment_id','currency','total_minor','created_at','expires_at','paid_at']
                    AND p.proallargtypes=ARRAY['uuid','uuid','text','integer','uuid','uuid','uuid','uuid','uuid',
                        'text','text','text','text','text','bigint','timestamptz','timestamptz','timestamptz']::regtype[]::oid[]
                    AND p.proargmodes::text='{i,i,i,i,t,t,t,t,t,t,t,t,t,t,t,t,t,t}'
                    AND a.grantees=ARRAY(SELECT oid FROM pg_roles WHERE rolname IN
                        ('sauna_confirmation_owner','sauna_checkout_east','sauna_checkout_west','sauna_checkout_unused')
                        ORDER BY oid)
                ELSE false END) IS TRUE)
        FROM procedures p JOIN access a ON a.oid=p.oid")
    [[ $verified == t && $(definition) == "$original" ]]
}

install_functions
original=$(definition)
[[ -n $original ]]
verify_functions
install_functions
verify_functions
# CREATE OR REPLACE retains grants. An unexpected grant must fail inspection.
query sauna_checkout_install -c "SET ROLE sauna_confirmation_owner; GRANT EXECUTE ON FUNCTION $signature TO sauna_app"
install_functions
if verify_functions; then exit 1; fi
query sauna_checkout_install -c "SET ROLE sauna_confirmation_owner; REVOKE EXECUTE ON FUNCTION $signature FROM sauna_app"
query sauna_admin -c 'REVOKE CREATE ON SCHEMA checkout_confirmation FROM sauna_confirmation_owner'
query postgres <<'SQL'
REVOKE sauna_confirmation_owner FROM sauna_checkout_install;
ALTER ROLE sauna_checkout_install NOLOGIN;
SQL
verify_functions
verify_reader
[[ $(query postgres -c "SELECT count(*) FROM pg_stat_activity WHERE usename='sauna_checkout_install'") == 0 ]]
[[ $(query sauna_admin -c "SELECT count(*) FROM pg_roles r WHERE rolname IN
    ('sauna_confirmation_owner','sauna_checkout_install','sauna_checkout_east','sauna_checkout_west','sauna_checkout_unused')
    AND NOT (rolsuper OR rolinherit OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
    AND rolcanlogin=(rolname IN ('sauna_checkout_east','sauna_checkout_west','sauna_checkout_unused'))
    AND NOT has_schema_privilege(oid,'public','CREATE')
    AND NOT has_schema_privilege(oid,'checkout_confirmation','CREATE')
    AND NOT EXISTS (SELECT FROM pg_auth_members m WHERE m.roleid=r.oid OR m.member=r.oid)") == 5 ]]

east='aaaaaaaa-0000-4000-8000-000000000001'
west='bbbbbbbb-0000-4000-8000-000000000001'
booking='10000000-0000-4000-8000-000000000001'
first="checkout_confirmation.candidates('$east',NULL,NULL,50)"
foreign="checkout_confirmation.candidates('$west',NULL,NULL,50)"
expect_denial() {
    if query "$1" -c "$2" > "$run_dir/confirmation-error.log" 2>&1; then return 1; fi
    grep -Fq "ERROR:  ${3:-42501}:" "$run_dir/confirmation-error.log"
}
expect_scope_denial() {
    expect_denial "$1" "$2"
    grep -Fq 'ERROR:  42501: Confirmation scope unavailable' "$run_dir/confirmation-error.log"
}

for role in sauna_app sauna_checkout_east sauna_checkout_west; do
    [[ $(query "$role" -c "SELECT current_user=session_user AND session_user='$role' AND inet_client_addr() IS NULL
        AND NOT has_table_privilege('public.checkout_confirmation_roles','SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
        AND NOT has_any_column_privilege('public.checkout_confirmation_roles','SELECT,INSERT,UPDATE,REFERENCES')") == t ]]
    expect_denial "$role" 'SELECT * FROM public.checkout_confirmation_roles'
    expect_denial "$role" 'UPDATE public.checkout_confirmation_roles SET enabled=true'
    expect_denial "$role" 'SET ROLE sauna_confirmation_owner'
    expect_denial "$role" 'SET ROLE sauna_admin'
done
expect_denial sauna_app 'SET ROLE sauna_checkout_east'
expect_denial sauna_app "SELECT * FROM $first"
for role in sauna_checkout_east sauna_checkout_west; do
    [[ $(query "$role" -c "SELECT count(*) FROM pg_class c WHERE relnamespace='public'::regnamespace AND relkind='r'
        AND (has_table_privilege(c.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
             OR has_any_column_privilege(c.oid,'SELECT,INSERT,UPDATE,REFERENCES'))") == 0 ]]
    expect_denial "$role" 'SET ROLE sauna_app'
    expect_denial "$role" 'SELECT * FROM public.checkout_event_receipts'
    expect_denial "$role" "UPDATE public.reservation_holds SET payment_status='paid'"
    expect_denial "$role" 'INSERT INTO public.checkout_confirmation_history DEFAULT VALUES'
    expect_denial "$role" "SELECT checkout_confirmation.require_facility('$east')"
done
expect_denial sauna_checkout_east 'SET ROLE sauna_checkout_west'
expect_scope_denial sauna_checkout_east "SELECT * FROM $foreign"
expect_scope_denial sauna_checkout_west "SELECT * FROM $first"
expect_scope_denial sauna_checkout_east 'SELECT * FROM checkout_confirmation.candidates(NULL,NULL,NULL,1)'
for level in 'REPEATABLE READ' 'SERIALIZABLE' 'READ UNCOMMITTED'; do
    expect_scope_denial sauna_checkout_east "BEGIN ISOLATION LEVEL $level; SELECT * FROM $first"
done
for args in "NULL,NULL,NULL" "NULL,NULL,0" "NULL,NULL,51" "NULL,'evt_a1',1" "'$booking',NULL,1" "'$booking','invalid',1"; do
    expect_denial sauna_checkout_east "SELECT * FROM checkout_confirmation.candidates('$east',$args)" 22023
done

# The original binding names a different OID. A matching OID with another
# name, or no registration, must also fail inside the function.
expect_scope_denial sauna_checkout_unused "SELECT * FROM $first"
query sauna_admin -c "UPDATE public.checkout_confirmation_roles
    SET role_oid='sauna_checkout_unused'::regrole::oid::bigint,role_name='sauna_checkout_retired'
    WHERE role_name='sauna_checkout_unused'"
expect_scope_denial sauna_checkout_unused "SELECT * FROM $first"
query sauna_admin -c "DELETE FROM public.checkout_confirmation_roles WHERE role_name='sauna_checkout_retired'"
expect_scope_denial sauna_checkout_unused "SELECT * FROM $first"

[[ $(query sauna_checkout_west -c "SELECT count(*)=1 AND bool_and(facility_id='$west' AND event_id='evt_b1')
    FROM $foreign") == t ]]
[[ $(query sauna_checkout_east -c "SELECT count(*)=50 AND count(DISTINCT event_id)=50
    AND bool_and(facility_id='$east' AND reservation_id='$booking' AND session_id='cs_test_a1'
        AND payment_id='pi_a1' AND currency='JPY' AND total_minor=100 AND paid_at=date_trunc('second',created_at)
        AND paid_at<expires_at AND expires_at<now()) AND max(event_id COLLATE \"C\")='evt_a1_a47'
    FROM $first") == t ]]
[[ $(query sauna_checkout_east -c "SELECT string_agg(event_id,',' ORDER BY position)
    FROM checkout_confirmation.candidates('$east','$booking','evt_a1_a47',50)
    WITH ORDINALITY AS c(facility_id,reservation_id,hold_id,quote_id,create_key,event_id,event_type,session_id,payment_id,
                         currency,total_minor,created_at,expires_at,paid_at,position)") == 'evt_a1_a49,evt_a2' ]]
[[ $(query sauna_checkout_east -c "SELECT count(*) FROM checkout_confirmation.candidates(
    '$east','10000000-0000-4000-8000-000000000002','evt_a2',50)") == 0 ]]

# Keep the same backend open across a committed revocation.
coproc READER {
    query sauna_checkout_east > "$run_dir/reader.log" 2>&1
}
reader_process=$READER_PID
input=${READER[1]}
printf '%s\n' "SELECT pg_backend_pid() AS original_pid, count(*) AS visible FROM $first" \
    '\gset' '\echo before-:visible' >&"$input"
deadline=$((SECONDS + 5))
until grep -Fxq 'before-50' "$run_dir/reader.log"; do
    [[ $SECONDS -lt $deadline ]] && kill -0 "$reader_process" 2>/dev/null || exit 1
    sleep 0.05
done
query sauna_admin -c "UPDATE public.checkout_confirmation_roles SET enabled=false WHERE role_name='sauna_checkout_east'"
printf '%s\n' 'SELECT 1 / ((pg_backend_pid()=:original_pid)::int);' "SELECT * FROM $first;" '\q' >&"$input"
if wait "$reader_process"; then exit 1; fi
grep -Fq 'ERROR:  42501: Confirmation scope unavailable' "$run_dir/reader.log"
printf 'Scoped confirmation candidates verified: role identity, revocation, page boundaries and payment evidence\n'
