#!/usr/bin/env bash
set -euo pipefail
umask 077

run_dir=${1:?Expected migration replay directory}
[[ $(id -un) == postgres ]]
case ${2:-replay} in
    replay)
        [[ $run_dir =~ ^/tmp/sauna-migration-run\.[A-Za-z0-9]+$ ]]
        database=sauna_atlas_replay
        ;;
    worker)
        [[ $run_dir =~ ^/tmp/sauna-confirmation\.[A-Za-z0-9]+$ ]]
        database=sauna_confirmation_worker_test
        ;;
    *) exit 1 ;;
esac
[[ $HOME == "$run_dir" && $(readlink -f "$run_dir") == "$run_dir" ]]
[[ $(stat -c %u "$run_dir") == "$(id -u)" && $(stat -c %a "$run_dir") == 700 ]]
[[ ! -L $run_dir/socket && ! -L $run_dir/cluster ]]
for variable in $(compgen -v); do
    case "$variable" in PG*|ATLAS*) unset "$variable" ;; esac
done
query() {
    local target=$database
    if [[ $1 == postgres ]]; then target=postgres; fi
    psql --no-psqlrc --no-password --host="$run_dir/socket" --username="$1" --dbname="$target" \
        --set=ON_ERROR_STOP=1 --set=VERBOSITY=verbose --quiet --tuples-only --no-align "${@:2}"
}
[[ $(query postgres -c 'SHOW data_directory') == "$run_dir/cluster" ]]
[[ $(query postgres -c 'SHOW listen_addresses') == '' ]]
if [[ $database == sauna_confirmation_worker_test ]]; then
    [[ $(query postgres -c 'SHOW sauna.disposable_confirmation') == on ]]
fi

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
grant_owner() {
    query sauna_admin -c "BEGIN;
        $(cat "$run_dir/db/confirmation/001_reader_grants.sql")
        $(cat "$run_dir/db/confirmation/002_writer_grants.sql")
        COMMIT;"
}
verify_owner() {
    local restricted
    restricted=$(query sauna_admin -c "
        WITH allowed(rel,readable,writable,appendable) AS (VALUES
            ('facilities','id','id',NULL),
            ('checkout_confirmation_roles','role_oid role_name facility_id enabled','role_oid',NULL),
            ('checkout_attempts','facility_id reservation_id user_id create_key currency total_minor reservation_status state session_id payment_id created_at expires_at paid_at','reservation_id',NULL),
            ('checkout_event_receipts','facility_id reservation_id event_id event_type paid session_id payment_id',NULL,NULL),
            ('reservation_holds','facility_id reservation_id hold_id user_id reservation_status payment_status','payment_status',NULL),
            ('reservations','facility_id id user_id currency total_minor status created_at','status',NULL),
            ('inventory_holds','facility_id id user_id state quote_id created_at expires_at','state',NULL),
            ('cart_quotes','facility_id id user_id currency total_minor issued_at expires_at','id',NULL),
            ('cart_quote_items','facility_id quote_id position product_id kind starts_at ends_at people tents unit_price_minor units total_minor','position',NULL),
            ('reservation_items','facility_id id reservation_id product_id quantity unit_price_minor starts_at ends_at','id',NULL),
            ('reservation_item_positions','facility_id reservation_id position item_id','position',NULL),
            ('inventory_hold_claims','facility_id hold_id quote_id position claim_id','claim_id',NULL),
            ('inventory_claims','facility_id id product_id product_kind starts_at ends_at released_at','id',NULL),
            ('checkout_confirmation_history','facility_id reservation_id kind',NULL,
              'facility_id reservation_id kind event_id session_id payment_id currency total_minor created_at expires_at paid_at reservation_status'),
            ('checkout_refund_evidence','facility_id reservation_id',NULL,NULL),
            ('cancellation_refund_dispatches','facility_id reservation_id',NULL,NULL),
            ('checkout_refund_history','facility_id reservation_id',NULL,NULL)
        ), tables AS (
            SELECT oid,relname::text AS rel,relowner FROM pg_class
            WHERE relnamespace='public'::regnamespace AND relkind IN ('r','v','m','p','f')
        ), expected AS (
            SELECT rel,priv,unnest(string_to_array(cols,' ')) AS col FROM allowed
            CROSS JOIN LATERAL (VALUES ('SELECT',readable),('UPDATE',writable),('INSERT',appendable)) AS g(priv,cols)
        ), actual AS (
            SELECT t.rel,g.priv,a.attname::text AS col FROM tables t JOIN pg_attribute a ON a.attrelid=t.oid
            CROSS JOIN (VALUES ('SELECT'),('UPDATE'),('INSERT')) AS g(priv)
            WHERE a.attnum>0 AND NOT a.attisdropped
              AND has_column_privilege('sauna_confirmation_owner',t.oid,a.attnum,g.priv)
        )
        SELECT NOT EXISTS (SELECT FROM tables t
            WHERE t.relowner='sauna_confirmation_owner'::regrole OR
              has_table_privilege('sauna_confirmation_owner',t.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
              OR has_any_column_privilege('sauna_confirmation_owner',t.oid,'REFERENCES,SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,UPDATE WITH GRANT OPTION'))
          AND NOT EXISTS (TABLE actual EXCEPT TABLE expected)
          AND NOT EXISTS (TABLE expected EXCEPT TABLE actual)")
    [[ $restricted == t ]]
}
grant_owner
verify_owner
query sauna_admin -c 'GRANT UPDATE (total_minor) ON public.reservations TO sauna_confirmation_owner'
grant_owner
if verify_owner; then exit 1; fi
query sauna_admin -c 'REVOKE UPDATE (total_minor) ON public.reservations FROM sauna_confirmation_owner'
query sauna_admin -c 'GRANT INSERT (paid) ON public.checkout_confirmation_history TO sauna_confirmation_owner'
grant_owner
if verify_owner; then exit 1; fi
query sauna_admin -c 'REVOKE INSERT (paid) ON public.checkout_confirmation_history FROM sauna_confirmation_owner'
verify_owner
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
allocation_grant=''
allocation_owners='ARRAY[p.proowner]'
if [[ $database == sauna_atlas_replay ]]; then
    # Only the socket replay shares this invoker-only predicate with
    # the cancellation owners. No such roles in the Swift confirmation VM.
    query postgres -c 'CREATE ROLE sauna_cancellation_owner NOLOGIN NOINHERIT; CREATE ROLE sauna_release_owner NOLOGIN NOINHERIT; CREATE ROLE sauna_dispatch_owner NOLOGIN NOINHERIT'
    allocation_grant='GRANT EXECUTE ON FUNCTION checkout_confirmation.allocations_match(uuid,uuid,uuid,uuid,bigint) TO sauna_cancellation_owner,sauna_release_owner,sauna_dispatch_owner;'
    allocation_owners="ARRAY(SELECT oid FROM pg_roles WHERE rolname IN ('sauna_confirmation_owner','sauna_cancellation_owner','sauna_release_owner','sauna_dispatch_owner') ORDER BY oid)"
fi
arguments='uuid,uuid,uuid,uuid,uuid,text,text,text,text,text,bigint,bigint,bigint,bigint'
apply_signature="checkout_confirmation.apply($arguments,text)"
outcome_signature="checkout_confirmation.outcome($arguments)"
install_functions() {
    query sauna_checkout_install -c "BEGIN;
        SET LOCAL ROLE sauna_confirmation_owner;
        $(cat "$run_dir/db/confirmation/001_candidates.sql")
        $(cat "$run_dir/db/confirmation/002_allocations.sql")
        $(cat "$run_dir/db/confirmation/002_outcome.sql")
        $(cat "$run_dir/db/confirmation/002_apply.sql")
        $allocation_grant
        GRANT EXECUTE ON FUNCTION $signature, $apply_signature, $outcome_signature
            TO sauna_checkout_east, sauna_checkout_west, sauna_checkout_unused;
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
        SELECT (SELECT count(*) FROM procedures)=5 AND count(*)=5 AND bool_and((
            p.proowner='sauna_confirmation_owner'::regrole
            AND p.proconfig IS NOT DISTINCT FROM ARRAY['search_path=pg_catalog, pg_temp']
            AND p.prolang=(SELECT oid FROM pg_language WHERE lanname='plpgsql')
            AND a.restricted AND NOT p.proleakproof
            AND CASE
                WHEN p.oid='checkout_confirmation.require_facility(uuid)'::regprocedure THEN
                    NOT p.prosecdef AND p.provolatile='s' AND p.prorettype='uuid'::regtype
                    AND a.grantees=ARRAY[p.proowner]
                WHEN p.oid='checkout_confirmation.allocations_match(uuid,uuid,uuid,uuid,bigint)'::regprocedure THEN
                    NOT p.prosecdef AND p.provolatile='s' AND NOT p.proretset AND p.prorettype='boolean'::regtype
                    AND a.grantees=$allocation_owners
                WHEN p.oid IN ('$apply_signature'::regprocedure,'$outcome_signature'::regprocedure) THEN
                    p.prosecdef AND p.provolatile='v' AND p.proretset AND p.prorettype='record'::regtype
                    AND p.proargnames=ARRAY['requested','booking','expected_hold','expected_quote','expected_key',
                        'expected_event','expected_type','expected_session','expected_payment','expected_currency',
                        'expected_total','created_us','expires_us','paid_us'] ||
                        (CASE WHEN p.proname='apply' THEN ARRAY['decision'] ELSE ARRAY[]::text[] END) ||
                        ARRAY['status','refund_observed','dispute_observed']
                    AND p.proallargtypes=ARRAY(SELECT unnest(p.proargtypes)) || ARRAY['text','boolean','boolean']::regtype[]::oid[]
                    AND p.proargmodes::text=CASE WHEN p.proname='apply' THEN '{i,i,i,i,i,i,i,i,i,i,i,i,i,i,i,t,t,t}'
                                                ELSE '{i,i,i,i,i,i,i,i,i,i,i,i,i,i,t,t,t}' END
                    AND a.grantees=ARRAY(SELECT oid FROM pg_roles WHERE rolname IN
                        ('sauna_confirmation_owner','sauna_checkout_east','sauna_checkout_west','sauna_checkout_unused')
                        ORDER BY oid)
                WHEN p.oid='$signature'::regprocedure THEN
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
verify_owner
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
check_revocation() {
    local reader_process input deadline
    : > "$run_dir/reader.log"
    coproc READER {
        query sauna_checkout_east > "$run_dir/reader.log" 2>&1
    }
    reader_process=$READER_PID
    input=${READER[1]}
    printf '%s\n' "SELECT pg_backend_pid() AS original_pid, count(*) AS visible FROM ($1) AS visible_rows" \
        '\gset' '\echo before-:visible' >&"$input"
    deadline=$((SECONDS + 5))
    until grep -Fxq "before-$2" "$run_dir/reader.log"; do
        [[ $SECONDS -lt $deadline ]] && kill -0 "$reader_process" 2>/dev/null || exit 1
        sleep 0.05
    done
    query sauna_admin -c "UPDATE public.checkout_confirmation_roles SET enabled=false WHERE role_name='sauna_checkout_east'"
    printf '%s\n' 'SELECT 1 / ((pg_backend_pid()=:original_pid)::int);' "$1;" '\q' >&"$input"
    if wait "$reader_process"; then exit 1; fi
    grep -Fq 'ERROR:  42501: Confirmation scope unavailable' "$run_dir/reader.log"
}
check_revocation "SELECT * FROM $first" 50
printf 'Scoped confirmation candidates verified: role identity, revocation, page boundaries and payment evidence\n'

query sauna_admin -c "SET statement_timeout='10s'; $(cat "$run_dir/scripts/fixtures/confirmation_effects.sql")"
if [[ $database == sauna_confirmation_worker_test ]]; then
    # Keep intact bookings for the Swift client. The microsecond must survive
    # the read and all subsequent binds without a floating-point round trip.
    query sauna_admin -c "UPDATE public.checkout_attempts SET paid_at=paid_at+interval '1 microsecond'
        WHERE facility_id='$east' AND reservation_id='20000000-0000-4000-8000-000000000002'"
    [[ $(query sauna_checkout_east -c "SELECT count(*) FROM checkout_confirmation.candidates(
        '$east','10000000-0000-4000-8000-000000000002','evt_a2',50)") == 50 ]]
    exit 0
fi
effect_target() {
    local suffix
    printf -v suffix '%012d' "$1"
    reservation="20000000-0000-4000-8000-$suffix"
    hold="30000000-0000-4000-8000-$suffix"
    quote="40000000-0000-4000-8000-$suffix"
    key="50000000-0000-4000-8000-$suffix"
    target="'$east','$reservation','$hold','$quote','$key','evt_effect_$1','checkout.session.completed','cs_test_effect_$1','pi_effect_$1','JPY',1000,1577836800123456,1577837700000000,1577836800000000"
    confirm="SELECT * FROM checkout_confirmation.apply($target,'confirm')"
    refund="SELECT * FROM checkout_confirmation.apply($target,'refund_observed')"
    dispute="SELECT * FROM checkout_confirmation.apply($target,'dispute_observed')"
    outcome="SELECT * FROM checkout_confirmation.outcome($target)"
}
assert_result() {
    local result
    result=$(query "$1" -c "$2")
    [[ $result == "$3" ]]
}
check_booking() {
    assert_result sauna_admin "SELECT count(*)=1 AND bool_and(
        r.status='$1' AND l.reservation_status=r.status AND a.reservation_status=r.status AND h.state=r.status
        AND a.state='paid_on_time' AND l.payment_status='$2' AND h.id='$hold'
        AND (SELECT count(*) FROM public.checkout_confirmation_history c
             WHERE c.facility_id=r.facility_id AND c.reservation_id=r.id)=$3
        AND (SELECT count(*) FROM public.inventory_hold_claims hc
             JOIN public.inventory_claims c ON c.facility_id=hc.facility_id AND c.id=hc.claim_id
             WHERE hc.facility_id=h.facility_id AND hc.hold_id=h.id AND c.released_at IS NULL)=$4)
        FROM public.reservations r
        JOIN public.reservation_holds l ON l.facility_id=r.facility_id AND l.reservation_id=r.id
        JOIN public.inventory_holds h ON h.facility_id=l.facility_id AND h.id=l.hold_id
        JOIN public.checkout_attempts a ON a.facility_id=l.facility_id AND a.reservation_id=r.id
        WHERE r.facility_id='$east' AND r.id='$reservation'" t
}

effect_target 1
for request in "$confirm" "$refund" "$outcome"; do
    expect_denial sauna_app "$request"
    expect_scope_denial sauna_checkout_west "$request"
    expect_scope_denial sauna_checkout_unused "$request"
    expect_scope_denial sauna_checkout_east "${request/$east/$west}"
    for level in 'REPEATABLE READ' 'SERIALIZABLE' 'READ UNCOMMITTED'; do
        expect_scope_denial sauna_checkout_east "BEGIN ISOLATION LEVEL $level; $request"
    done
done
expect_denial sauna_checkout_east "SELECT checkout_confirmation.allocations_match('$east','$reservation','$hold','$quote',1000)"
expect_denial sauna_checkout_east "SELECT * FROM checkout_confirmation.apply($target,NULL)" 22023
expect_denial sauna_checkout_east "SELECT * FROM checkout_confirmation.apply($target,'release')" 22023
assert_result sauna_checkout_east "$outcome" 'pending|f|f'
assert_result sauna_checkout_east "$confirm" 'confirmed|f|f'
check_booking confirmed paid 1 6
assert_result sauna_checkout_east "$confirm" 'confirmed|f|f'
assert_result sauna_checkout_east "$outcome" 'confirmed|f|f'
assert_result sauna_checkout_east "$refund" 'confirmed|t|f'
assert_result sauna_checkout_east "$dispute" 'confirmed|t|t'
check_booking confirmed paid 3 6

reject_target() {
    [[ $1 != "$target" ]]
    assert_result sauna_checkout_east "SELECT count(*) FROM (
        SELECT * FROM checkout_confirmation.apply($1,'confirm')
        UNION ALL SELECT * FROM checkout_confirmation.apply($1,'refund_observed')
        UNION ALL SELECT * FROM checkout_confirmation.outcome($1)
    ) AS mismatch" 0
}
effect_target 2
IFS=, read -r -a parts <<< "$target"
replacements=("" "'$hold'" "'$quote'" "'$reservation'" "'$reservation'" "'evt_unpaid_2'"
    "'checkout.session.async_payment_succeeded'" "'cs_test_effect_1'" "'pi_effect_1'"
    "'USD'" 999 1577836800123455 1577837700000001 1577836800000001)
for ((i=1; i<${#parts[@]}; i++)); do
    for replacement in NULL "${replacements[i]}"; do
        changed=("${parts[@]}")
        changed[i]=$replacement
        reject_target "$(IFS=,; printf '%s' "${changed[*]}")"
    done
done
reject_target "${target/evt_effect_2/evt_effect_1}"
check_booking pending_payment not_started 0 6
assert_result sauna_checkout_east "SELECT * FROM checkout_confirmation.apply(
    $target,'refund_and_dispute_observed')" 'pending|t|t'
assert_result sauna_checkout_east "$confirm" 'pending|t|t'
assert_result sauna_checkout_east "$refund" 'pending|t|t'
assert_result sauna_checkout_east "$dispute" 'pending|t|t'
check_booking pending_payment not_started 2 6

# Reject only the last write to prove the three status changes roll back.
effect_target 3
query sauna_admin -c "ALTER TABLE public.checkout_confirmation_history
    ADD CONSTRAINT fail_last_confirmation_write CHECK (reservation_id<>'$reservation')"
expect_denial sauna_checkout_east "$confirm" 23514
grep -Fq 'fail_last_confirmation_write' "$run_dir/confirmation-error.log"
check_booking pending_payment not_started 0 6
assert_result sauna_checkout_east "$outcome" 'pending|f|f'
query sauna_admin -c 'ALTER TABLE public.checkout_confirmation_history DROP CONSTRAINT fail_last_confirmation_write'
# Ignore the committing connection's response. The next connection must
# observe the saved result, even via another verified success event.
query sauna_checkout_east -c "BEGIN; $confirm; COMMIT" > /dev/null
second=${target/evt_effect_3/evt_again_3}
second=${second/checkout.session.completed/checkout.session.async_payment_succeeded}
assert_result sauna_checkout_east "SELECT * FROM checkout_confirmation.outcome($second)" 'confirmed|f|f'
assert_result sauna_checkout_east "SELECT * FROM checkout_confirmation.apply($second,'confirm')" 'confirmed|f|f'
assert_result sauna_admin "SELECT event_id FROM public.checkout_confirmation_history
    WHERE facility_id='$east' AND reservation_id='$reservation'" evt_effect_3
reject_target "${target/pi_effect_3/pi_effect_2}"
check_booking confirmed paid 1 6

invalid_lines() {
    query sauna_admin -c "$1"
    assert_result sauna_checkout_east "SELECT count(*) FROM ($confirm) AS invalid" 0
    check_booking pending_payment not_started 0 "$2"
}
effect_target 4
invalid_lines "UPDATE public.reservation_items SET quantity=quantity+1 WHERE reservation_id='$reservation'" 6
effect_target 5
invalid_lines "UPDATE public.reservation_items SET unit_price_minor=unit_price_minor+1
    WHERE reservation_id='$reservation'" 6
effect_target 6
invalid_lines "DELETE FROM public.reservation_item_positions WHERE reservation_id='$reservation' AND position=2" 6
effect_target 7
invalid_lines "INSERT INTO public.reservation_items(facility_id,reservation_id,product_id,product_name_snapshot,
    quantity,unit_price_minor,starts_at,ends_at) SELECT facility_id,reservation_id,product_id,product_name_snapshot,
    quantity,unit_price_minor,starts_at,ends_at FROM public.reservation_items
    WHERE reservation_id='$reservation' AND unit_price_minor=0" 6
effect_target 8
invalid_lines "UPDATE public.inventory_claims SET released_at=clock_timestamp()
    WHERE id IN (SELECT claim_id FROM public.inventory_hold_claims WHERE hold_id='$hold' AND position=1)" 4
assert_result sauna_checkout_east "$refund" 'pending|t|f'
check_booking pending_payment not_started 1 4
effect_target 9
invalid_lines "UPDATE public.inventory_claims SET ends_at=ends_at+interval '1 minute'
    WHERE id IN (SELECT claim_id FROM public.inventory_hold_claims WHERE hold_id='$hold' AND position=0)" 6
effect_target 10
invalid_lines "DELETE FROM public.inventory_hold_claims WHERE hold_id='$hold' AND position=2" 5
effect_target 11
invalid_lines "WITH extra AS (INSERT INTO public.inventory_claims(facility_id,product_id,product_kind,resource_id,
    resource_capacity,starts_at,ends_at,seat_slots)
    SELECT facility_id,product_id,product_kind,resource_id,resource_capacity,starts_at,ends_at,int4range(4,5)
    FROM public.inventory_claims WHERE id IN (SELECT claim_id FROM public.inventory_hold_claims
    WHERE hold_id='$hold' AND position=0) LIMIT 1 RETURNING facility_id,id)
    INSERT INTO public.inventory_hold_claims SELECT facility_id,'$hold','$quote',0,id FROM extra" 7
effect_target 12
invalid_lines "UPDATE public.cart_quote_items SET people=1 WHERE quote_id='$quote' AND position=2" 6
effect_target 13
invalid_lines "UPDATE public.reservation_items SET starts_at=starts_at+interval '1 minute'
    WHERE reservation_id='$reservation'" 6
effect_target 14
invalid_lines "UPDATE public.cart_quotes SET expires_at=(SELECT min(starts_at) FROM public.cart_quote_items
    WHERE quote_id='$quote')+interval '1 minute' WHERE id='$quote'" 6
effect_target 15
query sauna_admin -c "INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind)
    VALUES ('$east','$reservation','observed')"
assert_result sauna_checkout_east "$confirm" 'inconsistent|f|f'
check_booking pending_payment not_started 0 6
effect_target 16
query sauna_app -c "UPDATE public.reservations SET total_minor=1010 WHERE id='$reservation'"
assert_result sauna_checkout_east "$confirm" 'inconsistent|f|f'
assert_result sauna_checkout_east "$dispute" 'inconsistent|f|t'
query sauna_app -c "UPDATE public.reservations SET total_minor=1000 WHERE id='$reservation'"
assert_result sauna_checkout_east "$confirm" 'pending|f|t'
check_booking pending_payment not_started 1 6
effect_target 17
expect_denial sauna_app "UPDATE public.checkout_attempts SET created_at=created_at WHERE reservation_id='$reservation'"
query sauna_admin -c "UPDATE public.checkout_attempts SET paid_at=paid_at-interval '1 microsecond'
    WHERE reservation_id='$reservation'"
assert_result sauna_checkout_east "SELECT count(*) FROM ($confirm) AS changed_time" 0
assert_result sauna_checkout_east "SELECT count(*) FROM (${confirm/1577836800000000/1577836799999999}) AS before_start" 0
check_booking pending_payment not_started 0 6

# Keep the subtotal and both snapshots equal while violating the required
# number of tent nights, people per slot or whole-minute slot lengths.
invalid_units() {
    effect_target "$1"
    invalid_lines "UPDATE public.cart_quote_items SET units=$3,unit_price_minor=$4
        WHERE quote_id='$quote' AND position=$2;
        UPDATE public.reservation_items SET quantity=$3,unit_price_minor=$4
        WHERE reservation_id='$reservation' AND id IN (SELECT item_id FROM public.reservation_item_positions
            WHERE reservation_id='$reservation' AND position=$2)" 6
}
invalid_units 26 1 2 200
invalid_units 27 0 4 150
invalid_units 28 2 7 0
invalid_units 29 1 4 100
effect_target 30
assert_result sauna_checkout_east "$confirm" 'confirmed|f|f'
check_booking confirmed paid 1 6
extend_period() {
    effect_target "$1"
    query sauna_admin -c "UPDATE public.cart_quote_items SET ends_at=ends_at+interval '$3'
            WHERE quote_id='$quote' AND position=$2;
        UPDATE public.reservation_items SET ends_at=ends_at+interval '$3' WHERE reservation_id='$reservation'
            AND id IN (SELECT item_id FROM public.reservation_item_positions WHERE reservation_id='$reservation' AND position=$2);
        UPDATE public.inventory_claims SET ends_at=ends_at+interval '$3'
            WHERE id IN (SELECT claim_id FROM public.inventory_hold_claims WHERE hold_id='$hold' AND position=$2)"
}
extend_period 31 1 '24 hours'
assert_result sauna_checkout_east "SELECT count(*) FROM ($confirm) AS extra_night" 0
check_booking pending_payment not_started 0 6
extend_period 32 2 '8 hours 2 minutes'
assert_result sauna_checkout_east "SELECT count(*) FROM ($confirm) AS past_midnight" 0
check_booking pending_payment not_started 0 6
extend_period 33 2 '8 hours'
assert_result sauna_checkout_east "$confirm" 'confirmed|f|f'
check_booking confirmed paid 1 6

# Don't use a delay to infer a race. Keep the first transaction open until
# PostgreSQL reports it as a blocker of the second backend.
wait_for_backend() {
    local until_time=$((SECONDS+5))
    until grep -Eq '^backend-[1-9][0-9]*$' "$1"; do
        [[ $SECONDS -lt $until_time ]] && kill -0 "$2" 2>/dev/null || return 1
        sleep 0.05
    done
    sed -n 's/^backend-//p' "$1"
}
race() {
    local first_file="$run_dir/first.log" second_file="$run_dir/second.log"
    local first_process second_process first_backend second_backend pipe deadline
    : > "$first_file"
    : > "$second_file"
    coproc HOLDER { query "$1" > "$first_file" 2>&1; }
    first_process=$HOLDER_PID
    pipe=${HOLDER[1]}
    printf '%s\n' "BEGIN; SET LOCAL idle_in_transaction_session_timeout='20s'; SET LOCAL statement_timeout='10s';" \
        "$2;" 'SELECT pg_backend_pid() AS backend' '\gset' '\echo backend-:backend' >&"$pipe"
    first_backend=$(wait_for_backend "$first_file" "$first_process")
    printf '%s\n' "SET statement_timeout='12s';" 'SELECT pg_backend_pid() AS backend' '\gset' \
        '\echo backend-:backend' "$5;" | query "$4" > "$second_file" 2>&1 &
    second_process=$!
    second_backend=$(wait_for_backend "$second_file" "$second_process")
    [[ $first_backend =~ ^[0-9]+$ && $second_backend =~ ^[0-9]+$ && $first_backend != "$second_backend" ]]
    deadline=$((SECONDS+5))
    until [[ $(query sauna_admin -c "SELECT $first_backend=ANY(pg_blocking_pids($second_backend))") == t ]]; do
        [[ $SECONDS -lt $deadline ]] && kill -0 "$first_process" "$second_process" 2>/dev/null || exit 1
        sleep 0.05
    done
    if [[ ${8:-} == cancellation_expiry ]]; then wait_for_cancellation_expiry; fi
    if [[ ${8:-} == staff_order ]]; then
        assert_result sauna_admin "${membership_key:?Expected membership} FOR UPDATE NOWAIT" 1
    fi
    if [[ ${8:-} == dispatch_membership ]]; then
        [[ $database == sauna_atlas_replay && $4 == sauna_dispatch_west ]]
        query postgres -c 'GRANT sauna_dispatch_extra TO sauna_dispatch_west'
    fi
    if [[ ${8:-} == release_membership ]]; then
        [[ $database == sauna_atlas_replay && $4 == sauna_release_east ]]
        query postgres -c 'GRANT sauna_release_extra TO sauna_release_east'
    fi
    if [[ ${8:-} == policy_membership ]]; then
        [[ $database == sauna_atlas_replay && $4 == sauna_admin ]]
        query postgres -c 'GRANT sauna_policy_extra TO sauna_admin'
    fi
    if [[ ${8:-} == assertion_order ]]; then
        [[ $database == sauna_atlas_replay && $4 == sauna_assertion ]]
        assert_result sauna_app "${lock_key:?Expected credential lock} NOWAIT" 1
    fi
    if [[ ${8:-} == assertion_membership ]]; then
        [[ $database == sauna_atlas_replay && $4 == sauna_assertion ]]
        query postgres -c 'GRANT sauna_assertion_extra TO sauna_assertion'
    fi
    if [[ ${8:-} == refund_advisory ]]; then
        assert_result sauna_admin "SELECT count(*) FROM pg_locks WHERE pid=$second_backend AND NOT granted
            AND locktype='advisory' AND $first_backend=ANY(pg_blocking_pids(pid))" 1
    fi
    if [[ ${7:-commit} == rollback ]]; then
        printf '%s\n' 'ROLLBACK;' '\q' >&"$pipe"
    else
        printf '%s\n' 'COMMIT;' '\q' >&"$pipe"
    fi
    wait "$first_process"
    local first_result
    first_result=$(sed "/^backend-$first_backend\$/d" "$first_file")
    if [[ $3 == same_result && $6 == same_result ]]; then
        [[ -n $first_result && ${7:-commit} == commit ]]
        wait "$second_process"
        [[ $(sed "/^backend-$second_backend\$/d" "$second_file") == "$first_result" ]]
        return
    fi
    [[ $first_result == "$3" ]]
    if [[ $6 == revoked ]]; then
        if wait "$second_process"; then exit 1; fi
        grep -Fq 'ERROR:  42501: Confirmation scope unavailable' "$second_file"
    elif [[ $6 == assertion_revoked ]]; then
        if wait "$second_process"; then exit 1; fi
        grep -Fq 'ERROR:  42501: Passkey verification unavailable' "$second_file"
    elif [[ $6 == cancellation_revoked ]]; then
        if wait "$second_process"; then exit 1; fi
        grep -Fq 'ERROR:  42501: Cancellation scope unavailable' "$second_file"
    elif [[ $6 == history_revoked ]]; then
        if wait "$second_process"; then exit 1; fi
        grep -Fq 'ERROR:  28000: Customer session unavailable' "$second_file"
    elif [[ $6 == refunds_revoked ]]; then
        if wait "$second_process"; then exit 1; fi
        grep -Fq 'ERROR:  P0002: Facility unavailable' "$second_file"
    elif [[ $6 == policy_revoked || $6 == policy_overlap ]]; then
        if wait "$second_process"; then exit 1; fi
        if [[ $6 == policy_revoked ]]; then
            grep -Fq 'ERROR:  P0205: Unexpected policy owner' "$second_file"
        else
            grep -Fq 'ERROR:  P0205: Policy overlaps an existing reservation' "$second_file"
        fi
    elif [[ $6 == dispatch_revoked ]]; then
        if wait "$second_process"; then exit 1; fi
        grep -Fq 'ERROR:  42501: Refund scope unavailable' "$second_file"
    elif [[ $6 == release_revoked ]]; then
        if wait "$second_process"; then exit 1; fi
        grep -Fq 'ERROR:  42501: Release scope unavailable' "$second_file"
    elif [[ $6 == cancellation_refund_binding_fk || $6 == checkout_refund_binding_fk ]]; then
        if wait "$second_process"; then exit 1; fi
        grep -Fq 'ERROR:  23503:' "$second_file"
        grep -Fq "constraint \"$6\"" "$second_file"
    else
        wait "$second_process"
        [[ $(sed "/^backend-$second_backend\$/d" "$second_file") == "$6" ]]
    fi
}
effect_target 18
race sauna_checkout_east "$confirm" 'confirmed|f|f' sauna_checkout_east "$confirm" 'confirmed|f|f'
check_booking confirmed paid 1 6
effect_target 19
race sauna_checkout_east "$refund" 'pending|t|f' sauna_checkout_east "$confirm" 'pending|t|f'
assert_result sauna_checkout_east "$outcome" 'pending|t|f'
check_booking pending_payment not_started 1 6
effect_target 20
race sauna_checkout_east "$confirm" 'confirmed|f|f' sauna_checkout_east "$dispute" 'confirmed|f|t'
assert_result sauna_checkout_east "$outcome" 'confirmed|f|t'
check_booking confirmed paid 2 6
effect_target 21
race sauna_app "UPDATE public.reservation_items SET quantity=quantity+1 WHERE reservation_id='$reservation'" \
    '' sauna_checkout_east "SELECT count(*) FROM ($confirm) AS stale" 0
check_booking pending_payment not_started 0 6
effect_target 22
race sauna_app "UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE id IN
    (SELECT claim_id FROM public.inventory_hold_claims WHERE hold_id='$hold' AND position=2)" \
    '' sauna_checkout_east "SELECT count(*) FROM ($confirm) AS stale" 0
check_booking pending_payment not_started 0 5
effect_target 23
race sauna_app "INSERT INTO public.reservation_items(facility_id,reservation_id,product_id,product_name_snapshot,
    quantity,unit_price_minor,starts_at,ends_at) SELECT facility_id,reservation_id,product_id,product_name_snapshot,
    quantity,unit_price_minor,starts_at,ends_at FROM public.reservation_items
    WHERE reservation_id='$reservation' AND unit_price_minor=0" \
    '' sauna_checkout_east "SELECT count(*) FROM ($confirm) AS stale" 0
check_booking pending_payment not_started 0 6
effect_target 24
race sauna_app "INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind)
    VALUES ('$east','$reservation','observed')" '' sauna_checkout_east "$confirm" 'inconsistent|f|f'
check_booking pending_payment not_started 0 6
effect_target 20
check_revocation "$outcome" 1
query sauna_admin -c "UPDATE public.checkout_confirmation_roles SET enabled=true WHERE role_name='sauna_checkout_east'"
effect_target 25
race sauna_admin "UPDATE public.checkout_confirmation_roles SET enabled=false WHERE role_name='sauna_checkout_east'" \
    '' sauna_checkout_east "$confirm" revoked
expect_scope_denial sauna_checkout_east "$outcome"
expect_scope_denial sauna_checkout_east "$dispute"
check_booking pending_payment not_started 0 6
printf 'Confirmation effects verified: payment identity, rollback, reread, allocation checks, races and revocation\n'

# Replay-only DDL fixtures. No login is granted the cancellation writer's
# future privileges. The owner here cannot authorize a real cancellation.
query sauna_admin -c "BEGIN; SET LOCAL statement_timeout='10s';
    $(cat "$run_dir/scripts/fixtures/cancellation_history.sql")
    COMMIT;"

cancellation_insert() {
    local site="01900000-0000-4000-8000-0000000000$1"
    printf '%s' "WITH saved AS (
        INSERT INTO public.reservation_cancellations
        SELECT h.facility_id,h.reservation_id,'$2',t.user_id,l.hold_id,h.kind,h.payment_id,h.currency,h.total_minor,
               t.reservation_created_at,h.created_at,h.expires_at,h.recorded_at,
               t.policy_effective_at,t.customer_rule,i.id,i.starts_at,i.starts_at-interval '24 hours',0,h.total_minor
        FROM public.checkout_confirmation_history AS h
        JOIN public.reservation_cancellation_terms AS t USING (facility_id,reservation_id)
        JOIN public.reservation_holds AS l USING (facility_id,reservation_id,user_id)
        JOIN public.reservation_items AS i USING (facility_id,reservation_id)
        WHERE h.facility_id='$site' AND h.kind='confirmed' AND i.unit_price_minor=0
        ON CONFLICT DO NOTHING RETURNING 1
    ) SELECT count(*) FROM saved"
}
request_a='01900000-0001-4000-8000-000000000001'
request_b='01900000-0001-4000-8000-000000000002'
request_c='01900000-0001-4000-8000-000000000003'
race sauna_admin "$(cancellation_insert 04 "$request_a")" 1 sauna_admin "$(cancellation_insert 04 "$request_b")" 1 rollback
assert_result sauna_admin "SELECT request_id FROM public.reservation_cancellations
    WHERE facility_id='01900000-0000-4000-8000-000000000004'" "$request_b"
race sauna_admin "$(cancellation_insert 05 "$request_a")" 1 sauna_admin "$(cancellation_insert 05 "$request_c")" 0
race sauna_admin "$(cancellation_insert 13 "$request_c")" 1 sauna_admin "$(cancellation_insert 14 "$request_c")" 0
assert_result sauna_admin "SELECT count(*) FROM public.reservation_cancellations
    WHERE request_id='$request_c' AND facility_id='01900000-0000-4000-8000-000000000013'" 1

start_refund="WITH saved AS (
    INSERT INTO public.cancellation_refund_starts
    SELECT facility_id,reservation_id,request_id,refund_minor,accepted_at,gen_random_uuid(),accepted_at
    FROM public.reservation_cancellations WHERE request_id='$request_a'
    ON CONFLICT DO NOTHING RETURNING 1
) SELECT count(*) FROM saved"
race sauna_admin "$start_refund" 1 sauna_admin "$start_refund" 0
query sauna_admin -c "INSERT INTO public.cancellation_refund_starts
    SELECT facility_id,reservation_id,request_id,refund_minor,accepted_at,gen_random_uuid(),accepted_at
    FROM public.reservation_cancellations WHERE request_id='$request_b'"
query sauna_admin -c "INSERT INTO public.refund_bindings(refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,request_id)
    SELECT 're_cancel_race',a.facility_id,a.reservation_id,a.payment_id,a.paid_at,a.expires_at,s.request_id
    FROM public.checkout_attempts a JOIN public.cancellation_refund_starts s USING (facility_id,reservation_id)
    WHERE s.request_id='$request_a'"
refund_result_insert() {
    printf '%s' "WITH saved AS (
        INSERT INTO public.cancellation_refund_results
        SELECT facility_id,reservation_id,request_id,refund_minor,accepted_at,'succeeded',refund_key,started_at,
               're_cancel_race',started_at FROM public.cancellation_refund_starts WHERE request_id='$1'
        ON CONFLICT DO NOTHING RETURNING 1
    ) SELECT count(*) FROM saved"
}
race sauna_admin "$(refund_result_insert "$request_a")" 1 sauna_admin "$(refund_result_insert "$request_b")" 0
assert_result sauna_admin "SELECT request_id,refund_minor FROM public.cancellation_refund_results
    WHERE refund_id='re_cancel_race'" "$request_a|1000"
release_record="WITH saved AS (
    INSERT INTO public.cancellation_inventory_releases
    SELECT facility_id,reservation_id,request_id,c.hold_id,r.resolved_at,r.resolved_at
    FROM public.reservation_cancellations c JOIN public.cancellation_refund_results r
    USING (facility_id,reservation_id,request_id) WHERE request_id='$request_a'
    ON CONFLICT DO NOTHING RETURNING 1
) SELECT count(*) FROM saved"
race sauna_admin "$release_record" 1 sauna_admin "$release_record" 0
assert_result sauna_admin "SELECT count(*) FROM public.cancellation_inventory_releases
    WHERE request_id='$request_a'" 1
printf 'Cancellation history verified: restricted roles, fees, timestamps, refund references and concurrent writes\n'

# shellcheck source=scripts/cancellation_replay.sh
source "$run_dir/scripts/cancellation_replay.sh"
# shellcheck source=scripts/release_replay.sh
source "$run_dir/scripts/release_replay.sh"
# shellcheck source=scripts/dispatch_replay.sh
source "$run_dir/scripts/dispatch_replay.sh"
# shellcheck source=scripts/receipt_replay.sh
source "$run_dir/scripts/receipt_replay.sh"
# shellcheck source=scripts/refunded_release_replay.sh
source "$run_dir/scripts/refunded_release_replay.sh"
(
    # shellcheck source=scripts/facility_cancellation_replay.sh
    source "$run_dir/scripts/facility_cancellation_replay.sh"
)
(
    # shellcheck source=scripts/reservation_history_replay.sh
    source "$run_dir/scripts/reservation_history_replay.sh"
)
# shellcheck source=scripts/policy_replay.sh
source "$run_dir/scripts/policy_replay.sh"
(
    database=sauna_ci_refund_upgrade
    # shellcheck source=scripts/refund_upgrade_replay.sh
    source "$run_dir/scripts/refund_upgrade_replay.sh"
)
(
    # shellcheck source=scripts/assertion_replay.sh
    source "$run_dir/scripts/assertion_replay.sh"
)
