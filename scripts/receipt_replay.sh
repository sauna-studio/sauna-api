#!/usr/bin/env bash
# Only the socket replay provisions both the worker and the synthetic bookings.
: "${database:?Missing replay database}" "${run_dir:?Missing replay directory}"
: "${cancel_west:?Missing west facility}"
[[ $database == sauna_atlas_replay && $(id -un) == postgres ]]
[[ $(query postgres -c 'SHOW listen_addresses') == '' && $(query postgres -c 'SHOW data_directory') == "$run_dir/cluster" ]]

receipt_case() {
    local role=sauna_cancel_east
    dispatch_case "$1"
    : "${site:?Missing facility}" "${booking:?Missing booking}" "${request:?Missing request}"
    : "${accept:?Missing cancellation}" "${release_args:?Missing identifiers}" "${for_booking:?Missing target}"
    : "${results:?Missing results}" "${releases:?Missing release query}" "${live:?Missing live claims}"
    : "${state_sql:?Missing dispatch status}" "${sent:?Missing dispatch count}" "${stops:?Missing stop count}"
    writer=sauna_dispatch_east
    if [[ $site == "$cancel_west" ]]; then writer=sauna_dispatch_west; role=sauna_cancel_west; fi
    assert_result "$role" "$accept" 'JPY|0|1000'
    digest="sha256(convert_to('receipt-$1','UTF8'))"
    read_dispatch "$writer" "$digest"
    : "${refund_key:?Missing key}" "${payment_id:?Missing payment}" "${authorize:?Missing authorization}"
    : "${mark_stop:?Missing stop}" "${stop_args:?Missing stop arguments}"
    observation_args="$stop_args,$digest,'JPY',1000"
    receipt_query="SELECT * FROM cancellation_refund.receipt($release_args,'$refund_key')"
    lookup="SELECT refund_id,resolved_us IS NOT NULL,stopped FROM cancellation_refund.receipt($release_args,'$refund_key')"
    binding_count="SELECT count(*) FROM public.refund_bindings WHERE $for_booking"
    external="re_receipt_$1"
    pending=$(observation "$external" pending)
    success=$(observation "$external" succeeded)
    failure=$(observation "$external" failed)
    assert_result "$writer" "$receipt_query" ''
    assert_result "$writer" "$success" ''
    assert_result sauna_admin "$stops" 0
    assert_result sauna_admin "$binding_count" 0
    assert_result "$writer" "$authorize" t
    assert_result "$writer" "$lookup" '|f|f'
}
observation() {
    printf "SELECT cancellation_refund.record_verified(%s,'%s','%s')" "$observation_args" "$1" "$2"
}
check_kept() {
    assert_result sauna_admin "$sent" 1
    assert_result sauna_admin "$results" "$1"
    assert_result sauna_admin "$binding_count" "$2"
    assert_result sauna_admin "$releases" 0
    assert_result sauna_admin "$live" 2
    assert_result "$writer" "$authorize" f
}

receipt_case 31
for actor in sauna_app sauna_cancel_east sauna_release_east sauna_checkout_east; do
    expect_denial "$actor" "$receipt_query"
    expect_denial "$actor" "$success"
done
for actor in sauna_dispatch_east sauna_dispatch_west sauna_dispatch_unused; do
    expect_denial "$actor" 'SELECT * FROM public.refund_bindings'
    expect_denial "$actor" 'INSERT INTO public.cancellation_refund_results DEFAULT VALUES'
    expect_denial "$actor" 'UPDATE public.cancellation_refund_results SET result=result'
done
expect_denial sauna_app 'SELECT refund_id FROM public.refund_bindings'
expect_denial sauna_app 'INSERT INTO public.refund_bindings(request_id) VALUES (gen_random_uuid())'
for actor in sauna_dispatch_west sauna_dispatch_unused; do
    check_dispatch_denied "$actor" "$receipt_query"
    check_dispatch_denied "$actor" "$success"
done
check_dispatch_denied "$writer" "BEGIN ISOLATION LEVEL REPEATABLE READ; $success"
assert_result "$writer" "${receipt_query/$refund_key/00000000-0000-4000-8000-000000000000}" ''
for identifier in "$refund_key" "$booking" "$request"; do
    assert_result "$writer" "${success/$identifier/00000000-0000-4000-8000-000000000000}" ''
done
assert_result sauna_admin "$stops" 0
check_kept 0 0

# Test each rejected observation in its own rolled-back transaction.
for bad in "${success/$payment_id/pi_unknown}" "${success/JPY/USD}" "${success/,1000,/,999,}" \
           "${success/receipt-31/another}" "${success/\'$external\'/NULL}" "${success/\'succeeded\'/NULL}" \
           "${success/$external/re_}" "${success/$external/re_あ}" "${success/succeeded/unknown}" \
           "${success/\'$external\'/\'re_\'||repeat(\'x\',253)}"; do
    [[ $bad != "$success" ]]
    assert_result "$writer" "BEGIN; $bad; $lookup; ROLLBACK" $'stopped\n|f|t'
done
race "$writer" "$pending" pending "$writer" "$pending" pending
assert_result "$writer" "$state_sql" 't|f'
assert_result "$writer" "$lookup" "$external|f|f"
check_kept 0 1
race "$writer" "$success" succeeded "$writer" "$success" succeeded
known=$(query "$writer" -c "$receipt_query")
assert_result "$writer" "$lookup" "$external|t|f"
assert_result "$writer" "$pending" succeeded
assert_result "$writer" "$receipt_query" "$known"
assert_result sauna_admin "SELECT count(*) FROM public.cancellation_refund_results r
    JOIN public.cancellation_refund_dispatches d USING(facility_id,reservation_id,request_id,refund_key,started_at)
    WHERE r.refund_id='$external' AND r.resolved_at>=d.authorized_at AND r.refund_minor=1000" 1
check_kept 1 1

# The success is looked up again every day at first, then every week, and at last not at all.
due="SELECT request_id FROM cancellation_refund.due_checks('$site',NULL,100) WHERE reservation_id='$booking'"
check="SELECT cancellation_refund.record_check($release_args,'$refund_key')"
age_records() {
    # Only the ages matter here, so the references to the other records stay behind.
    query postgres --dbname="$database" -c "BEGIN; SET LOCAL session_replication_role=replica;
        UPDATE public.cancellation_refund_results SET accepted_at=accepted_at-interval '$1',
            started_at=started_at-interval '$1',resolved_at=resolved_at-interval '$1' WHERE $for_booking;
        UPDATE public.cancellation_refund_checks SET checked_at=checked_at-interval '$2' WHERE $for_booking; COMMIT"
}
age_visit() {
    query postgres --dbname="$database" -c "BEGIN; SET LOCAL session_replication_role=replica;
        UPDATE public.reservation_cancellations SET reservation_created_at=reservation_created_at-interval '$1',
            checkout_created_at=checkout_created_at-interval '$1',hold_expires_at=hold_expires_at-interval '$1',
            confirmed_at=confirmed_at-interval '$1',policy_effective_at=policy_effective_at-interval '$1',
            first_use_at=first_use_at-interval '$1',accepted_at=accepted_at-interval '$1' WHERE $for_booking; COMMIT"
}
for actor in sauna_app sauna_cancel_east sauna_release_east sauna_checkout_east; do
    expect_denial "$actor" "$due"
    expect_denial "$actor" "$check"
done
for actor in sauna_dispatch_east sauna_dispatch_west sauna_dispatch_unused; do
    expect_denial "$actor" 'SELECT * FROM public.cancellation_refund_checks'
    expect_denial "$actor" 'UPDATE public.cancellation_refund_checks SET checked_at=checked_at'
done
for actor in sauna_dispatch_west sauna_dispatch_unused; do
    check_dispatch_denied "$actor" "$due"
    check_dispatch_denied "$actor" "$check"
done
for size in NULL 0 101; do
    expect_denial "$writer" "SELECT * FROM cancellation_refund.due_checks('$site',NULL,$size)" 22023
done
for identifier in "$refund_key" "$booking" "$request"; do
    assert_result "$writer" "${check/$identifier/00000000-0000-4000-8000-000000000000}" f
done
checked="SELECT count(*) FROM public.cancellation_refund_checks WHERE $for_booking"
assert_result "$writer" "$due" ''
age_records '23 hours' 0
assert_result "$writer" "$due" ''
age_records '1 hour' 0
assert_result "$writer" "$due" "$request"
assert_result "$writer" "SELECT count(*) FROM cancellation_refund.due_checks('$site','$booking',100) WHERE reservation_id='$booking'" 0
assert_result sauna_admin "$checked" 0
race "$writer" "$check" t "$writer" "$check" t
assert_result sauna_admin "$checked" 1
assert_result "$writer" "$due" ''
age_records '33 days' '1 day'
assert_result "$writer" "$due" "$request"
age_records '1 day' 0
assert_result "$writer" "$due" ''
age_records 0 '6 days'
assert_result "$writer" "$due" "$request"
# The visit is still ahead, so the time for a dispute has not even begun.
age_records '165 days' '165 days'
assert_result "$writer" "$due" "$request"
visit=$(query sauna_admin -c "SELECT ceil(extract(epoch FROM first_use_at-clock_timestamp())/86400) FROM public.reservation_cancellations WHERE $for_booking")
age_visit "$((visit+178)) days"
assert_result "$writer" "$due" "$request"
age_visit '3 days'
assert_result "$writer" "$due" ''
age_visit "-$((visit+181)) days"
assert_result "$writer" "$due" "$request"
age_records '-200 days' 0
assert_result "$writer" "$receipt_query" "$known"

query sauna_app -c "INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind)
    VALUES ('$site','$booking','observed')"
assert_result "$writer" "$receipt_query" "${known%|f}|t"
# Evidence of another refund is a problem already. The refund itself can still fail.
age_records '1 day' '1 day'
assert_result "$writer" "$due" "$request"
assert_result "$writer" "BEGIN; $mark_stop; $due; ROLLBACK" t
age_records '-1 day' '-1 day'
assert_result "$writer" "$pending" stopped
check_kept 1 1

receipt_case 32
race "$writer" "$failure" stopped "$writer" "$success" stopped
assert_result "$writer" "$lookup" "$external|f|t"
assert_result sauna_admin "$stops AND reason='failed'" 1
check_kept 0 1

receipt_case 33
race "$writer" "$success" succeeded "$writer" "$failure" stopped
assert_result "$writer" "$lookup" "$external|t|t"
assert_result "$writer" "$pending" stopped
check_kept 1 1

receipt_case 34
race "$writer" "$pending" pending "$writer" "$(observation re_other succeeded)" stopped
assert_result "$writer" "$lookup" "$external|f|t"
assert_result "$writer" "$success" stopped
assert_result sauna_admin "$stops AND reason='conflict'" 1
check_kept 0 1

# Site locks do not serialize different facilities. Prove that the second
# connection waited on the same external ID even when the first rolls back.
receipt_case 35
east_success=$success
east_lookup=$lookup
east_external=$external
receipt_case 36
west_success=$(observation "$east_external" succeeded)
race sauna_dispatch_east "$east_success" succeeded "$writer" "$west_success" dispatch_revoked rollback dispatch_membership
query postgres -c 'REVOKE sauna_dispatch_extra FROM sauna_dispatch_west'
assert_result "$writer" "$lookup" '|f|f'
race sauna_dispatch_east "$east_success" succeeded "$writer" "$west_success" stopped commit refund_advisory
assert_result sauna_dispatch_east "$east_lookup" "$east_external|t|f"
assert_result "$writer" "$lookup" '|f|t'
assert_result sauna_admin "$stops AND reason='conflict'" 1
check_kept 0 0

receipt_case 37
east_success=$success
east_lookup=$lookup
east_external=$external
receipt_case 38
west_success=$(observation "$east_external" succeeded)
race sauna_dispatch_east "$east_success" succeeded "$writer" "$west_success" succeeded rollback refund_advisory
assert_result sauna_dispatch_east "$east_lookup" '|f|f'
assert_result "$writer" "$lookup" "$east_external|t|f"
check_kept 1 1

# An external observation is still significant when allocations no
# longer match. Repairing a seat later cannot erase a permanent stop.
receipt_case 39
snapshot_position="facility_id='$site' AND id IN
    (SELECT claim_id FROM public.cancellation_claim_snapshots WHERE $for_booking AND position=0)"
race sauna_admin "UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE $snapshot_position" '' \
    "$writer" "$success" stopped
query sauna_admin -c "UPDATE public.inventory_claims SET released_at=NULL WHERE $snapshot_position"
assert_result "$writer" "$lookup" "$external|f|t"
assert_result "$writer" "$success" stopped
check_kept 0 1

receipt_case 40
race "$writer" "$mark_stop" t "$writer" "$success" stopped
assert_result "$writer" "$lookup" "$external|f|t"
check_kept 0 1

receipt_case 41
race sauna_admin "$(cancel_stop dispute_observed)" '' "$writer" "$success" stopped
assert_result "$writer" "$lookup" "$external|f|t"
check_kept 0 1

# Skipping the success row must roll back a newly inserted ID without
# damaging a pending one that was committed in a different transaction.
receipt_case 42
query sauna_admin <<'SQL'
BEGIN;
CREATE FUNCTION public.skip_refund_result() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER
SET search_path=pg_catalog,pg_temp AS $$ BEGIN RETURN NULL; END; $$;
REVOKE ALL ON FUNCTION public.skip_refund_result() FROM PUBLIC;
CREATE TRIGGER skip_refund_result BEFORE INSERT ON public.cancellation_refund_results
    FOR EACH ROW WHEN (NEW.refund_id='re_receipt_42') EXECUTE FUNCTION public.skip_refund_result();
COMMIT;
SQL
expect_denial "$writer" "$success" P0001
grep -Fq 'Missing refund result' "$run_dir/confirmation-error.log"
check_kept 0 0
assert_result "$writer" "$pending" pending
expect_denial "$writer" "$success" P0001
grep -Fq 'Missing refund result' "$run_dir/confirmation-error.log"
check_kept 0 1
query sauna_admin -c 'DROP TRIGGER skip_refund_result ON public.cancellation_refund_results;
    DROP FUNCTION public.skip_refund_result()'
race "$writer" "$success" succeeded "$writer" "$lookup" "$external|f|f" rollback
race "$writer" "$success" succeeded "$writer" "$lookup" "$external|t|f"
query "$writer" -c "$success" >/dev/null
assert_result "$writer" "$lookup" "$external|t|f"
check_kept 1 1

# The FK alone does not order authorization and resolution. A corrupt
# authorization time must not report an earlier result as successful.
query sauna_admin -c "UPDATE public.cancellation_refund_dispatches
    SET authorized_at=clock_timestamp()+interval '1 day' WHERE $for_booking"
assert_result "$writer" "$lookup" "$external|f|t"
assert_result "$writer" "$success" stopped
check_kept 1 1

# The other writer is the ordinary application. Its existing late path
# can set late_refund_id but cannot write request_id or inspect bindings.
query sauna_admin <<'SQL'
DO $$
DECLARE
    site uuid := gen_random_uuid();
    booking uuid;
    customer uuid;
    held uuid;
    quote uuid;
    created timestamptz := clock_timestamp()-interval '1 day';
    deadline timestamptz := created+interval '20 minutes';
BEGIN
    INSERT INTO public.facilities(id,name,time_zone) VALUES (site,'Late receipt site','Asia/Tokyo');
    FOR i IN 1..2 LOOP
        customer := gen_random_uuid();
        INSERT INTO public.users(id) VALUES (customer);
        booking := gen_random_uuid();
        held := gen_random_uuid();
        quote := gen_random_uuid();
        INSERT INTO public.cart_quotes VALUES
            (site,quote,customer,'JPY',1000,created-interval '1 minute',created+interval '1 minute');
        INSERT INTO public.inventory_holds(facility_id,id,user_id,quote_id,request_id,created_at,expires_at,state)
            VALUES (site,held,customer,quote,gen_random_uuid(),created,deadline,'pending_payment');
        INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor,created_at)
            VALUES (site,booking,customer,'pending_payment','JPY',1000,created);
        INSERT INTO public.reservation_holds VALUES (site,booking,customer,held,'pending_payment','not_started');
        INSERT INTO public.checkout_attempts VALUES
            (site,booking,customer,'pending_payment',gen_random_uuid(),gen_random_uuid(),'JPY',1000,deadline,created,
             'refunding','cs_test_late_receipt_'||i,'pi_late_receipt_'||i,deadline,NULL,deadline);
    END LOOP;
END;
$$;
SQL
late_observation() {
    printf '%s' "DO \$late\$
    BEGIN
        PERFORM 1 FROM public.checkout_attempts WHERE payment_id='pi_late_receipt_$1' FOR UPDATE;
        PERFORM pg_advisory_xact_lock(hashtextextended('$2',200));
        INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
        SELECT facility_id,reservation_id,state,'refund_pending' FROM public.checkout_attempts
        WHERE payment_id='pi_late_receipt_$1' AND state='refunding';
        WITH bind AS (
            INSERT INTO public.refund_bindings(refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,late_refund_id)
            SELECT '$2',facility_id,reservation_id,payment_id,paid_at,expires_at,'$2' FROM public.checkout_attempts
            WHERE payment_id='pi_late_receipt_$1' AND state='refunding'
            ON CONFLICT DO NOTHING
        )
        UPDATE public.checkout_attempts SET state='refund_pending',refund_id='$2'
        WHERE payment_id='pi_late_receipt_$1' AND state='refunding';
        IF NOT FOUND THEN RAISE EXCEPTION 'Expected pending late refund'; END IF;
    END;
    \$late\$"
}
receipt_case 43
late_a=$(late_observation 1 "$external")
race sauna_app "$late_a" '' "$writer" "$success" stopped commit refund_advisory
assert_result "$writer" "$lookup" '|f|t'
assert_result sauna_admin "$stops AND reason='conflict'" 1
assert_result sauna_admin "SELECT payment_id FROM public.refund_bindings WHERE refund_id='$external'" pi_late_receipt_1
check_kept 0 0
receipt_case 44
late_b=$(late_observation 2 "$external")
race sauna_app "$late_b" '' "$writer" "BEGIN; $pending; ROLLBACK" pending rollback refund_advisory
race "$writer" "$pending" pending sauna_app "$late_b" checkout_refund_binding_fk commit refund_advisory
assert_result sauna_admin "SELECT state,refund_id FROM public.checkout_attempts WHERE payment_id='pi_late_receipt_2'" 'refunding|'
assert_result sauna_admin "SELECT count(*) FROM public.checkout_refund_history h JOIN public.checkout_attempts a
    USING(facility_id,reservation_id) WHERE a.payment_id='pi_late_receipt_2'" 0
assert_result "$writer" "$success" succeeded
check_kept 1 1

# A later dispute or an unlinked external refund does not change
# when the verified refund succeeded. It must still block settlement.
known=$(query "$writer" -c "$receipt_query")
race sauna_admin "$(cancel_stop dispute_observed)" '' "$writer" "$pending" stopped
assert_result "$writer" "$receipt_query" "${known%|f}|t"
assert_result "$writer" "$success" stopped
check_kept 1 1
verify_dispatch_functions
verify_cancellation_owner sauna_dispatch_owner
printf 'Refund receipts verified: scoped IDs, permanent stops, cross-path races and retained inventory\n'
