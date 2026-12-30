#!/usr/bin/env bash
# Sourced only after the confirmation and customer cancellation suites.
: "${database:?Missing replay database}" "${run_dir:?Missing replay directory}"
: "${cancel_east:?Missing east facility}" "${cancel_west:?Missing west facility}"
[[ $database == sauna_atlas_replay && $(id -un) == postgres ]]
[[ $(query postgres -c 'SHOW listen_addresses') == '' && $(query postgres -c 'SHOW data_directory') == "$run_dir/cluster" ]]
query postgres <<'SQL'
CREATE ROLE sauna_release_install LOGIN NOINHERIT;
GRANT sauna_release_owner TO sauna_release_install WITH INHERIT FALSE, SET TRUE, ADMIN FALSE;
CREATE ROLE sauna_release_east LOGIN NOINHERIT;
CREATE ROLE sauna_release_west LOGIN NOINHERIT;
CREATE ROLE sauna_release_unused LOGIN NOINHERIT;
SQL
query sauna_admin -c "BEGIN;
    CREATE SCHEMA cancellation_release;
    REVOKE ALL ON SCHEMA cancellation_release FROM PUBLIC;
    GRANT CREATE ON SCHEMA cancellation_release TO sauna_release_owner;
    $(cat "$run_dir/db/cancellation/003_release_grants.sql")
    INSERT INTO public.cancellation_release_roles(role_oid,role_name,facility_id)
        SELECT oid,rolname,CASE WHEN rolname='sauna_release_west' THEN '$cancel_west'::uuid ELSE '$cancel_east'::uuid END
        FROM pg_roles WHERE rolname IN ('sauna_release_east','sauna_release_west','sauna_release_unused');
    COMMIT;"
assert_result sauna_admin "SELECT count(*)=3 AND NOT bool_or(enabled) FROM public.cancellation_release_roles" t
query sauna_admin -c 'UPDATE public.cancellation_release_roles SET enabled=true'
query postgres <<'SQL'
ALTER ROLE sauna_release_unused RENAME TO sauna_release_retired;
ALTER ROLE sauna_release_retired NOLOGIN;
CREATE ROLE sauna_release_unused LOGIN NOINHERIT;
SQL
for actor in sauna_release_east sauna_release_west sauna_release_unused sauna_release_install; do
    if psql --no-psqlrc --no-password --host="$run_dir/socket" --dbname=sauna_ci_dev --username="$actor" \
        -c "SELECT 1" > "$run_dir/release-denial.log" 2>&1; then exit 1; fi
    grep -Fq 'pg_hba.conf rejects connection' "$run_dir/release-denial.log"
done

verify_cancellation_owner sauna_release_owner
query sauna_admin -c 'GRANT SELECT (token_hash) ON public.auth_sessions TO sauna_release_owner'
if verify_cancellation_owner sauna_release_owner; then exit 1; fi
query sauna_admin -c 'REVOKE SELECT (token_hash) ON public.auth_sessions FROM sauna_release_owner'
verify_cancellation_owner sauna_release_owner

release_signature='cancellation_release.complete_without_refund(uuid,uuid,uuid)'
release_result='cancellation_release.outcome(uuid,uuid,uuid)'
refund_release_signature='cancellation_release.complete_after_refund(uuid,uuid,uuid)'
refund_release_result='cancellation_release.refunded_outcome(uuid,uuid,uuid)'
decided_release='cancellation_release.complete_by_decision(uuid,uuid,uuid)'
decided_result='cancellation_release.decided_outcome(uuid,uuid,uuid)'
pending_release='cancellation_release.pending(uuid,uuid,integer)'
query sauna_admin -c 'GRANT USAGE ON SCHEMA cancellation_release TO sauna_release_east,sauna_release_west,sauna_release_unused'
install_release() {
    query sauna_release_install -c "BEGIN;
        SET LOCAL ROLE sauna_release_owner;
        $(cat "$run_dir/db/cancellation/003_release.sql")
        GRANT EXECUTE ON FUNCTION $release_signature,$release_result,$refund_release_signature,$refund_release_result,
            $decided_release,$decided_result,$pending_release
            TO sauna_release_east,sauna_release_west,sauna_release_unused;
        COMMIT;"
}
release_definitions() {
    query sauna_admin -c "SELECT pg_get_functiondef(oid) FROM pg_proc
        WHERE pronamespace='cancellation_release'::regnamespace ORDER BY proname"
}
verify_release_functions() {
    local checked
    checked=$(query sauna_admin -c "
        WITH functions AS (
            SELECT p.* FROM pg_proc p WHERE pronamespace='cancellation_release'::regnamespace
        ), access AS (
            SELECT p.oid, array_agg(a.grantee ORDER BY a.grantee) AS grantees,
                   bool_and(a.privilege_type='EXECUTE' AND NOT a.is_grantable AND a.grantor=p.proowner) AS restricted
            FROM functions p, aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a GROUP BY p.oid
        )
        SELECT (SELECT count(*) FROM functions)=11 AND count(*)=11 AND bool_and((
            p.proowner='sauna_release_owner'::regrole
            AND p.proconfig IS NOT DISTINCT FROM ARRAY['search_path=pg_catalog, pg_temp']
            AND p.prolang=(SELECT oid FROM pg_language WHERE lanname=CASE
                WHEN p.proname='verified_refund' THEN 'sql' ELSE 'plpgsql' END)
            AND a.restricted AND NOT p.proleakproof
            AND CASE
                WHEN p.oid IN ('$release_signature'::regprocedure,'$release_result'::regprocedure,
                               '$refund_release_signature'::regprocedure,'$refund_release_result'::regprocedure,
                               '$decided_release'::regprocedure,'$decided_result'::regprocedure) THEN
                    p.prosecdef AND p.provolatile='v' AND p.proretset AND p.prorettype='record'::regtype
                    AND p.proargnames=ARRAY['requested','booking','application','resolved_at','released_at']
                    AND p.proallargtypes=ARRAY['uuid','uuid','uuid','timestamptz','timestamptz']::regtype[]::oid[]
                    AND p.proargmodes::text='{i,i,i,t,t}'
                    AND a.grantees=ARRAY(SELECT oid FROM pg_roles WHERE rolname IN
                        ('sauna_release_owner','sauna_release_east','sauna_release_west','sauna_release_unused')
                        ORDER BY oid)
                WHEN p.oid='$pending_release'::regprocedure THEN
                    p.prosecdef AND p.provolatile='s' AND p.proretset AND p.prorettype='record'::regtype
                    AND p.proargnames=ARRAY['requested','after_booking','page_size','reservation_id','request_id','path']
                    AND p.proallargtypes=ARRAY['uuid','uuid','integer','uuid','uuid','text']::regtype[]::oid[]
                    AND p.proargmodes::text='{i,i,i,t,t,t}'
                    AND a.grantees=ARRAY(SELECT oid FROM pg_roles WHERE rolname IN
                        ('sauna_release_owner','sauna_release_east','sauna_release_west','sauna_release_unused')
                        ORDER BY oid)
                WHEN p.oid='cancellation_release.verified_refund(uuid,uuid,uuid)'::regprocedure THEN
                    NOT p.prosecdef AND p.provolatile='s' AND p.proretset AND a.grantees=ARRAY[p.proowner]
                    AND p.prorettype='record'::regtype
                    AND p.proargnames=ARRAY['requested','booking','application','hold_id','resolved_at']
                    AND p.proallargtypes=ARRAY['uuid','uuid','uuid','uuid','timestamptz']::regtype[]::oid[]
                    AND p.proargmodes::text='{i,i,i,t,t}'
                WHEN p.oid='cancellation_release.write_release(uuid,uuid,uuid,uuid,bigint,timestamptz,timestamptz)'::regprocedure THEN
                    NOT p.prosecdef AND p.provolatile='v' AND NOT p.proretset AND p.prorettype='void'::regtype
                    AND a.grantees=ARRAY[p.proowner]
                WHEN p.oid IN ('cancellation_release.require_facility(uuid)'::regprocedure,
                               'cancellation_release.lock_scope(uuid)'::regprocedure)
                    THEN NOT p.prosecdef AND NOT p.proretset AND a.grantees=ARRAY[p.proowner]
                ELSE false END) IS TRUE)
        FROM functions p JOIN access a ON a.oid=p.oid")
    [[ $checked == t && $(release_definitions) == "$original_release" ]]
}
install_release
original_release=$(release_definitions)
[[ -n $original_release ]]
verify_release_functions
query sauna_release_install -c "SET ROLE sauna_release_owner; GRANT EXECUTE ON FUNCTION $release_result TO sauna_app"
install_release
if verify_release_functions; then exit 1; fi
query sauna_release_install -c "SET ROLE sauna_release_owner; REVOKE EXECUTE ON FUNCTION $release_result FROM sauna_app"
query sauna_admin -c 'REVOKE CREATE ON SCHEMA cancellation_release FROM sauna_release_owner'
query postgres <<'SQL'
REVOKE sauna_release_owner FROM sauna_release_install;
ALTER ROLE sauna_release_install NOLOGIN;
SQL
verify_release_functions
verify_cancellation_owner sauna_release_owner
verify_cancellation_owner sauna_cancellation_owner
verify_private_cancellation_tables
verify_cancellation_functions
verify_functions
verify_owner
assert_result sauna_admin "SELECT count(*) FROM pg_roles r WHERE rolname IN
    ('sauna_release_owner','sauna_release_install','sauna_release_east','sauna_release_west','sauna_release_unused','sauna_release_retired')
    AND NOT (rolsuper OR rolinherit OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
    AND rolcanlogin=(rolname IN ('sauna_release_east','sauna_release_west','sauna_release_unused'))
    AND NOT has_schema_privilege(oid,'public','CREATE')
    AND NOT has_schema_privilege(oid,'cancellation_release','CREATE')
    AND NOT EXISTS (SELECT FROM pg_auth_members m WHERE m.roleid=r.oid OR m.member=r.oid)" 6
assert_result sauna_admin "SELECT count(*) FROM pg_stat_activity WHERE usename='sauna_release_install'" 0

release_case() {
    cancellation_case "$1"
    : "${site:?Missing facility}" "${booking:?Missing booking}" "${request:?Missing request}"
    : "${kept:?Missing acceptance}" "${receipt:?Missing outcome}"
    release_args="'$site','$booking','$request'"
    complete="SELECT resolved_at=released_at FROM cancellation_release.complete_without_refund($release_args)"
    completed="SELECT resolved_at,released_at FROM cancellation_release.outcome($release_args)"
    listed="SELECT path FROM cancellation_release.pending('$site',NULL,100) WHERE reservation_id='$booking'"
    for_booking="facility_id='$site' AND reservation_id='$booking'"
    results="SELECT count(*) FROM public.cancellation_refund_results WHERE $for_booking"
    releases="SELECT count(*) FROM public.cancellation_inventory_releases WHERE $for_booking"
    live="SELECT count(*) FROM public.inventory_claims c JOIN public.inventory_hold_claims h
        ON h.facility_id=c.facility_id AND h.claim_id=c.id JOIN public.reservation_holds r
        ON r.facility_id=h.facility_id AND r.hold_id=h.hold_id
        WHERE r.facility_id='$site' AND r.reservation_id='$booking' AND c.released_at IS NULL"
}
assert_release_denied() {
    expect_denial "$1" "$2"
    grep -Fq 'ERROR:  42501: Release scope unavailable' "$run_dir/confirmation-error.log"
}
assert_unfinished() {
    assert_result sauna_admin "$results" 0
    assert_result sauna_admin "$releases" 0
    assert_result sauna_admin "$live" "$1"
    assert_result sauna_release_east "$completed" ''
}

release_case 29
for actor in sauna_app sauna_cancel_east sauna_cancel_west sauna_checkout_east sauna_checkout_west; do
    expect_denial "$actor" "$complete"
    expect_denial "$actor" "$completed"
    expect_denial "$actor" "$listed"
    expect_denial "$actor" 'SET ROLE sauna_release_east'
done
for actor in sauna_release_east sauna_release_west sauna_release_unused; do
    assert_result "$actor" "SELECT current_user=session_user AND current_user='$actor' AND inet_client_addr() IS NULL
        AND NOT has_schema_privilege('checkout_confirmation','USAGE')
        AND NOT has_schema_privilege('customer_cancellation','USAGE')
        AND NOT EXISTS (SELECT FROM pg_class AS c WHERE c.relnamespace='public'::regnamespace
          AND c.relkind IN ('r','p','v','m','f') AND (
            has_table_privilege(c.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
            OR has_any_column_privilege(c.oid,'SELECT,INSERT,UPDATE,REFERENCES')))" t
    expect_denial "$actor" 'SET ROLE sauna_release_owner'
    expect_denial "$actor" 'SET ROLE sauna_cancellation_owner'
    expect_denial "$actor" 'SET ROLE sauna_admin'
    expect_denial "$actor" 'SELECT * FROM public.cancellation_claim_snapshots'
    expect_denial "$actor" 'UPDATE public.inventory_claims SET released_at=clock_timestamp()'
    expect_denial "$actor" 'INSERT INTO public.cancellation_inventory_releases DEFAULT VALUES'
    expect_denial "$actor" 'UPDATE public.cancellation_release_roles SET enabled=true'
    expect_denial "$actor" "SELECT cancellation_release.require_facility('$site')"
    expect_denial "$actor" "$kept"
done
for actor in sauna_release_west sauna_release_unused; do
    assert_release_denied "$actor" "$complete"
    assert_release_denied "$actor" "$completed"
    assert_release_denied "$actor" "$listed"
done
for size in 0 101 NULL; do
    expect_denial sauna_release_east "SELECT * FROM cancellation_release.pending('$site',NULL,$size)" 22023
done
for level in 'REPEATABLE READ' 'SERIALIZABLE'; do
    assert_release_denied sauna_release_east "BEGIN ISOLATION LEVEL $level; $complete"
    assert_release_denied sauna_release_east "BEGIN ISOLATION LEVEL $level; $completed"
    assert_release_denied sauna_release_east "BEGIN ISOLATION LEVEL $level; $listed"
done
query postgres -c 'CREATE ROLE sauna_release_extra NOLOGIN NOINHERIT; GRANT sauna_release_extra TO sauna_release_east'
assert_release_denied sauna_release_east "$complete"
query postgres -c 'REVOKE sauna_release_extra FROM sauna_release_east'
query postgres -c 'GRANT sauna_release_east TO sauna_release_extra'
assert_release_denied sauna_release_east "$completed"
query postgres -c 'REVOKE sauna_release_east FROM sauna_release_extra'
disable_release="UPDATE public.cancellation_release_roles SET enabled=false WHERE role_name='sauna_release_east'"
enable_release="UPDATE public.cancellation_release_roles SET enabled=true WHERE role_name='sauna_release_east'"
race sauna_admin "$disable_release" '' sauna_release_east "$complete" release_revoked
assert_release_denied sauna_release_east "$completed"
query sauna_admin -c "$enable_release"
assert_unfinished 6
assert_result sauna_release_east "$listed" without_refund
assert_result sauna_release_east "SELECT * FROM cancellation_release.complete_without_refund(
    '$site','$booking',gen_random_uuid())" ''
assert_unfinished 6

# A paid stop inserted on another backend wins before the first release.
# The fixture owner removes each test mutation before the next scenario.
for kind in dispute_observed refund_observed; do
    race sauna_admin "$(cancel_stop "$kind")" '' sauna_release_east "$complete" ''
    assert_unfinished 6
    query sauna_admin -c "DELETE FROM public.checkout_confirmation_history WHERE $for_booking AND kind='$kind'"
done
race sauna_admin "INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
    SELECT 'evt_release_other',facility_id,reservation_id,session_id,'checkout.session.completed',true,'pi_release_other'
    FROM public.checkout_attempts WHERE $for_booking" '' sauna_release_east "$complete" ''
assert_unfinished 6
query sauna_admin -c "DELETE FROM public.checkout_event_receipts WHERE $for_booking AND event_id='evt_release_other'"
race sauna_admin "INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind)
    VALUES ('$site','$booking','observed')" '' sauna_release_east "$complete" ''
assert_unfinished 6
query sauna_admin -c "DELETE FROM public.checkout_refund_evidence WHERE $for_booking"
race sauna_admin "INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
    VALUES ('$site','$booking','open','refunding')" '' sauna_release_east "$complete" ''
assert_unfinished 6
query sauna_admin -c "DELETE FROM public.checkout_refund_history WHERE $for_booking"
race sauna_admin "INSERT INTO public.facility_cancellation_policies
    SELECT facility_id,reservation_created_at,customer_rule,closure_rule FROM public.reservation_cancellation_terms
    WHERE $for_booking" '' sauna_release_east "$complete" ''
assert_unfinished 6
query sauna_admin -c "DELETE FROM public.facility_cancellation_policies
    WHERE facility_id='$site' AND effective_at=(
      SELECT reservation_created_at FROM public.reservation_cancellation_terms WHERE $for_booking)"

first_seat=$(query sauna_admin -c "SELECT claim_id FROM public.cancellation_claim_snapshots
    WHERE $for_booking AND position=0 AND lower(seat_slots)=0")
one_seat="facility_id='$site' AND id='$first_seat'"
race sauna_admin "UPDATE public.inventory_claims SET seat_slots=int4range(1,2) WHERE $one_seat" '' \
    sauna_release_east "$complete" ''
assert_unfinished 6
query sauna_admin -c "UPDATE public.inventory_claims SET seat_slots=int4range(0,1) WHERE $one_seat"
race sauna_admin "UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE $one_seat" '' \
    sauna_release_east "$complete" ''
assert_unfinished 5
all_claims="facility_id='$site' AND id IN (SELECT claim_id FROM public.cancellation_claim_snapshots WHERE $for_booking)"
query sauna_admin -c "UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE $all_claims"
assert_result sauna_release_east "$complete" ''
assert_unfinished 0
query sauna_admin -c "UPDATE public.inventory_claims SET released_at=NULL WHERE $all_claims"
assert_unfinished 6

# A skipped UPDATE is different from a failed final INSERT. Neither can
# leave a result or any released seats behind.
query sauna_admin -c "CREATE FUNCTION public.skip_one_release() RETURNS trigger LANGUAGE plpgsql
    SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS 'BEGIN RETURN NULL; END;';
    REVOKE ALL ON FUNCTION public.skip_one_release() FROM PUBLIC;
    CREATE TRIGGER omit_release BEFORE UPDATE OF released_at ON public.inventory_claims
    FOR EACH ROW WHEN (OLD.id='$first_seat') EXECUTE FUNCTION public.skip_one_release()"
expect_denial sauna_release_east "$complete" P0001
grep -Fq 'Incomplete inventory release' "$run_dir/confirmation-error.log"
assert_unfinished 6
query sauna_admin -c "DROP TRIGGER omit_release ON public.inventory_claims; DROP FUNCTION public.skip_one_release()"
query sauna_admin -c "ALTER TABLE public.cancellation_inventory_releases ADD CONSTRAINT reject_completion
    CHECK (reservation_id<>'$booking') NOT VALID"
expect_denial sauna_release_east "$complete" 23514
grep -Fq 'reject_completion' "$run_dir/confirmation-error.log"
assert_unfinished 6
query sauna_admin -c 'ALTER TABLE public.cancellation_inventory_releases DROP CONSTRAINT reject_completion'

check_release() {
    assert_result sauna_admin "$live" 0
    assert_result sauna_admin "$results" 1
    assert_result sauna_admin "$releases" 1
    assert_result sauna_admin "SELECT count(*)=$1 AND bool_and(
         c.released_at IS NOT DISTINCT FROM l.released_at AND l.resolved_at=d.resolved_at
         AND l.released_at>=l.resolved_at AND l.resolved_at>=r.accepted_at
         AND d.result='not_required' AND d.refund_minor=0 AND d.refund_key IS NULL AND d.refund_id IS NULL
         AND r.fee_minor=r.total_minor AND r.refund_minor=0 AND b.status='confirmed' AND h.state='confirmed'
         AND a.state='paid_on_time' AND a.payment_id=r.payment_id)
        FROM public.reservation_cancellations r
        JOIN public.cancellation_refund_results d USING (facility_id,reservation_id,request_id)
        JOIN public.cancellation_inventory_releases l USING (facility_id,reservation_id,request_id,hold_id)
        JOIN public.cancellation_claim_snapshots s USING (facility_id,reservation_id,request_id,hold_id)
        JOIN public.inventory_claims c ON c.facility_id=s.facility_id AND c.id=s.claim_id
        JOIN public.reservations b ON b.facility_id=r.facility_id AND b.id=r.reservation_id
        JOIN public.inventory_holds h ON h.facility_id=r.facility_id AND h.id=r.hold_id
        JOIN public.checkout_attempts a ON a.facility_id=r.facility_id AND a.reservation_id=r.reservation_id
        WHERE r.facility_id='$site' AND r.reservation_id='$booking' AND r.request_id='$request'" t
    assert_result sauna_admin "SELECT count(*) FROM public.cancellation_refund_starts WHERE $for_booking" 0
}

race sauna_release_east "$complete" t sauna_release_east "$complete" t rollback
check_release 6
recorded=$(query sauna_release_east -c "$completed")
[[ -n $recorded ]]
assert_result sauna_release_east "$listed" ''
resale=$(query sauna_admin -c "INSERT INTO public.inventory_claims
    SELECT facility_id,gen_random_uuid(),product_id,product_kind,resource_id,resource_capacity,
           starts_at,ends_at,seat_slots,clock_timestamp(),NULL FROM public.inventory_claims WHERE $one_seat RETURNING id")
query sauna_admin -c "$(cancel_stop dispute_observed)"
assert_result sauna_release_east "$completed" "$recorded"
assert_result sauna_release_east "SELECT * FROM cancellation_release.complete_without_refund($release_args)" "$recorded"
assert_result sauna_admin "SELECT released_at IS NULL FROM public.inventory_claims WHERE facility_id='$site' AND id='$resale'" t
assert_result sauna_cancel_east "$receipt" 'JPY|1000|0'
assert_result sauna_cancel_east "$kept" 'JPY|1000|0'
check_release 6
assert_result sauna_release_east "SELECT * FROM cancellation_release.outcome('$site','$booking',gen_random_uuid())" ''
assert_release_denied sauna_release_west "$completed"
race sauna_admin "$disable_release" '' sauna_release_east "$completed" release_revoked
assert_release_denied sauna_release_east "$complete"
query sauna_admin -c "$enable_release"
assert_result sauna_release_east "$completed" "$recorded"

for number in 5 30; do
    release_case "$number"
    assert_result sauna_release_east "$complete" ''
    assert_unfinished 2
done
release_case 6
query sauna_admin -c "INSERT INTO public.cancellation_refund_results
    (facility_id,reservation_id,request_id,refund_minor,accepted_at,result,resolved_at)
    SELECT facility_id,reservation_id,request_id,0,accepted_at,'not_required',clock_timestamp()
    FROM public.reservation_cancellations WHERE $for_booking"
assert_result sauna_release_east "$complete" ''
assert_result sauna_release_east "$completed" ''
assert_result sauna_admin "$releases" 0
assert_result sauna_admin "$live" 2
query sauna_admin -c "DELETE FROM public.cancellation_refund_results WHERE $for_booking"
exact_completion="SELECT * FROM cancellation_release.complete_without_refund($release_args)"
race sauna_release_east "$exact_completion" same_result sauna_release_east "$exact_completion" same_result
parallel_result=$(sed '/^backend-[0-9]*$/d' "$run_dir/first.log")
check_release 2
recorded=$(query sauna_release_east -c "$completed")
[[ -n $recorded && $recorded == "$parallel_result" ]]
assert_result sauna_release_east "SELECT * FROM cancellation_release.complete_without_refund($release_args)" "$recorded"
printf 'Cancellation release verified: dedicated scope, stops, all claims, rollback, replay and resale\n'
