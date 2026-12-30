#!/usr/bin/env bash
# Sourced in an isolated shell after all cancellation and release scenarios.
: "${database:?Missing replay database}" "${run_dir:?Missing replay directory}" "${cancel_west:?Missing facility}"
[[ $database == sauna_atlas_replay && $(id -un) == postgres ]]
[[ $(query postgres -c 'SHOW listen_addresses') == '' && $(query postgres -c 'SHOW data_directory') == "$run_dir/cluster" ]]
history_columns='reservation_state,payment_state,refund_state,needs_review,checkout_action,cancellation_action'
history_function=customer_cancellation.reservations
history_case() {
    cancellation_case "$1"
    : "${site:?Missing facility}" "${booking:?Missing booking}" "${customer:?Missing customer}" "${proof:?Missing session}"
    reader=sauna_cancel_east
    if [[ $site == "$cancel_west" ]]; then reader=sauna_cancel_west; fi
    principal="'$site','$customer',$proof"
    detail="$history_function($principal,'$booking',NULL,1)"
    listings="$history_function($principal,NULL,NULL,20)"
}
history_state() {
    history_case "$1"
    assert_result "$reader" "SELECT $history_columns FROM $listings" "$2"
    assert_result "$reader" "SELECT DISTINCT $history_columns FROM $detail" "$2"
}
history_origin() {
    history_case "$1"
    for source in "$listings" "$detail"; do
        assert_result "$reader" "SELECT DISTINCT by_facility FROM $source" "$2"
    done
}
# A decision by the facility and one by the customer lead to the same refund states.
history_state 49 'cancelled|paid|succeeded|f|none|none'
history_state 57 'cancelled|paid|pending|f|none|none'
history_state 60 'cancelled|paid|succeeded|f|none|none'
history_state 45 'cancelled|paid|failed|t|none|none'
history_state 47 'cancelled|paid|pending|t|none|none'
history_state 50 'cancelled|paid|not_required|f|none|none'
for index in 45 47 49 54 57 60; do history_origin "$index" t; done
for index in 3 6 22 38 50 56; do history_origin "$index" f; done
history_state 3  'confirmed|paid|none|f|none|none'
history_state 4  'confirmed|paid|none|f|none|none'
history_state 7  'confirmed|paid|none|f|none|none'
history_state 8  'under_review|unknown|none|t|none|none'
history_state 20 'confirmed|paid|none|f|none|preview'
for index in 10 12 15 24 28; do
    history_state "$index" 'confirmed|paid|none|t|none|none'
done
history_state 25 'under_review|unknown|none|t|none|none'
history_state 6  'cancelled|paid|not_required|f|none|none'
history_state 29 'cancelled|paid|not_required|t|none|none'
assert_result "$reader" "SELECT count(*),sum(quantity*unit_price_minor) FROM $detail" '4|1000'
history_state 22 'cancelled|paid|pending|f|none|none'
history_state 16 'cancelled|paid|pending|t|none|none'
history_state 32 'cancelled|paid|failed|t|none|none'
history_state 34 'cancelled|paid|pending|t|none|none'
history_state 37 'cancelled|paid|succeeded|f|none|none'
for index in 31 38 44; do
    history_state "$index" 'cancelled|paid|succeeded|t|none|none'
done
# The refund failed after its recorded success, so the customer must not read it as finished.
history_state 33 'cancelled|paid|failed|t|none|none'
history_state 42 'cancelled|paid|pending|t|none|none'
history_case 26
expect_denial "$reader" "SELECT count(*) FROM $listings" 28000
query sauna_admin -c "UPDATE public.auth_sessions SET expires_at=clock_timestamp()+interval '5 minutes' WHERE token_hash=$proof"
history_state 26 'cancelled|paid|pending|t|none|none'
for index in 11 27; do
    history_case "$index"
    expect_denial "$reader" "SELECT count(*) FROM $detail" 22000
    expect_denial "$reader" "SELECT count(*) FROM $listings" 22000
done

query sauna_admin -c "$(cat "$run_dir/scripts/fixtures/reservation_history.sql")"
history_case 3
prefix=03000001-0000-4000-8000-
first=${prefix}000000000001
last=${prefix}000000000004
shared="$history_function($principal,'$first',NULL,1)"
western="'$cancel_west','$customer',$proof"
west_detail="$history_function($western,'$first',NULL,1)"
page="SELECT right(booking_id::text,2),has_more FROM $history_function"
assert_result "$reader" "$page($principal,NULL,NULL,2)" $'01|t\n03|t'
assert_result "$reader" "$page($principal,NULL,'${prefix}000000000003',2)" $'02|t\n20|t'
assert_result "$reader" "SELECT count(*),count(DISTINCT booking_id),bool_and(has_more),
    bool_and(item_position IS NULL AND product_id IS NULL AND product_name IS NULL AND starts_at IS NULL
        AND ends_at IS NULL AND quantity IS NULL AND unit_price_minor IS NULL)
    FROM $listings" '20|20|t|t'
assert_result "$reader" "SELECT booking_id,has_more FROM $history_function($principal,NULL,'$last',20)" "$booking|f"
assert_result "$reader" "$page($principal,NULL,'$booking',1)" ''
assert_result sauna_cancel_west "$page($western,NULL,NULL,20)" $'01|f\n21|f'
snapshot_columns='item_position,product_name,unit_price_minor,total_minor,quantity,has_more'
assert_result "$reader" "SELECT $snapshot_columns FROM $shared" $'0|East|1500|1500|1|f\n1|East|0|1500|1|f'
assert_result sauna_cancel_west "SELECT $snapshot_columns FROM $west_detail" $'0|West|0|0|1|f\n1|West|0|0|1|f'
assert_result sauna_cancel_west "SELECT $history_columns FROM $history_function($western,NULL,NULL,20)" \
    $'pending_payment|not_started|none|f|none|cancel_hold\ncancelled|not_started|none|f|none|none'

for actor in sauna_app sauna_checkout_east sauna_release_east sauna_dispatch_east; do
    expect_denial "$actor" "SELECT count(*) FROM $shared"
done
expect_denial "$reader" "SELECT customer_cancellation.history_customer('$customer',$proof,clock_timestamp())"
expect_denial "$reader" "SELECT count(*) FROM customer_cancellation.history_rows($principal,NULL,NULL,20,clock_timestamp())"
expect_denial "$reader" "SELECT count(*) FROM customer_cancellation.history_lines('$site','$first',NULL,1500)"
expect_denial "$reader" "SELECT count(*) FROM public.cancellation_refund_results"
expect_cancel_scope_denial sauna_cancel_west "SELECT count(*) FROM $listings"
expect_cancel_scope_denial sauna_cancel_unused "SELECT count(*) FROM $shared"
expect_cancel_scope_denial "$reader" "SELECT count(*) FROM $west_detail"
expect_cancel_scope_denial "$reader" "BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM $shared"
for invalid in NULL "decode('00','hex')" "sha256(convert_to('staff-3','UTF8'))" "sha256(convert_to('customer-4','UTF8'))"; do
    expect_denial "$reader" "SELECT count(*) FROM $history_function('$site','$customer',$invalid,NULL,NULL,20)" 28000
done
for hidden in "${prefix}000000000021" "${prefix}000000000099" "${prefix}000000000098" 02000001-0000-4000-8000-000000000004; do
    expect_denial "$reader" "SELECT count(*) FROM $history_function($principal,'$hidden',NULL,1)" P0002
    expect_denial "$reader" "SELECT count(*) FROM $history_function($principal,NULL,'$hidden',20)" P0002
done
for invalid in 'NULL,NULL,0' 'NULL,NULL,21' 'NULL,NULL,NULL' "'$first',NULL,2" "'$first','$last',1"; do
    expect_denial "$reader" "SELECT count(*) FROM $history_function($principal,$invalid)" 22023
done

# The display must not start a checkout or change capacity.
target="facility_id='$site' AND reservation_id='$first'"
held_id="SELECT hold_id FROM public.reservation_holds WHERE $target"
hold_filter="facility_id='$site' AND id=($held_id)"
quote_filter="facility_id='$site' AND id=(SELECT quote_id FROM public.inventory_holds WHERE $hold_filter)"
seat_filter="facility_id='$site' AND id IN (SELECT claim_id FROM public.inventory_hold_claims
    WHERE facility_id='$site' AND hold_id=($held_id) AND position=1)"
check_first() {
    assert_result "$reader" "SELECT DISTINCT $history_columns FROM $shared" "$1"
    assert_result "$reader" "SELECT $history_columns FROM $history_function($principal,NULL,NULL,1)" "$1"
}
check_first 'pending_payment|not_started|none|f|start|cancel_hold'
assert_result sauna_admin "SELECT count(*) FROM public.checkout_attempts WHERE $target" 0
assert_result sauna_admin "SELECT count(*) FROM public.inventory_claims WHERE $seat_filter AND released_at IS NULL" 1
assert_result sauna_admin "SELECT count(*) FROM public.reservation_cancellations WHERE $target" 0
query sauna_admin -c "UPDATE public.cart_quotes SET issued_at=issued_at+interval '61 seconds' WHERE $quote_filter"
expect_denial "$reader" "SELECT count(*) FROM $shared" 22000
query sauna_admin -c "UPDATE public.cart_quotes SET issued_at=issued_at-interval '61 seconds',
    expires_at=expires_at-interval '2 minutes' WHERE $quote_filter"
expect_denial "$reader" "SELECT count(*) FROM $listings" 22000
query sauna_admin -c "UPDATE public.cart_quotes SET expires_at=expires_at+interval '2 minutes' WHERE $quote_filter;
    UPDATE public.reservations SET total_minor=1 WHERE facility_id='$site' AND id='$first'"
expect_denial "$reader" "SELECT count(*) FROM $shared" 22000
query sauna_admin -c "UPDATE public.reservations SET total_minor=1500 WHERE facility_id='$site' AND id='$first';
    DELETE FROM public.reservation_item_positions WHERE facility_id='$site' AND reservation_id='$last' AND position=1"
expect_denial "$reader" "SELECT count(*) FROM $history_function($principal,'$last',NULL,1)" 22000
expect_denial "$reader" "SELECT count(*) FROM $listings" 22000
query sauna_admin -c "INSERT INTO public.reservation_item_positions SELECT facility_id,reservation_id,id,1
    FROM public.reservation_items WHERE facility_id='$site' AND reservation_id='$last' AND unit_price_minor=0"

change_status() {
    query sauna_admin -c "UPDATE public.inventory_holds SET state='$1' WHERE $hold_filter;
        UPDATE public.reservations SET status='$1' WHERE facility_id='$site' AND id='$first'"
}
change_status expired
check_first 'under_review|unknown|none|t|none|none'
change_status pending_payment
query sauna_admin -c "UPDATE public.inventory_holds SET expires_at=created_at+interval '10 seconds' WHERE $hold_filter"
check_first 'expired|not_started|none|f|none|none'
query sauna_admin -c "UPDATE public.inventory_holds SET expires_at=created_at+interval '1 hour' WHERE $hold_filter;
    INSERT INTO public.checkout_attempts(facility_id,reservation_id,user_id,reservation_status,create_key,refund_key,
        currency,total_minor,expires_at,created_at)
    SELECT facility_id,'$first',user_id,state,gen_random_uuid(),gen_random_uuid(),'JPY',1500,expires_at,created_at
    FROM public.inventory_holds WHERE $hold_filter"
check_first 'pending_payment|checkout_started|none|f|resume|none'
query sauna_admin -c "UPDATE public.checkout_attempts SET state='open',session_id='cs_test_history' WHERE $target"
check_first 'pending_payment|checkout_started|none|f|resume|none'
query sauna_admin -c "INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind)
    VALUES ('$site','$first','observed')"
check_first 'processing|processing|none|t|none|none'
query sauna_admin -c "DELETE FROM public.checkout_refund_evidence WHERE $target;
    INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
    VALUES ('$site','$first','open','refunding')"
check_first 'processing|processing|none|t|none|none'
query sauna_admin -c "DELETE FROM public.checkout_refund_history WHERE $target;
    INSERT INTO public.checkout_completion_observations(facility_id,reservation_id) VALUES ('$site','$first')"
check_first 'processing|processing|none|f|none|none'
query sauna_admin -c "DELETE FROM public.checkout_completion_observations WHERE $target;
    INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
    SELECT 'evt_history_'||i,'$site','$first','cs_test_history','checkout.session.completed',true,'pi_history'
    FROM generate_series(1,2) i"
check_first 'processing|processing|none|f|none|none'
query sauna_admin -c "UPDATE public.checkout_event_receipts SET payment_id='pi_history_other' WHERE event_id='evt_history_2'"
check_first 'processing|processing|none|t|none|none'
query sauna_admin -c "DELETE FROM public.checkout_event_receipts WHERE $target;
    UPDATE public.checkout_attempts SET state='payment_unresolved' WHERE $target"
check_first 'processing|processing|none|f|none|none'
query sauna_admin -c "UPDATE public.checkout_attempts SET state='paid_on_time',payment_id='pi_history',
    paid_at=created_at+interval '1 second' WHERE $target"
check_first 'awaiting_confirmation|paid|none|f|none|none'
release_one="UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE $seat_filter"
restore_one="UPDATE public.inventory_claims SET released_at=NULL WHERE $seat_filter"
query sauna_admin -c "$release_one"
check_first 'awaiting_confirmation|paid|none|t|none|none'
query sauna_admin -c "$restore_one;
    UPDATE public.checkout_attempts SET state='expired',payment_id=NULL,paid_at=NULL WHERE $target"
change_status expired
check_first 'under_review|unknown|none|t|none|none'
query sauna_admin -c "UPDATE public.checkout_attempts SET expires_at=created_at+interval '10 seconds' WHERE $target;
    UPDATE public.inventory_holds SET expires_at=created_at+interval '10 seconds' WHERE $hold_filter"
check_first 'expired|expired|none|f|none|none'

change_status pending_payment
query sauna_admin -c "UPDATE public.checkout_attempts SET state='open' WHERE $target"
check_first 'processing|processing|none|f|none|none'
query sauna_admin -c "$release_one"
check_first 'processing|processing|none|t|none|none'
query sauna_admin -c "$restore_one;
    UPDATE public.checkout_attempts SET state='refunding',payment_id='pi_history',paid_at=expires_at+interval '1 second',
        refund_started_at=expires_at+interval '2 seconds' WHERE $target"
check_first 'under_review|unknown|none|t|none|none'
query sauna_admin -c "INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
    VALUES ('$site','$first','open','refunding')"
check_first 'processing|paid|pending|f|none|none'
query sauna_admin -c "UPDATE public.checkout_attempts SET refund_started_at=expires_at WHERE $target"
check_first 'under_review|unknown|none|t|none|none'
query sauna_admin -c "UPDATE public.checkout_attempts SET refund_started_at=clock_timestamp()+interval '1 day' WHERE $target"
check_first 'under_review|unknown|none|t|none|none'
query sauna_admin -c "UPDATE public.checkout_attempts SET refund_started_at=paid_at,state='refund_failed' WHERE $target;
    INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
    VALUES ('$site','$first','refunding','refund_failed')"
check_first 'processing|paid|failed|t|none|none'
query sauna_admin -c "DELETE FROM public.checkout_refund_history WHERE $target AND state='refund_failed';
    INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
    VALUES ('$site','$first','refunding','refund_pending');
    WITH binding AS (
        INSERT INTO public.refund_bindings(refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,late_refund_id)
        SELECT 're_history',facility_id,reservation_id,payment_id,paid_at,expires_at,'re_history'
        FROM public.checkout_attempts WHERE $target
    )
    UPDATE public.checkout_attempts SET state='refund_pending',refund_id='re_history' WHERE $target"
check_first 'under_review|unknown|none|t|none|none'
query sauna_admin -c "INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind,charge_digest)
    VALUES ('$site','$first','charge',sha256(convert_to('history-evidence','UTF8'))),('$site','$first','observed',NULL)"
check_first 'processing|paid|pending|f|none|none'
query sauna_admin -c "$release_one"
check_first 'processing|paid|pending|t|none|none'
all_seats="facility_id='$site' AND id IN (SELECT claim_id FROM public.inventory_hold_claims
    WHERE facility_id='$site' AND hold_id=($held_id))"
query sauna_admin -c "UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE $all_seats AND released_at IS NULL;
    UPDATE public.checkout_attempts SET state='refunded' WHERE $target;
    INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
    VALUES ('$site','$first','refund_pending','refunded')"
change_status expired
assert_result sauna_admin "SELECT count(*) FROM public.inventory_claims WHERE $all_seats AND released_at IS NOT NULL" 2
check_first 'expired|paid|succeeded|f|none|none'
query sauna_admin -c "DELETE FROM public.checkout_refund_evidence WHERE $target AND kind='charge'"
check_first 'under_review|unknown|none|t|none|none'

race sauna_admin "UPDATE public.cancellation_request_roles SET enabled=false WHERE role_name='sauna_cancel_east'" '' \
    "$reader" "SELECT count(*) FROM $listings" cancellation_revoked
query sauna_admin -c "UPDATE public.cancellation_request_roles SET enabled=true WHERE role_name='sauna_cancel_east'"
revoke="UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE token_hash=$proof"
race sauna_admin "$revoke" '' "$reader" "SELECT count(*) FROM $shared" 2 rollback
race sauna_admin "$revoke" '' "$reader" "SELECT count(*) FROM $shared" history_revoked
history_case 4
race sauna_admin "UPDATE public.passkey_credentials SET revoked_at=clock_timestamp() WHERE user_id='$customer'" '' \
    "$reader" "SELECT count(*) FROM $listings" history_revoked
history_case 7
# Block after the customer lock, when only the final guard can discard rows.
query sauna_admin -c "UPDATE public.auth_sessions SET expires_at=clock_timestamp()+interval '3 seconds' WHERE token_hash=$proof"
race sauna_admin "LOCK TABLE public.reservation_items IN ACCESS EXCLUSIVE MODE" '' \
    "$reader" "SELECT count(*) FROM $detail" history_revoked rollback cancellation_expiry
printf 'Customer reservation history verified across facilities, pages, access waits and payment states\n'
