#!/usr/bin/env bash
# Only the migration replay has the three sets of cancellation roles.
: "${database:?Missing replay database}" "${run_dir:?Missing replay directory}"
: "${cancel_east:?Missing east facility}" "${cancel_west:?Missing west facility}"
[[ $database == sauna_atlas_replay && $(id -un) == postgres ]]
[[ $(query postgres -c 'SHOW listen_addresses') == '' && $(query postgres -c 'SHOW data_directory') == "$run_dir/cluster" ]]

query postgres <<'SQL'
CREATE ROLE sauna_dispatch_install LOGIN NOINHERIT;
GRANT sauna_dispatch_owner TO sauna_dispatch_install WITH INHERIT FALSE, SET TRUE, ADMIN FALSE;
CREATE ROLE sauna_dispatch_east LOGIN NOINHERIT;
CREATE ROLE sauna_dispatch_west LOGIN NOINHERIT;
CREATE ROLE sauna_dispatch_unused LOGIN NOINHERIT;
SQL
query sauna_admin -c "BEGIN;
    CREATE SCHEMA cancellation_refund;
    REVOKE ALL ON SCHEMA cancellation_refund FROM PUBLIC;
    GRANT CREATE ON SCHEMA cancellation_refund TO sauna_dispatch_owner;
    $(cat "$run_dir/db/cancellation/004_dispatch_grants.sql")
    INSERT INTO public.cancellation_refund_roles(role_oid,role_name,facility_id)
        SELECT oid,rolname,CASE WHEN rolname='sauna_dispatch_west' THEN '$cancel_west'::uuid ELSE '$cancel_east'::uuid END
        FROM pg_roles WHERE rolname IN ('sauna_dispatch_east','sauna_dispatch_west','sauna_dispatch_unused');
    COMMIT;"
assert_result sauna_admin "SELECT count(*)=3 AND NOT bool_or(enabled) FROM public.cancellation_refund_roles" t
query sauna_admin -c 'UPDATE public.cancellation_refund_roles SET enabled=true'
query postgres <<'SQL'
ALTER ROLE sauna_dispatch_unused RENAME TO sauna_dispatch_retired;
ALTER ROLE sauna_dispatch_retired NOLOGIN;
CREATE ROLE sauna_dispatch_unused LOGIN NOINHERIT;
SQL
query sauna_admin -c 'GRANT USAGE ON SCHEMA cancellation_refund TO sauna_dispatch_east,sauna_dispatch_west,sauna_dispatch_unused'
for actor in sauna_dispatch_east sauna_dispatch_west sauna_dispatch_unused sauna_dispatch_install; do
    if psql --no-psqlrc --no-password --host="$run_dir/socket" --dbname=sauna_ci_dev --username="$actor" \
        -c "SELECT 1" > "$run_dir/dispatch-denial.log" 2>&1; then exit 1; fi
    grep -Fq 'pg_hba.conf rejects connection' "$run_dir/dispatch-denial.log"
done

dispatch_prepare='cancellation_refund.prepare(uuid,uuid,uuid)'
dispatch_stop='cancellation_refund.stop(uuid,uuid,uuid,uuid,text,text)'
dispatch_authorize='cancellation_refund.authorize_once(uuid,uuid,uuid,uuid,bigint,uuid,text,text,text,bigint,bigint,bigint,bigint,bytea)'
dispatch_receipt='cancellation_refund.receipt(uuid,uuid,uuid,uuid)'
dispatch_record='cancellation_refund.record_verified(uuid,uuid,uuid,uuid,text,bytea,text,bigint,text,text)'
dispatch_pending='cancellation_refund.pending(uuid,uuid,integer)'
dispatch_due='cancellation_refund.due_checks(uuid,uuid,integer)'
dispatch_check='cancellation_refund.record_check(uuid,uuid,uuid,uuid)'
install_dispatch() {
    query sauna_dispatch_install -c "BEGIN;
        SET LOCAL ROLE sauna_dispatch_owner;
        $(cat "$run_dir/db/cancellation/004_dispatch.sql")
        $(cat "$run_dir/db/cancellation/005_receipt.sql")
        GRANT EXECUTE ON FUNCTION $dispatch_prepare,$dispatch_stop,$dispatch_authorize,$dispatch_receipt,$dispatch_record,$dispatch_pending,$dispatch_due,$dispatch_check
            TO sauna_dispatch_east,sauna_dispatch_west,sauna_dispatch_unused;
        COMMIT;"
}
dispatch_definitions() {
    query sauna_admin -c "SELECT pg_get_functiondef(oid) FROM pg_proc
        WHERE pronamespace='cancellation_refund'::regnamespace ORDER BY proname"
}
verify_dispatch_functions() {
    local checked
    checked=$(query sauna_admin -c "
        WITH functions AS (
            SELECT p.* FROM pg_proc p WHERE pronamespace='cancellation_refund'::regnamespace
        ), access AS (
            SELECT p.oid, array_agg(a.grantee ORDER BY a.grantee) AS grantees,
                   bool_and(a.privilege_type='EXECUTE' AND NOT a.is_grantable AND a.grantor=p.proowner) AS restricted
            FROM functions p, aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a GROUP BY p.oid
        )
        SELECT (SELECT count(*) FROM functions)=13 AND count(*)=13 AND bool_and((
            p.proowner='sauna_dispatch_owner'::regrole
            AND p.proconfig IS NOT DISTINCT FROM ARRAY['search_path=pg_catalog, pg_temp']
            AND a.restricted AND NOT p.proleakproof
            AND CASE
                WHEN p.oid IN ('$dispatch_prepare'::regprocedure,'$dispatch_stop'::regprocedure,
                               '$dispatch_receipt'::regprocedure,'$dispatch_record'::regprocedure,
                               '$dispatch_authorize'::regprocedure,'$dispatch_check'::regprocedure) THEN
                    p.prosecdef AND p.provolatile='v' AND p.prolang=(SELECT oid FROM pg_language WHERE lanname='plpgsql')
                    AND CASE WHEN p.oid='$dispatch_prepare'::regprocedure
                        THEN p.proretset AND p.prorettype='record'::regtype
                        AND p.proargnames=ARRAY['requested','booking','application','refund_key','started_us',
                            'create_key','session_id','payment_id','currency','refund_minor','checkout_us',
                            'expires_us','paid_us','charge_digest','stopped']
                        AND p.proallargtypes=ARRAY['uuid','uuid','uuid','uuid','bigint','uuid','text','text','text',
                            'bigint','bigint','bigint','bigint','bytea','boolean']::regtype[]::oid[]
                        AND p.proargmodes::text='{i,i,i,t,t,t,t,t,t,t,t,t,t,t,t}'
                        WHEN p.oid='$dispatch_receipt'::regprocedure THEN
                            p.proretset AND p.prorettype='record'::regtype
                            AND p.proargnames=ARRAY['requested','booking','application','expected_key',
                                                   'refund_id','resolved_us','stopped']
                            AND p.proallargtypes=ARRAY['uuid','uuid','uuid','uuid','text','bigint','boolean']::regtype[]::oid[]
                            AND p.proargmodes::text='{i,i,i,i,t,t,t}'
                        WHEN p.oid='$dispatch_record'::regprocedure THEN
                            NOT p.proretset AND p.prorettype='text'::regtype
                        ELSE NOT p.proretset AND p.prorettype='boolean'::regtype END
                    AND a.grantees=ARRAY(SELECT oid FROM pg_roles WHERE rolname IN
                        ('sauna_dispatch_owner','sauna_dispatch_east','sauna_dispatch_west','sauna_dispatch_unused')
                        ORDER BY oid)
                WHEN p.oid IN ('$dispatch_pending'::regprocedure,'$dispatch_due'::regprocedure) THEN
                    p.prosecdef AND p.provolatile='s' AND p.prolang=(SELECT oid FROM pg_language WHERE lanname='plpgsql')
                    AND p.proretset AND p.prorettype='record'::regtype
                    AND p.proargnames=ARRAY['requested','after_booking','page_size','reservation_id','request_id']
                    AND p.proallargtypes=ARRAY['uuid','uuid','integer','uuid','uuid']::regtype[]::oid[]
                    AND p.proargmodes::text='{i,i,i,t,t}'
                    AND a.grantees=ARRAY(SELECT oid FROM pg_roles WHERE rolname IN
                        ('sauna_dispatch_owner','sauna_dispatch_east','sauna_dispatch_west','sauna_dispatch_unused')
                        ORDER BY oid)
                WHEN p.proname IN ('require_facility','lock_scope','lock_start','lock_request','eligible') THEN
                    NOT p.prosecdef AND a.grantees=ARRAY[p.proowner]
                ELSE false END) IS TRUE)
        FROM functions p JOIN access a ON a.oid=p.oid")
    [[ $checked == t && $(dispatch_definitions) == "$original_dispatch" ]]
}
verify_dispatch_privacy() {
    local checked
    checked=$(query sauna_admin -c "
        SELECT NOT EXISTS (
            SELECT FROM pg_roles u CROSS JOIN unnest(ARRAY[
                'public.cancellation_refund_roles','public.cancellation_refund_targets',
                'public.cancellation_refund_dispatches','public.cancellation_refund_stops',
                'public.cancellation_refund_checks'
            ]::regclass[]) AS t(id)
            WHERE u.rolname LIKE 'sauna_%' AND u.rolname NOT IN
                ('sauna_admin','sauna_dispatch_owner','sauna_confirmation_owner',
                 'sauna_release_owner','sauna_cancellation_owner')
              AND (has_table_privilege(u.oid,t.id,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
                OR has_any_column_privilege(u.oid,t.id,'SELECT,INSERT,UPDATE,REFERENCES'))
        )")
    [[ $checked == t ]] && verify_cancellation_owner sauna_release_owner &&
        verify_cancellation_owner sauna_cancellation_owner
}
install_dispatch
original_dispatch=$(dispatch_definitions)
[[ -n $original_dispatch ]]
verify_dispatch_functions
query sauna_dispatch_install -c "SET ROLE sauna_dispatch_owner; GRANT EXECUTE ON FUNCTION $dispatch_prepare TO sauna_app"
install_dispatch
if verify_dispatch_functions; then exit 1; fi
query sauna_dispatch_install -c "SET ROLE sauna_dispatch_owner; REVOKE EXECUTE ON FUNCTION $dispatch_prepare FROM sauna_app"
query sauna_admin -c 'REVOKE CREATE ON SCHEMA cancellation_refund FROM sauna_dispatch_owner'
query postgres <<'SQL'
REVOKE sauna_dispatch_owner FROM sauna_dispatch_install;
ALTER ROLE sauna_dispatch_install NOLOGIN;
SQL
verify_dispatch_functions
verify_dispatch_privacy
query sauna_admin -c 'GRANT SELECT (request_id) ON public.cancellation_refund_dispatches TO sauna_app'
if verify_dispatch_privacy; then exit 1; fi
query sauna_admin -c 'REVOKE SELECT (request_id) ON public.cancellation_refund_dispatches FROM sauna_app'
query sauna_admin -c 'GRANT SELECT (charge_digest) ON public.cancellation_refund_dispatches TO sauna_cancellation_owner'
if verify_dispatch_privacy; then exit 1; fi
query sauna_admin -c 'REVOKE SELECT (charge_digest,authorized_at) ON public.cancellation_refund_dispatches FROM sauna_cancellation_owner'
if verify_dispatch_privacy; then exit 1; fi
query sauna_admin -c 'GRANT SELECT (authorized_at) ON public.cancellation_refund_dispatches TO sauna_cancellation_owner'
verify_dispatch_privacy
verify_cancellation_owner sauna_dispatch_owner
query sauna_admin -c 'GRANT UPDATE (released_at) ON public.inventory_claims TO sauna_dispatch_owner'
if verify_cancellation_owner sauna_dispatch_owner; then exit 1; fi
query sauna_admin -c 'REVOKE UPDATE (released_at) ON public.inventory_claims FROM sauna_dispatch_owner'
verify_cancellation_owner sauna_dispatch_owner
verify_cancellation_owner sauna_release_owner
verify_cancellation_owner sauna_cancellation_owner
verify_private_cancellation_tables
verify_release_functions
verify_cancellation_functions
verify_functions
verify_owner

assert_result sauna_admin "SELECT count(*) FROM pg_roles r WHERE rolname IN
    ('sauna_dispatch_owner','sauna_dispatch_install','sauna_dispatch_east',
     'sauna_dispatch_west','sauna_dispatch_unused','sauna_dispatch_retired')
    AND NOT (rolsuper OR rolinherit OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
    AND rolcanlogin=(rolname IN ('sauna_dispatch_east','sauna_dispatch_west','sauna_dispatch_unused'))
    AND NOT has_schema_privilege(oid,'public','CREATE')
    AND NOT has_schema_privilege(oid,'cancellation_refund','CREATE')
    AND NOT EXISTS (SELECT FROM pg_auth_members m WHERE m.roleid=r.oid OR m.member=r.oid)" 6
assert_result sauna_admin "SELECT count(*) FROM pg_stat_activity WHERE usename='sauna_dispatch_install'" 0

dispatch_case() {
    release_case "$1"
    : "${release_args:?Missing request identifiers}" "${for_booking:?Missing target}"
    : "${site:?Missing facility}" "${booking:?Missing booking}" "${request:?Missing request}"
    : "${complete:?Missing release call}" "${results:?Missing result query}"
    : "${releases:?Missing release query}" "${live:?Missing allocation query}"
    prepare="SELECT * FROM cancellation_refund.prepare($release_args)"
    state_sql="SELECT charge_digest IS NOT NULL,stopped FROM cancellation_refund.prepare($release_args)"
    prepared="SELECT count(*) FROM public.cancellation_refund_targets WHERE $for_booking"
    starts="SELECT count(*) FROM public.cancellation_refund_starts WHERE $for_booking"
    sent="SELECT count(*) FROM public.cancellation_refund_dispatches WHERE $for_booking"
    evidence="SELECT count(*) FROM public.checkout_refund_evidence WHERE $for_booking"
    stops="SELECT count(*) FROM public.cancellation_refund_stops WHERE $for_booking"
    waiting="SELECT request_id FROM cancellation_refund.pending('$site',NULL,100) WHERE reservation_id='$booking'"
}
dispatch_case 17
assert_result sauna_dispatch_east "$waiting" "$request"
assert_result sauna_dispatch_east "$state_sql" 'f|f'
assert_result sauna_admin "$starts" 1
assert_result sauna_admin "$prepared" 1
query sauna_admin -c "$(cancel_stop dispute_observed)"
assert_result sauna_dispatch_east "$state_sql" 'f|t'
query sauna_admin -c "DELETE FROM public.checkout_confirmation_history WHERE $for_booking AND kind='dispute_observed'"
assert_result sauna_dispatch_east "$state_sql" 'f|f'

check_dispatch_denied() {
    expect_denial "$1" "$2"
    grep -Fq 'ERROR:  42501: Refund scope unavailable' "$run_dir/confirmation-error.log"
}
for actor in sauna_app sauna_cancel_east sauna_cancel_west sauna_checkout_east sauna_checkout_west sauna_release_east; do
    expect_denial "$actor" "$prepare"
    expect_denial "$actor" "$waiting"
    expect_denial "$actor" 'SET ROLE sauna_dispatch_east'
done
for actor in sauna_dispatch_east sauna_dispatch_west sauna_dispatch_unused; do
    assert_result "$actor" "SELECT current_user=session_user AND current_user='$actor' AND inet_client_addr() IS NULL
        AND NOT has_schema_privilege('checkout_confirmation','USAGE')
        AND NOT has_schema_privilege('customer_cancellation','USAGE')
        AND NOT has_schema_privilege('cancellation_release','USAGE')
        AND NOT EXISTS (SELECT FROM pg_class AS c WHERE c.relnamespace='public'::regnamespace
          AND c.relkind IN ('r','p','v','m','f') AND (
            has_table_privilege(c.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
            OR has_any_column_privilege(c.oid,'SELECT,INSERT,UPDATE,REFERENCES')))" t
    expect_denial "$actor" 'SET ROLE sauna_dispatch_owner'
    expect_denial "$actor" 'SET ROLE sauna_release_owner'
    expect_denial "$actor" 'SET ROLE sauna_admin'
    expect_denial "$actor" 'SELECT * FROM public.cancellation_refund_targets'
    expect_denial "$actor" 'INSERT INTO public.cancellation_refund_dispatches DEFAULT VALUES'
    expect_denial "$actor" 'UPDATE public.cancellation_refund_roles SET enabled=true'
    expect_denial "$actor" 'UPDATE public.inventory_claims SET released_at=clock_timestamp()'
    expect_denial "$actor" "SELECT * FROM cancellation_refund.eligible($release_args)"
    expect_denial "$actor" "$complete"
done
check_dispatch_denied sauna_dispatch_unused "$prepare"
check_dispatch_denied sauna_dispatch_west "$prepare"
check_dispatch_denied sauna_dispatch_east "BEGIN ISOLATION LEVEL REPEATABLE READ; $prepare"
check_dispatch_denied sauna_dispatch_west "$waiting"
check_dispatch_denied sauna_dispatch_east "BEGIN ISOLATION LEVEL REPEATABLE READ; $waiting"
for size in 0 101 NULL; do
    expect_denial sauna_dispatch_east "SELECT * FROM cancellation_refund.pending('$site',NULL,$size)" 22023
done
query postgres -c 'ALTER ROLE sauna_dispatch_east INHERIT'
check_dispatch_denied sauna_dispatch_east "$prepare"
query postgres -c 'ALTER ROLE sauna_dispatch_east NOINHERIT; CREATE ROLE sauna_dispatch_extra NOLOGIN NOINHERIT;
    GRANT sauna_dispatch_extra TO sauna_dispatch_east'
check_dispatch_denied sauna_dispatch_east "$prepare"
query postgres -c 'REVOKE sauna_dispatch_extra FROM sauna_dispatch_east; GRANT sauna_dispatch_east TO sauna_dispatch_extra'
check_dispatch_denied sauna_dispatch_east "$prepare"
query postgres -c 'REVOKE sauna_dispatch_east FROM sauna_dispatch_extra'
assert_result sauna_dispatch_east "SELECT * FROM cancellation_refund.prepare('$site','$booking',gen_random_uuid())" ''

# Capture the exact values returned before external I/O, including
# subsecond timestamps. Do not reread the target when testing stale inputs.
read_dispatch() {
    local sample
    sample=$(query "$1" -c "$prepare")
    [[ -n $sample && $sample != *$'\n'* ]]
    IFS='|' read -r refund_key started_us create_key session_id payment_id cost_currency cost_minor created_us \
        expires_us paid_us charge recorded_stop <<< "$sample"
    [[ $cost_currency == JPY && $cost_minor == 1000 && -z $charge && $recorded_stop == f ]]
    [[ $refund_key != "$create_key" && $refund_key != "$request" && $started_us -gt $created_us ]]
    dispatch_values="$release_args,'$refund_key',$started_us,'$create_key','$session_id','$payment_id',"
    dispatch_values+="'$cost_currency',$cost_minor,$created_us,$expires_us,$paid_us"
    authorize="SELECT cancellation_refund.authorize_once($dispatch_values,$2)"
    stop_args="$release_args,'$refund_key','$payment_id'"
    mark_stop="SELECT cancellation_refund.stop($stop_args,'other_refund')"
}
no_authorization() {
    assert_result sauna_admin "$sent" 0
    assert_result sauna_admin "$evidence" 0
    assert_result sauna_admin "$results" 0
    assert_result sauna_admin "$releases" 0
    assert_result sauna_admin "$live" 2
}
one_authorization() {
    assert_result sauna_admin "$sent" 1
    assert_result sauna_admin "$evidence AND kind='charge' AND charge_digest=$1" 1
    assert_result sauna_admin "$results" 0
    assert_result sauna_admin "$releases" 0
    assert_result sauna_admin "$live" 2
}
sample_digest="sha256(convert_to('dispatch-17','UTF8'))"
read_dispatch sauna_dispatch_east "$sample_digest"
check_dispatch_denied sauna_dispatch_west "$authorize"
check_dispatch_denied sauna_dispatch_west "$mark_stop"
assert_result sauna_dispatch_east "SELECT cancellation_refund.stop($stop_args,'unknown')" f
assert_result sauna_dispatch_east "SELECT cancellation_refund.stop($release_args,gen_random_uuid(),'$payment_id','dispute')" f
assert_result sauna_dispatch_east "SELECT cancellation_refund.stop($release_args,'$refund_key','pi_other','failed')" f
assert_result sauna_admin "$stops" 0
for wrong in "${dispatch_values/"'$refund_key'"/gen_random_uuid()}" "${dispatch_values/"'$create_key'"/gen_random_uuid()}" \
    "${dispatch_values/"'$request'"/gen_random_uuid()}" "${dispatch_values/"$payment_id"/pi_other}" \
    "${dispatch_values/"$session_id"/cs_test_other}" "${dispatch_values/JPY/USD}" "${dispatch_values/,1000,/,999,}" \
    "${dispatch_values/"$started_us"/$((started_us+1))}" "${dispatch_values/"$paid_us"/$((paid_us-1))}" \
    "${dispatch_values/"$created_us"/$((created_us+1))}" "${dispatch_values/"$expires_us"/$((expires_us+1))}"; do
    [[ $wrong != "$dispatch_values" ]]
    assert_result sauna_dispatch_east "SELECT cancellation_refund.authorize_once($wrong,$sample_digest)" f
done
for invalid in NULL "decode('ab','hex')" "decode(repeat('ab',33),'hex')"; do
    assert_result sauna_dispatch_east "SELECT cancellation_refund.authorize_once($dispatch_values,$invalid)" f
done
no_authorization

# An existing charge without the protected dispatch is a stop. Check
# the real confirmation entry point without changing a configured site.
confirmation_args=$(query sauna_admin -c "SELECT format(
    '%L,%L,%L,%L,%L,%L,%L,%L,%L,%L,%s,%s,%s,%s',
    a.facility_id,a.reservation_id,h.id,h.quote_id,a.create_key,e.event_id,e.event_type,
    a.session_id,a.payment_id,a.currency,a.total_minor,(extract(epoch FROM a.created_at)*1000000)::bigint,
    (extract(epoch FROM a.expires_at)*1000000)::bigint,(extract(epoch FROM a.paid_at)*1000000)::bigint)
    FROM public.checkout_attempts a
    JOIN public.reservation_holds l USING (facility_id,reservation_id)
    JOIN public.inventory_holds h ON h.facility_id=l.facility_id AND h.id=l.hold_id
    JOIN public.checkout_event_receipts e ON e.facility_id=a.facility_id AND e.reservation_id=a.reservation_id
    WHERE a.facility_id='$site' AND a.reservation_id='$booking' AND e.event_id='evt_accepted_17'")
[[ -n $confirmation_args ]]
check_payment="SELECT * FROM checkout_confirmation.outcome($confirmation_args)"
expect_scope_denial sauna_checkout_unused "$check_payment"
query sauna_admin -c "INSERT INTO public.checkout_confirmation_roles(role_oid,role_name,facility_id,enabled)
    SELECT oid,rolname,'$site',true FROM pg_roles WHERE rolname='sauna_checkout_unused'"
assert_result sauna_checkout_unused "$check_payment" 'confirmed|f|f'
query sauna_app -c "INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind,charge_digest)
    VALUES ('$site','$booking','charge',$sample_digest)"
assert_result sauna_checkout_unused "$check_payment" 'inconsistent|f|f'
assert_result sauna_dispatch_east "$state_sql" 'f|t'
assert_result sauna_dispatch_east "$authorize" f
assert_result sauna_admin "$sent" 0
query sauna_admin -c "DELETE FROM public.checkout_refund_evidence WHERE $for_booking AND kind='charge'"
no_authorization

disable_dispatch="UPDATE public.cancellation_refund_roles SET enabled=false WHERE role_name='sauna_dispatch_east'"
enable_dispatch="UPDATE public.cancellation_refund_roles SET enabled=true WHERE role_name='sauna_dispatch_east'"
race sauna_admin "$disable_dispatch" '' sauna_dispatch_east "$authorize" dispatch_revoked
check_dispatch_denied sauna_dispatch_east "$mark_stop"
check_dispatch_denied sauna_dispatch_east "$prepare"
query sauna_admin -c "$enable_dispatch"
for kind in dispute_observed refund_observed; do
    race sauna_admin "$(cancel_stop "$kind")" '' sauna_dispatch_east "$authorize" f
    assert_result sauna_dispatch_east "$state_sql" 'f|t'
    no_authorization
    query sauna_admin -c "DELETE FROM public.checkout_confirmation_history WHERE $for_booking AND kind='$kind'"
done
race sauna_admin "INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
    SELECT 'evt_dispatch_other',facility_id,reservation_id,session_id,'checkout.session.completed',true,'pi_dispatch_other'
    FROM public.checkout_attempts WHERE $for_booking" '' sauna_dispatch_east "$authorize" f
no_authorization
query sauna_admin -c "DELETE FROM public.checkout_event_receipts WHERE event_id='evt_dispatch_other'"

# The charge row and permit must roll back together on skipped writes.
query sauna_admin -c "BEGIN;
    CREATE FUNCTION public.skip_dispatch() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER
        SET search_path=pg_catalog,pg_temp AS 'BEGIN RETURN NULL; END;';
    REVOKE ALL ON FUNCTION public.skip_dispatch() FROM PUBLIC;
    CREATE TRIGGER skip_dispatch BEFORE INSERT ON public.cancellation_refund_dispatches
        FOR EACH ROW EXECUTE FUNCTION public.skip_dispatch(); COMMIT;"
expect_denial sauna_dispatch_east "$authorize" P0001
grep -Fq 'Missing refund authorization' "$run_dir/confirmation-error.log"
no_authorization
query sauna_admin -c 'DROP TRIGGER skip_dispatch ON public.cancellation_refund_dispatches; DROP FUNCTION public.skip_dispatch()'

race sauna_dispatch_east "$authorize" t sauna_dispatch_east "$authorize" f
one_authorization "$sample_digest"
assert_result sauna_checkout_unused "$check_payment" 'confirmed|f|f'
assert_result sauna_dispatch_east "$state_sql" 't|f'
assert_result sauna_dispatch_east "$authorize" f
assert_result sauna_dispatch_east "SELECT cancellation_refund.authorize_once($dispatch_values,sha256('another'::bytea))" f
assert_result sauna_release_east "$complete" ''
one_authorization "$sample_digest"
query sauna_app -c "INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind)
    VALUES ('$site','$booking','observed')"
assert_result sauna_checkout_unused "$check_payment" 'inconsistent|f|f'
assert_result sauna_dispatch_east "$state_sql" 't|t'
query sauna_admin -c "DELETE FROM public.checkout_confirmation_roles WHERE role_name='sauna_checkout_unused'"
expect_scope_denial sauna_checkout_unused "$check_payment"
assert_result sauna_dispatch_east "$mark_stop" t
assert_result sauna_dispatch_east "$mark_stop" t
assert_result sauna_dispatch_east "$waiting" ''
assert_result sauna_admin "$stops" 1
one_authorization "$sample_digest"

# Invalid, already stopped and waived cases cannot even create a start.
for n in 3 4 6 16 29; do
    dispatch_case "$n"
    assert_result sauna_dispatch_east "$prepare" ''
    assert_result sauna_admin "$prepared" 0
    assert_result sauna_admin "$starts" 0
done

# Do not infer the provenance of an older start when no target was saved.
dispatch_case 26
query sauna_admin -c "INSERT INTO public.cancellation_refund_starts
    SELECT facility_id,reservation_id,request_id,refund_minor,accepted_at,gen_random_uuid(),clock_timestamp()
    FROM public.reservation_cancellations WHERE $for_booking"
assert_result sauna_admin "$starts" 1
assert_result sauna_dispatch_east "$prepare" ''
assert_result sauna_admin "$prepared" 0
no_authorization

# A start rollback must not leave a target; a skipped target must not
# leave a start. Exercise the skipped case before the real concurrent run.
dispatch_case 19
query sauna_admin -c "BEGIN;
    CREATE FUNCTION public.skip_target() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER
        SET search_path=pg_catalog,pg_temp AS 'BEGIN RETURN NULL; END;';
    REVOKE ALL ON FUNCTION public.skip_target() FROM PUBLIC;
    CREATE TRIGGER skip_target BEFORE INSERT ON public.cancellation_refund_targets
        FOR EACH ROW EXECUTE FUNCTION public.skip_target(); COMMIT;"
expect_denial sauna_dispatch_east "$prepare" P0001
grep -Fq 'Missing refund target' "$run_dir/confirmation-error.log"
query sauna_admin -c 'DROP TRIGGER skip_target ON public.cancellation_refund_targets; DROP FUNCTION public.skip_target()'
assert_result sauna_admin "$starts" 0
assert_result sauna_admin "$prepared" 0
race sauna_dispatch_east "$state_sql" 'f|f' sauna_dispatch_east "$state_sql" 'f|f' rollback
assert_result sauna_admin "$starts" 1
assert_result sauna_admin "$prepared" 1
read_dispatch sauna_dispatch_east "sha256(convert_to('dispatch-19','UTF8'))"
expect_denial sauna_admin "UPDATE public.checkout_attempts SET create_key=gen_random_uuid() WHERE $for_booking" 23503
grep -Fq 'refund_target_checkout_fk' "$run_dir/confirmation-error.log"
# An ID may have been bound while the lookup was in flight.
race sauna_admin "INSERT INTO public.refund_bindings
    SELECT 're_prior_hold',facility_id,reservation_id,payment_id,paid_at,expires_at,NULL,request_id
    FROM public.cancellation_refund_targets WHERE $for_booking" '' sauna_dispatch_east "$authorize" f
assert_result sauna_dispatch_east "$state_sql" 'f|t'
no_authorization
query sauna_admin -c "DELETE FROM public.refund_bindings WHERE $for_booking"

# The stop is permanent even when a change to a saved seat temporarily
# prevents validating the entire booking.
one_claim="facility_id='$site' AND id IN (SELECT claim_id FROM public.cancellation_claim_snapshots
    WHERE $for_booking AND position=0)"
race sauna_admin "UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE $one_claim" '' \
    sauna_dispatch_east "$authorize" f
assert_result sauna_dispatch_east "$state_sql" 'f|t'
assert_result sauna_dispatch_east "$mark_stop" t
query sauna_admin -c "UPDATE public.inventory_claims SET released_at=NULL WHERE $one_claim"
assert_result sauna_dispatch_east "$state_sql" 'f|t'
assert_result sauna_dispatch_east "$authorize" f
assert_result sauna_admin "$stops" 1
no_authorization

dispatch_case 1
query sauna_admin -c "DELETE FROM public.cancellation_claim_snapshots WHERE $for_booking AND position=0"
assert_result sauna_admin "SELECT count(*) FROM public.cancellation_claim_snapshots WHERE $for_booking" 1
assert_result sauna_dispatch_east "$prepare" ''
assert_result sauna_admin "$starts" 0
no_authorization

# Two different sites race on the same charge. If the first commits,
# the second records a stop. A rollback leaves no claim on that charge.
dispatch_case 2
race sauna_dispatch_east "$prepare" same_result sauna_dispatch_east "$prepare" same_result
assert_result sauna_admin "$starts" 1
assert_result sauna_admin "$prepared" 1
cross_digest="sha256(convert_to('dispatch-cross','UTF8'))"
read_dispatch sauna_dispatch_east "$cross_digest"
east_authorize=$authorize
east_stop=$mark_stop
dispatch_case 18
read_dispatch sauna_dispatch_west "$cross_digest"
west_authorize=$authorize
race sauna_dispatch_east "$east_authorize" t sauna_dispatch_west "$west_authorize" dispatch_revoked rollback dispatch_membership
query postgres -c 'REVOKE sauna_dispatch_extra FROM sauna_dispatch_west'
no_authorization
assert_result sauna_admin "$stops" 0
race sauna_dispatch_east "$east_authorize" t sauna_dispatch_west "BEGIN; $west_authorize; ROLLBACK" t rollback
no_authorization
assert_result sauna_admin "$stops" 0
dispatch_case 2
no_authorization
assert_result sauna_admin "$stops" 0
dispatch_case 18
race sauna_dispatch_east "$east_authorize" t sauna_dispatch_west "$west_authorize" f
assert_result sauna_dispatch_west "$state_sql" 'f|t'
assert_result sauna_admin "$stops AND reason='conflict'" 1
assert_result sauna_dispatch_west "SELECT cancellation_refund.authorize_once($dispatch_values,sha256('retry'::bytea))" f
no_authorization
dispatch_case 2
one_authorization "$cross_digest"
assert_result sauna_dispatch_east "$state_sql" 't|f'
assert_result sauna_dispatch_east "$east_stop" t
assert_result sauna_dispatch_east "$state_sql" 't|t'
one_authorization "$cross_digest"

# A committed observation wins against an older lookup. An explicitly
# rolled back permission allows only the waiting writer to commit.
dispatch_case 5
before_digest="sha256(convert_to('dispatch-before','UTF8'))"
read_dispatch sauna_dispatch_east "$before_digest"
race sauna_dispatch_east "$mark_stop" t sauna_dispatch_east "$authorize" f
assert_result sauna_dispatch_east "$authorize" f
assert_result sauna_dispatch_east "$state_sql" 'f|t'
no_authorization
query sauna_admin -c "DELETE FROM public.cancellation_refund_stops WHERE $for_booking"
race sauna_dispatch_east "$authorize" t sauna_dispatch_east "$authorize" t rollback
one_authorization "$before_digest"
assert_result sauna_dispatch_east "$authorize" f
printf 'Cancellation dispatch verified: single permit, rechecks, immutable targets, stops and charge ownership\n'
