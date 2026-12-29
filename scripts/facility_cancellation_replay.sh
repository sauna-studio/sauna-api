#!/usr/bin/env bash
# Sourced after the refund and release suites. Their logins carry a facility's
# decision from acceptance to the released seats.
: "${database:?Missing replay database}" "${run_dir:?Missing replay directory}"
: "${cancel_east:?Missing east facility}" "${cancel_west:?Missing west facility}"
: "${enable:?Missing role update}" "${disable:?Missing role update}"
[[ $database == sauna_atlas_replay && $(id -un) == postgres ]]
[[ $(query postgres -c 'SHOW listen_addresses') == '' && $(query postgres -c 'SHOW data_directory') == "$run_dir/cluster" ]]

# Cases 45-48 also decide: a manager, an owner and a staff member in the
# east, and a manager in the west. Everyone else is only a customer.
person() { printf '02000002-0000-4000-8000-%012d' "$1"; }
query sauna_admin -c "INSERT INTO public.facility_memberships(facility_id,user_id,role) VALUES
    ('$cancel_east','$(person 45)','manager'),('$cancel_east','$(person 46)','owner'),
    ('$cancel_east','$(person 47)','staff'),('$cancel_west','$(person 48)','manager')"

facility_case() {
    dispatch_case "$1"
    : "${site:?Missing facility}" "${booking:?Missing booking}" "${request:?Missing request}" "${customer:?Missing customer}"
    : "${accept:?Missing request}" "${receipt:?Missing receipt}" "${preview:?Missing preview}" "${saved:?Missing count}"
    login=sauna_cancel_east
    if [[ $site == "$cancel_west" ]]; then login=sauna_cancel_west; fi
    acting "${2:-45}"
}
acting() {
    staff_id=$(person "$1")
    staff_proof="sha256(convert_to('staff-$1','UTF8'))"
    decision="'$site','$booking','$request','$staff_id',$staff_proof"
    look="SELECT state,currency,total_minor,refund_minor,by_facility,unblocked_claims
        FROM customer_cancellation.facility_preview('$site','$booking','$staff_id',$staff_proof)"
    decide="SELECT currency,refund_minor,reason FROM customer_cancellation.facility_accept($decision,'flood','JPY',1000)"
    decided="SELECT currency,refund_minor,reason FROM customer_cancellation.facility_outcome($decision)"
    everything="customer_cancellation.facility_refunds('$site','$staff_id',$staff_proof,false,NULL,NULL,51)"
    unsettled="customer_cancellation.facility_refunds('$site','$staff_id',$staff_proof,true,NULL,NULL,51)"
    shown="SELECT refund_state,coalesce(attention,'-'),resolved_at IS NOT NULL,by_facility FROM $everything WHERE booking_id='$booking'"
}
offered='available|JPY|1000|1000||2'
agreed='JPY|1000|flood'

# Neither other logins nor a login of another facility may decide.
facility_case 49
for actor in sauna_app sauna_checkout_east sauna_dispatch_east sauna_release_east; do
    for call in "$look" "$decide" "$decided"; do expect_denial "$actor" "$call"; done
done
for actor in sauna_cancel_east sauna_cancel_west; do
    expect_denial "$actor" "SELECT customer_cancellation.staff_allows($(printf "'%s','%s'" "$site" "$staff_id"),$staff_proof,true,now())"
    expect_denial "$actor" "SELECT customer_cancellation.lock_staff('$site','$staff_id',$staff_proof)"
done
for call in "$look" "$decide" "$decided"; do
    expect_cancel_scope_denial sauna_cancel_west "$call"
    expect_cancel_scope_denial sauna_cancel_unused "$call"
    expect_cancel_scope_denial sauna_cancel_east "BEGIN ISOLATION LEVEL REPEATABLE READ; $call"
done

# The visit starts in less than a day. The customer would get nothing back.
assert_result "$login" "$preview" 'JPY|1000|0|at_least_24_hours_before'
for person_number in 45 46 47; do
    acting "$person_number"
    assert_result "$login" "$look" "$offered"
done
acting 47
assert_result "$login" "$decide" ''
for outsider in 48 50; do
    acting "$outsider"
    for call in "$look" "$decide" "$decided"; do assert_result "$login" "$call" ''; done
done
acting 45
# A customer session of the same person, another person's session and a malformed digest.
for proof_sql in "sha256(convert_to('customer-45','UTF8'))" "sha256(convert_to('staff-46','UTF8'))" "decode('00','hex')" NULL; do
    for call in "$look" "$decide" "$decided"; do assert_result "$login" "${call/$staff_proof/$proof_sql}" ''; done
done
for terms in "'flood','JPY',999" "'flood','JPY',0" "'flood','USD',1000" "'storm','JPY',1000" "NULL,'JPY',1000" "'flood',NULL,1000" "'flood','JPY',NULL"; do
    assert_result "$login" "SELECT * FROM customer_cancellation.facility_accept($decision,$terms)" ''
done
assert_result "$login" "${look/$booking/00000000-0000-4000-8000-000000000000}" ''
assert_result sauna_admin "$saved" 0

# A lost reply, a repeated request and later changes of the decider.
race "$login" "$decide" "$agreed" "$login" "$decide" "$agreed"
assert_result sauna_admin "SELECT fee_minor,refund_minor,user_id='$customer',decided_by='$staff_id',closure_reason,
    first_use_at-accepted_at<interval '24 hours' FROM public.reservation_cancellations WHERE $for_booking" '0|1000|t|t|flood|t'
assert_result sauna_admin "SELECT count(*) FROM public.cancellation_claim_snapshots WHERE $for_booking AND request_id='$request'" 2
assert_result "$login" "$decided" "$agreed"
assert_result "$login" "$look" 'accepted|JPY|1000|1000|t|'
assert_result "$login" "${decide/\'flood\'/\'weather\'}" ''
assert_result "$login" "${decide/$request/$(person 99)}" ''
assert_result "$login" "${decide/,1000)/,999)}" ''
assert_result "$login" "${decide/\'JPY\'/\'USD\'}" ''
accepted_request=$request
acting 46
assert_result "$login" "$decide" ''
assert_result "$login" "$decided" "$agreed"
# The customer cannot read the decision through the receipt or repeat it.
for call in "$receipt" "$accept" "$kept" "$preview"; do assert_result "$login" "$call" ''; done
query sauna_admin -c "UPDATE public.facility_memberships SET role='staff' WHERE user_id='$(person 45)'"
acting 45
assert_result "$login" "$decide" ''
assert_result "$login" "$decided" "$agreed"
query sauna_admin -c "UPDATE public.facility_memberships SET role='manager' WHERE user_id='$(person 45)'"

# The whole refund goes through the same permit, receipt and release.
settle_decision() {
    digest="sha256(convert_to('facility-$1','UTF8'))"
    read_dispatch "$2" "$digest"
    : "${refund_key:?Missing key}" "${authorize:?Missing authorization}" "${stop_args:?Missing stop arguments}"
    observation_args="$stop_args,$digest,'JPY',1000"
    assert_result "$2" "$authorize" t
    assert_result "$2" "$authorize" f
    assert_result "$2" "$(observation "re_facility_$1" pending)" pending
    assert_result "$3" "SELECT * FROM cancellation_release.complete_after_refund($release_args)" ''
    assert_result "$2" "$(observation "re_facility_$1" succeeded)" succeeded
    assert_result sauna_admin "$live" 2
    assert_result "$3" "SELECT count(*) FROM cancellation_release.complete_after_refund($release_args)" 1
    assert_result "$3" "SELECT count(*) FROM cancellation_release.complete_after_refund($release_args)" 1
    assert_result "$3" "$complete" ''
    assert_result sauna_admin "$live" 0
    assert_result sauna_admin "$results" 1
    assert_result sauna_admin "$releases" 1
    assert_result sauna_admin "$stops" 0
}
settle_decision 49 sauna_dispatch_east sauna_release_east
assert_result "$login" "$decide" "$agreed"
assert_result "$login" "$decided" "$agreed"

# An ID that the other facility used already cannot be used again.
facility_case 60 48
assert_result "$login" "${decide/$request/$accepted_request}" ''
assert_result sauna_admin "$saved" 0
assert_result "$login" "$decide" "$agreed"
settle_decision 60 sauna_dispatch_west sauna_release_west

# More than a day ahead the amount is the same as for the customer.
facility_case 57 46
assert_result "$login" "$decide" "$agreed"
assert_result sauna_admin "SELECT count(*) FROM public.reservation_cancellations WHERE $for_booking AND decided_by='$staff_id'" 1
facility_case 47 46
assert_result "$login" "$decide" "$agreed"
read_dispatch sauna_dispatch_east "sha256(convert_to('facility-47','UTF8'))"
assert_result sauna_dispatch_east "SELECT cancellation_refund.stop($stop_args,'dispute')" t

# Only one side can cancel, in either order.
facility_case 50
race "$login" "${kept/$request/$(person 97)}" 'JPY|1000|0' "$login" "$decide" ''
assert_result sauna_admin "SELECT refund_minor,decided_by IS NULL FROM public.reservation_cancellations WHERE $for_booking" '0|t'
assert_result "$login" "$look" 'accepted|JPY|1000|0|f|'
assert_result "$login" "$decided" ''
facility_case 51
other_kept=${kept/$request/$(person 98)}
race "$login" "$decide" "$agreed" "$login" "$other_kept" ''
assert_result sauna_admin "SELECT refund_minor,decided_by IS NOT NULL FROM public.reservation_cancellations WHERE $for_booking" '1000|t'
facility_case 59
first_decision=$decide
acting 46
race "$login" "$first_decision" "$agreed" "$login" "${decide/$request/$(person 96)}" ''
assert_result sauna_admin "SELECT decided_by='$(person 45)' FROM public.reservation_cancellations WHERE $for_booking" t
# A request ID belongs to one booking, whoever uses it.
facility_case 52
first_decision=$decide
first_request=$request
facility_case 53
race "$login" "$first_decision" "$agreed" "$login" "${kept/$request/$first_request}" ''
assert_result sauna_admin "$saved" 0

# Losing the session, the key, the role or the login while waiting.
facility_case 54
for change in \
    "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE token_hash=$staff_proof|UPDATE public.auth_sessions SET revoked_at=NULL WHERE token_hash=$staff_proof" \
    "UPDATE public.passkey_credentials SET revoked_at=clock_timestamp() WHERE user_id='$staff_id'|UPDATE public.passkey_credentials SET revoked_at=NULL WHERE user_id='$staff_id'" \
    "UPDATE public.facility_memberships SET role='staff' WHERE user_id='$staff_id'|UPDATE public.facility_memberships SET role='manager' WHERE user_id='$staff_id'" \
    "UPDATE public.facility_memberships SET status='revoked' WHERE user_id='$staff_id'|UPDATE public.facility_memberships SET status='active' WHERE user_id='$staff_id'"; do
    race sauna_admin "${change%%|*}" '' "$login" "$decide" ''
    query sauna_admin -c "${change#*|}"
    assert_result sauna_admin "$saved" 0
done
race sauna_admin "$disable" '' "$login" "$decide" cancellation_revoked
query sauna_admin -c "$enable"
assert_result sauna_admin "$saved" 0
# While the decision waits for the booking, the membership stays free to revoke.
proof=$staff_proof
query sauna_admin -c "UPDATE public.auth_sessions SET expires_at=clock_timestamp()+interval '3 seconds' WHERE token_hash=$staff_proof"
race sauna_admin "SELECT 1 FROM public.facilities WHERE id='$site' FOR UPDATE" 1 "$login" "$decide" '' rollback cancellation_expiry
extend_session="UPDATE public.auth_sessions SET expires_at=clock_timestamp()+interval '1 hour' WHERE token_hash=$staff_proof"
query sauna_admin -c "$extend_session"
assert_result sauna_admin "$saved" 0
membership_key="SELECT 1 FROM public.facility_memberships WHERE facility_id='$site' AND user_id='$staff_id'"
race sauna_admin "SELECT 1 FROM public.facilities WHERE id='$site' FOR UPDATE" 1 \
    "$login" "BEGIN; $decide; ROLLBACK" "$agreed" rollback staff_order
assert_result sauna_admin "$saved" 0
# The session ends while the insert waits for another use of the request ID.
: "${other_insert:?Missing conflicting insert}"
query sauna_admin -c "UPDATE public.auth_sessions SET expires_at=clock_timestamp()+interval '3 seconds' WHERE token_hash=$staff_proof"
race sauna_admin "${other_insert/02000003-0000-4000-8000-000000000023/$request}" '' "$login" "$decide" '' rollback cancellation_expiry
query sauna_admin -c "$extend_session"
assert_result sauna_admin "$saved" 0
assert_result sauna_admin "SELECT count(*) FROM public.cancellation_claim_snapshots WHERE $for_booking" 0
# The preview takes no locks. Hold a table that it reads late, and end the
# access before the preview can continue.
facility_case 54
for relation in reservation_cancellations inventory_blocks; do
    race sauna_admin "LOCK TABLE public.$relation IN ACCESS EXCLUSIVE MODE;
        UPDATE public.facility_memberships SET status='revoked' WHERE user_id='$staff_id'" '' "$login" "$look" ''
    query sauna_admin -c "UPDATE public.facility_memberships SET status='active' WHERE user_id='$staff_id'"
    assert_result "$login" "$look" "$offered"
done
facility_case 49
race sauna_admin "LOCK TABLE public.reservation_cancellations IN ACCESS EXCLUSIVE MODE;
    UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE token_hash=$staff_proof" '' "$login" "$look" ''
query sauna_admin -c "UPDATE public.auth_sessions SET revoked_at=NULL WHERE token_hash=$staff_proof"
assert_result "$login" "$look" 'accepted|JPY|1000|1000|t|'
facility_case 54
# The visit begins while the decision waits.
query sauna_admin -c "$(move_cancel_visit 48)" >/dev/null
assert_result "$login" "$look" "$offered"
race sauna_admin "$(move_cancel_visit -96)" 1 "$login" "$decide" ''
assert_result sauna_admin "$saved" 0
assert_result "$login" "$look" 'started|JPY|1000|||'
query sauna_admin -c "$(move_cancel_visit 48)" >/dev/null
assert_result "$login" "$decide" "$agreed"

# Nobody decides about their own booking, but another manager may.
facility_case 45
assert_result "$login" "$look" 'own_booking|JPY|1000|||'
assert_result "$login" "$decide" ''
acting 46
assert_result "$login" "$decide" "$agreed"
# The payment service reports that this refund failed. The seats stay held.
digest="sha256(convert_to('facility-45','UTF8'))"
read_dispatch sauna_dispatch_east "$digest"
observation_args="$stop_args,$digest,'JPY',1000"
assert_result sauna_dispatch_east "$authorize" t
assert_result sauna_dispatch_east "$(observation re_facility_45 failed)" stopped
assert_result sauna_admin "$live" 2

# A visit that began, a missing or undecided rule, no confirmation and a contradiction.
for entry in 7:started 3:needs_review 4:needs_review 8:needs_review 10:needs_review 11:needs_review 24:needs_review 28:needs_review; do
    facility_case "${entry%%:*}"
    assert_result "$login" "$look" "${entry#*:}|JPY|1000|||"
    assert_result "$login" "$decide" ''
    assert_result sauna_admin "$saved" 0
done
facility_case 55
race sauna_admin "$(cancel_stop dispute_observed)" '' "$login" "$decide" ''
assert_result "$login" "$look" 'needs_review|JPY|1000|||'
assert_result sauna_admin "$saved" 0

# Stops cover the seats only together, and only while they are in force.
facility_case 56
block() {
    query sauna_admin -c "INSERT INTO public.inventory_blocks(facility_id,resource_id,starts_at,ends_at)
        SELECT '$site',$1,min(starts_at)$2,max(ends_at)$3 FROM public.reservation_items WHERE reservation_id='$booking'"
}
block NULL '' "-interval '1 hour'"
assert_result "$login" "$look" 'available|JPY|1000|1000||1'
block '(SELECT resource_id FROM public.inventory_claims c JOIN public.inventory_hold_claims h ON h.claim_id=c.id
    JOIN public.reservation_holds l USING (hold_id) WHERE l.reservation_id='"'$booking'"' LIMIT 1)' "+interval '30 minutes'" ''
assert_result "$login" "$look" 'available|JPY|1000|1000||0'
query sauna_admin -c "UPDATE public.inventory_blocks SET released_at=clock_timestamp() WHERE facility_id='$site' AND resource_id IS NULL"
assert_result "$login" "$look" 'available|JPY|1000|1000||1'
query sauna_admin -c "DELETE FROM public.inventory_blocks WHERE facility_id='$site'"

# Money that was taken is never reported as an unpaid booking.
facility_case 58
query sauna_admin -c "DELETE FROM public.checkout_confirmation_history WHERE reservation_id='$booking';
    UPDATE public.reservations SET status='pending_payment' WHERE id='$booking'"
assert_result "$login" "$look" 'needs_review|JPY|1000|||'
query sauna_admin -c "DELETE FROM public.checkout_event_receipts WHERE reservation_id='$booking';
    UPDATE public.reservation_holds SET payment_status='not_started' WHERE reservation_id='$booking'"
assert_result "$login" "$look" 'needs_review|JPY|1000|||'
query sauna_admin -c "UPDATE public.checkout_attempts SET state='payment_unresolved',paid_at=NULL WHERE reservation_id='$booking'"
assert_result "$login" "$look" 'needs_review|JPY|1000|||'
query sauna_admin -c "UPDATE public.checkout_attempts SET state='open',payment_id=NULL WHERE reservation_id='$booking';
    INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
        VALUES ('evt_facility_late','$site','$booking','cs_test_accepted_58','checkout.session.completed',true,'pi_facility_late')"
assert_result "$login" "$look" 'needs_review|JPY|1000|||'
query sauna_admin -c "DELETE FROM public.checkout_event_receipts WHERE reservation_id='$booking'"
assert_result "$login" "$look" 'unpaid|JPY|1000|||'
assert_result "$login" "$decide" ''
query sauna_admin -c "UPDATE public.checkout_attempts SET state='expired' WHERE reservation_id='$booking';
    UPDATE public.reservations SET status='expired' WHERE id='$booking'"
assert_result "$login" "$look" 'inactive|JPY|1000|||'
assert_result "$login" "$decide" ''
assert_result sauna_admin "$saved" 0

# What staff can follow after the decision. Neither a time nor another payment problem may look like progress.
for entry in '45|failed|failed|f|t' '47|pending|dispute|f|t' '49|succeeded|-|t|t' '50|not_required|-|f|f' '57|pending|-|f|t' '60|succeeded|-|t|t'; do
    facility_case "${entry%%|*}" "$([[ ${entry%%|*} == 60 ]] && echo 48 || echo 47)"
    if [[ ${entry%%|*} == 47 || ${entry%%|*} == 60 ]]; then acting "$([[ ${entry%%|*} == 60 ]] && echo 48 || echo 45)"; fi
    assert_result "$login" "$shown" "${entry#*|}"
    assert_result "$login" "SELECT count(*) FROM $unsettled WHERE booking_id='$booking'" "$([[ $entry == *'|-|'* ]] && echo 0 || echo 1)"
done
facility_case 57
assert_result sauna_admin "SELECT count(*)>7 FROM public.reservation_cancellations WHERE facility_id='$site'" t
# Exactly the cancellations of this facility.
listed_bookings=$(query "$login" -c "SELECT booking_id FROM $everything ORDER BY booking_id")
assert_result sauna_admin "SELECT paid_at FROM public.checkout_attempts WHERE $for_booking" "$(query "$login" -c "SELECT paid_at FROM $everything WHERE booking_id='$booking'")"
[[ -n $listed_bookings ]]
assert_result sauna_admin "SELECT reservation_id FROM public.reservation_cancellations WHERE facility_id='$site' ORDER BY reservation_id" "$listed_bookings"
assert_result "$login" "SELECT count(*)=(SELECT count(*) FROM $everything WHERE attention IS NOT NULL) FROM $unsettled" t
# More than a day without a result needs a person, whatever the reason.
query sauna_admin -c "UPDATE public.reservation_cancellations SET accepted_at=accepted_at-interval '24 hours' WHERE $for_booking"
assert_result "$login" "$shown" 'pending|delayed|f|t'
query sauna_admin -c "UPDATE public.reservation_cancellations SET accepted_at=accepted_at+interval '24 hours' WHERE $for_booking"
facility_case 49
query sauna_admin -c "$(cancel_stop dispute_observed)"
assert_result "$login" "$shown" 'succeeded|dispute|t|t'
# The history suite continues with these bookings.
query sauna_admin -c "DELETE FROM public.checkout_confirmation_history WHERE $for_booking AND kind='dispute_observed'"
facility_case 59
query sauna_admin -c "$(cancel_stop refund_observed)"
assert_result "$login" "$shown" 'pending|needs_review|f|t'

for actor in sauna_app sauna_checkout_east sauna_dispatch_east sauna_release_east; do expect_denial "$actor" "$shown"; done
expect_cancel_scope_denial sauna_cancel_west "$shown"
expect_cancel_scope_denial sauna_cancel_unused "$shown"
expect_cancel_scope_denial sauna_cancel_east "BEGIN ISOLATION LEVEL REPEATABLE READ; $shown"
for page in "false,NULL,NULL,0" "false,NULL,NULL,52" "false,NULL,NULL,NULL" "NULL,NULL,NULL,1" "false,now(),NULL,1" "false,NULL,'$booking',1"; do
    expect_denial sauna_cancel_east "SELECT * FROM customer_cancellation.facility_refunds('$site','$staff_id',$staff_proof,$page)" 22023
done
for proof_sql in "sha256(convert_to('customer-45','UTF8'))" "sha256(convert_to('staff-46','UTF8'))" "decode('00','hex')" NULL; do
    expect_denial sauna_cancel_east "${shown/$staff_proof/$proof_sql}" P0002
done
for outsider in 48 50; do acting "$outsider"; expect_denial sauna_cancel_east "$shown" P0002; done
acting 45
# Rows that were already read must not leave after the access ended.
race sauna_admin "LOCK TABLE public.cancellation_refund_stops IN ACCESS EXCLUSIVE MODE;
    UPDATE public.facility_memberships SET status='revoked' WHERE user_id='$staff_id'" '' "$login" "$shown" refunds_revoked
query sauna_admin -c "UPDATE public.facility_memberships SET status='active' WHERE user_id='$staff_id'"
assert_result "$login" "$shown" 'pending|needs_review|f|t'
query sauna_admin -c "DELETE FROM public.checkout_confirmation_history WHERE $for_booking AND kind='refund_observed'"

printf 'Facility cancellation verified: roles, full refunds, own bookings, races, stops and release\n'
