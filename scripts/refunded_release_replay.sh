#!/usr/bin/env bash
# The receipt replay has already created the authorized and stopped cases.
: "${database:?Missing replay database}" "${run_dir:?Missing replay directory}"
: "${cancel_west:?Missing west facility}" "${disable_release:?Missing role update}" "${enable_release:?Missing role update}"
[[ $database == sauna_atlas_replay && $(id -un) == postgres ]]
[[ $(query postgres -c 'SHOW listen_addresses') == '' && $(query postgres -c 'SHOW data_directory') == "$run_dir/cluster" ]]

refunded_case() {
    dispatch_case "$1"
    : "${release_args:?Missing request}" "${site:?Missing facility}" "${booking:?Missing booking}"
    : "${for_booking:?Missing filter}" "${prepare:?Missing refund query}" "${request:?Missing request ID}"
    : "${live:?Missing claims}" "${results:?Missing results}" "${releases:?Missing releases}"
    : "${complete:?Missing waived call}" "${completed:?Missing waived receipt}" "${stops:?Missing stops}"
    releasing=sauna_release_east
    reporting=sauna_dispatch_east
    if [[ $site == "$cancel_west" ]]; then releasing=sauna_release_west; reporting=sauna_dispatch_west; fi
    after="SELECT * FROM cancellation_release.complete_after_refund($release_args)"
    released="SELECT * FROM cancellation_release.refunded_outcome($release_args)"
    listed="SELECT path FROM cancellation_release.pending('$site',NULL,100) WHERE reservation_id='$booking'"
    result_row="SELECT row_to_json(z) FROM public.cancellation_refund_results z WHERE $for_booking"
    one_claim="facility_id='$site' AND id=(SELECT claim_id FROM public.cancellation_claim_snapshots
        WHERE $for_booking AND position=0)"
}
check_reserved() {
    assert_result "$releasing" "$released" ''
    assert_result sauna_admin "$releases" 0
    assert_result sauna_admin "$live" "$1"
    assert_result sauna_admin "$results" "$2"
}
check_refunded() {
    assert_result sauna_admin "$results" 1
    assert_result sauna_admin "$releases" 1
    assert_result sauna_admin "$live" 0
    assert_result sauna_admin "$result_row" "$1"
    assert_result sauna_admin "SELECT count(*)=2 AND count(*) FILTER (WHERE s.total_minor=0)=1
        AND bool_and(c.released_at IS NOT DISTINCT FROM l.released_at AND l.resolved_at=z.resolved_at
        AND l.released_at>=z.resolved_at AND z.resolved_at>=d.authorized_at AND d.authorized_at>=z.started_at
        AND z.result='succeeded' AND z.refund_minor=1000 AND z.refund_id=b.refund_id
        AND r.status='confirmed' AND h.state='confirmed' AND a.state='paid_on_time')
        FROM public.cancellation_claim_snapshots s
        JOIN public.cancellation_inventory_releases l USING (facility_id,reservation_id,request_id,hold_id)
        JOIN public.cancellation_refund_results z USING (facility_id,reservation_id,request_id)
        JOIN public.refund_bindings b USING (facility_id,reservation_id,request_id)
        JOIN public.cancellation_refund_dispatches d ON d.facility_id=z.facility_id AND d.reservation_id=z.reservation_id
            AND d.request_id=z.request_id AND d.refund_key=z.refund_key
        JOIN public.inventory_claims c ON c.facility_id=s.facility_id AND c.id=s.claim_id
        JOIN public.reservations r ON r.facility_id=s.facility_id AND r.id=s.reservation_id
        JOIN public.inventory_holds h ON h.facility_id=s.facility_id AND h.id=s.hold_id
        JOIN public.checkout_attempts a ON a.facility_id=s.facility_id AND a.reservation_id=s.reservation_id
        WHERE s.facility_id='$site' AND s.reservation_id='$booking' AND s.request_id='$request'" t
    assert_result "$releasing" "$complete" ''
    assert_result "$releasing" "$completed" ''
}
observe_again() {
    local sample
    sample=$(query "$reporting" -c "SELECT refund_key,payment_id FROM ($prepare) AS p")
    [[ -n $sample && $sample != *$'\n'* ]]
    IFS='|' read -r key payment <<< "$sample"
    stop_refund="SELECT cancellation_refund.stop($release_args,'$key','$payment','dispute')"
    report_refund="SELECT cancellation_refund.record_verified($release_args,'$key','$payment',
        charge_digest,'JPY',1000,'re_release_$1','$2') FROM ($prepare) AS p"
}

# Neither the owner nor a release login may create a successful refund.
verify_dispatch_privacy
for column in refund_key refund_id started_at; do
    query sauna_admin -c "GRANT INSERT ($column) ON public.cancellation_refund_results TO sauna_release_owner"
    if verify_cancellation_owner sauna_release_owner; then exit 1; fi
    query sauna_admin -c "REVOKE INSERT ($column) ON public.cancellation_refund_results FROM sauna_release_owner"
done
verify_cancellation_owner sauna_release_owner
refunded_case 35
for actor in sauna_app sauna_cancel_east sauna_dispatch_east sauna_checkout_east; do
    expect_denial "$actor" "$after"
    expect_denial "$actor" "$released"
done
for actor in sauna_release_east sauna_release_west sauna_release_unused; do
    expect_denial "$actor" 'SELECT * FROM public.cancellation_refund_dispatches'
    expect_denial "$actor" 'INSERT INTO public.cancellation_refund_results DEFAULT VALUES'
    expect_denial "$actor" "SELECT * FROM cancellation_release.verified_refund($release_args)"
    expect_denial "$actor" "SELECT cancellation_release.write_release($release_args,gen_random_uuid(),1,now(),now())"
done
for actor in sauna_release_west sauna_release_unused; do
    assert_release_denied "$actor" "$after"
    assert_release_denied "$actor" "$released"
done
assert_release_denied "$releasing" "BEGIN ISOLATION LEVEL REPEATABLE READ; $after"
assert_result "$releasing" "${after/$request/00000000-0000-4000-8000-000000000000}" ''
race sauna_admin "$disable_release" '' "$releasing" "$after" release_revoked
query sauna_admin -c "$enable_release"
check_reserved 2 1

# Waived, stopped, failed, permit-only and pending are all distinct.
refunded_case 29
assert_result "$releasing" "$after" ''
assert_result "$releasing" "$released" ''
assert_result sauna_admin "$releases" 1
for number in 31 33 42 44; do
    refunded_case "$number"
    assert_result "$releasing" "$after" ''
    check_reserved 2 1
done
for number in 32 34 36 37 39 40 41 43; do
    refunded_case "$number"
    assert_result "$releasing" "$after" ''
    check_reserved 2 0
done
refunded_case 37
observe_again 37 pending
assert_result "$reporting" "$report_refund" pending
assert_result "$releasing" "$after" ''
check_reserved 2 0

# A legacy success without a protected target or a permit is insufficient.
refunded_case 26
query sauna_admin -c "INSERT INTO public.refund_bindings(
        refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,request_id)
    SELECT 're_legacy_release',facility_id,reservation_id,payment_id,paid_at,expires_at,'$request'
    FROM public.checkout_attempts WHERE $for_booking;
    INSERT INTO public.cancellation_refund_results
    SELECT facility_id,reservation_id,request_id,refund_minor,accepted_at,'succeeded',refund_key,started_at,
           're_legacy_release',clock_timestamp() FROM public.cancellation_refund_starts WHERE $for_booking"
assert_result "$releasing" "$after" ''
check_reserved 2 1

refunded_case 35
saved_result=$(query sauna_admin -c "$result_row")
observe_again 35 succeeded
race "$reporting" "$stop_refund" t "$releasing" "$after" release_revoked rollback release_membership
query postgres -c 'REVOKE sauna_release_extra FROM sauna_release_east'
assert_result sauna_admin "$stops" 0
check_reserved 2 1
assert_result "$releasing" "$listed" after_refund
race "$reporting" "$stop_refund" t "$releasing" "$after" ''
# The refund succeeded, but its stop keeps the booking out of the schedule.
assert_result "$releasing" "$listed" ''
assert_result sauna_admin "$stops AND reason='dispute'" 1
assert_result sauna_admin "$result_row" "$saved_result"
check_reserved 2 1

refunded_case 38
saved_result=$(query sauna_admin -c "$result_row")
observe_again 38 succeeded
race "$reporting" "$stop_refund" t "$releasing" "BEGIN; SELECT count(*) FROM ($after) AS x; ROLLBACK" 1 rollback
check_reserved 2 1
race "$releasing" "$after" same_result "$releasing" "$after" same_result
check_refunded "$saved_result"

known_release=$(query "$releasing" -c "$released")
[[ -n $known_release ]]
resold=$(query sauna_admin -c "INSERT INTO public.inventory_claims
    SELECT facility_id,gen_random_uuid(),product_id,product_kind,resource_id,resource_capacity,
           starts_at,ends_at,seat_slots,clock_timestamp(),NULL FROM public.inventory_claims WHERE $one_claim RETURNING id")
assert_result "$reporting" "$stop_refund" t
assert_result "$releasing" "$released" "$known_release"
assert_result "$releasing" "$after" "$known_release"
assert_result sauna_admin "SELECT released_at IS NULL FROM public.inventory_claims WHERE facility_id='$site' AND id='$resold'" t
assert_result "$releasing" "${released/$request/00000000-0000-4000-8000-000000000000}" ''
assert_release_denied sauna_release_east "$after"
check_refunded "$saved_result"

# A late stop invalidates an otherwise complete request. A committed
# refund alone cannot override a missing or previously released seat.
refunded_case 5
observe_again 5 succeeded
assert_result "$reporting" "$report_refund" succeeded
saved_result=$(query sauna_admin -c "$result_row")
race sauna_admin "$(cancel_stop refund_observed)" '' "$releasing" "$after" ''
assert_result sauna_admin "$result_row" "$saved_result"
check_reserved 2 1

refunded_case 37
observe_again 37 succeeded
race "$reporting" "$report_refund" succeeded "$releasing" "$after" '' rollback
check_reserved 2 0
race "$reporting" "$report_refund" succeeded "$releasing" "BEGIN; SELECT count(*) FROM ($after) AS x; ROLLBACK" 1
check_reserved 2 1
saved_result=$(query sauna_admin -c "$result_row")
success_time=$(query sauna_admin -c "SELECT resolved_at FROM public.cancellation_refund_results WHERE $for_booking")
query sauna_admin -c "UPDATE public.cancellation_refund_results SET resolved_at=clock_timestamp()+interval '1 day'
    WHERE $for_booking"
assert_result "$releasing" "$after" ''
check_reserved 2 1
query sauna_admin -c "UPDATE public.cancellation_refund_results SET resolved_at='$success_time' WHERE $for_booking"
assert_result sauna_admin "$result_row" "$saved_result"

# Even a row counted by UPDATE can be wrong. Check persisted values
# and roll back every seat if a trigger suppresses or changes a write.
first_seat=$(query sauna_admin -c "SELECT id FROM public.inventory_claims WHERE $one_claim")
[[ -n $first_seat ]]
for action in 'RETURN NULL' 'NEW.released_at := NULL; RETURN NEW' 'NEW.released_at := NEW.released_at + make_interval(secs => 0.000001); RETURN NEW'; do
    query sauna_admin -c "BEGIN;
        CREATE FUNCTION public.interrupt_release() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER
        SET search_path=pg_catalog,pg_temp AS 'BEGIN $action; END;';
        REVOKE ALL ON FUNCTION public.interrupt_release() FROM PUBLIC;
        CREATE TRIGGER alter_claim BEFORE UPDATE OF released_at ON public.inventory_claims
            FOR EACH ROW WHEN (OLD.id='$first_seat') EXECUTE FUNCTION public.interrupt_release();
        COMMIT"
    expect_denial "$releasing" "$after" P0001
    grep -Fq 'Incomplete inventory release' "$run_dir/confirmation-error.log"
    check_reserved 2 1
    assert_result sauna_admin "$result_row" "$saved_result"
    query sauna_admin -c 'DROP TRIGGER alter_claim ON public.inventory_claims; DROP FUNCTION public.interrupt_release()'
done
for action in 'RETURN NULL' 'NEW.released_at := NEW.released_at + make_interval(secs => 0.000001); RETURN NEW'; do
    query sauna_admin -c "BEGIN;
        CREATE FUNCTION public.interrupt_release() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER
        SET search_path=pg_catalog,pg_temp AS 'BEGIN $action; END;';
        REVOKE ALL ON FUNCTION public.interrupt_release() FROM PUBLIC;
        CREATE TRIGGER alter_history BEFORE INSERT ON public.cancellation_inventory_releases
            FOR EACH ROW WHEN (NEW.reservation_id='$booking') EXECUTE FUNCTION public.interrupt_release();
        COMMIT"
    expect_denial "$releasing" "$after" P0001
    grep -Fq 'Missing release history' "$run_dir/confirmation-error.log"
    check_reserved 2 1
    assert_result sauna_admin "$result_row" "$saved_result"
    query sauna_admin -c 'DROP TRIGGER alter_history ON public.cancellation_inventory_releases;
        DROP FUNCTION public.interrupt_release()'
done
race "$releasing" "SELECT count(*) FROM ($after) AS x" 1 "$releasing" "BEGIN; SELECT count(*) FROM ($after) AS x; ROLLBACK" 1 rollback
check_reserved 2 1
race sauna_admin "UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE $one_claim" '' \
    "$releasing" "$after" ''
check_reserved 1 1
query sauna_admin -c "UPDATE public.inventory_claims SET released_at=NULL WHERE $one_claim"
race sauna_admin "DELETE FROM public.cancellation_claim_snapshots WHERE $for_booking AND position=0;
    UPDATE public.facilities SET name=name WHERE id='$site'" '' "$releasing" "$after" ''
check_reserved 2 1
assert_result sauna_admin "$result_row" "$saved_result"
verify_release_functions
verify_dispatch_functions
verify_dispatch_privacy
printf 'Refunded releases verified: facility locks, complete allocations, rollback, stops and replay after resale\n'
