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

# What an owner or manager records about a refund that they handled by hand.
resolve() {
    printf "SELECT revision FROM customer_cancellation.facility_resolve_refund('%s','%s','%s',%s,%s)" \
        "$site" "$booking" "$staff_id" "$staff_proof" "$1"
}
recorded="SELECT string_agg(number||outcome,',' ORDER BY number) FROM public.cancellation_refund_resolutions WHERE facility_id='$cancel_east'"
handled() {
    assert_result "$login" "SELECT problems,revision,coalesce(outcome,'-'),covered FROM $everything WHERE booking_id='$booking'" "$1"
    assert_result "$login" "SELECT count(*) FROM $unsettled WHERE booking_id='$booking'" "$2"
}
facility_case 57
assert_result "$login" "$(resolve "0,ARRAY[]::text[],'not_needed'")" ''
facility_case 45 47
handled '{failed}|0|-|f' 1
for person_number in 47 48 50; do
    acting "$person_number"
    assert_result "$login" "$(resolve "0,ARRAY['failed'],'refunded_in_stripe'")" ''
done
acting 46
for attempt in "1,ARRAY['failed'],'not_needed'" "0,ARRAY['dispute'],'not_needed'" "0,ARRAY['failed','dispute'],'not_needed'" \
    "0,ARRAY['failed','failed'],'not_needed'" "0,ARRAY[]::text[],'not_needed'" "0,ARRAY['failed'],'reopened'" "0,ARRAY['failed'],'refunded'" \
    "NULL,ARRAY['failed'],'not_needed'" "0,NULL,'not_needed'" "0,ARRAY['failed'],NULL" "-1,ARRAY['failed'],'not_needed'"; do
    assert_result "$login" "$(resolve "$attempt")" ''
done
unknown=$(resolve "0,ARRAY['failed'],'not_needed'")
assert_result "$login" "${unknown/$booking/00000000-0000-4000-8000-000000000000}" ''
assert_result "$login" "${unknown/$staff_proof/sha256(convert_to(\'customer-46\',\'UTF8\'))}" ''
for actor in sauna_app sauna_checkout_east sauna_dispatch_east sauna_release_east; do expect_denial "$actor" "$unknown"; done
for actor in sauna_cancel_west sauna_cancel_unused; do expect_cancel_scope_denial "$actor" "$unknown"; done
expect_cancel_scope_denial sauna_cancel_east "BEGIN ISOLATION LEVEL REPEATABLE READ; $unknown"
assert_result sauna_admin "SELECT count(*) FROM pg_roles WHERE rolname LIKE 'sauna_%' AND rolname NOT IN ('sauna_admin','sauna_cancellation_owner','sauna_dispatch_owner')
    AND (has_table_privilege(oid,'public.cancellation_refund_resolutions','SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
      OR has_any_column_privilege(oid,'public.cancellation_refund_resolutions','SELECT,INSERT,UPDATE,REFERENCES'))" 0
assert_result sauna_admin "$recorded" ''
# Losing the role while waiting, then two people who saw the same state.
race sauna_admin "UPDATE public.facility_memberships SET role='staff' WHERE user_id='$staff_id'" '' "$login" "$unknown" ''
query sauna_admin -c "UPDATE public.facility_memberships SET role='owner' WHERE user_id='$staff_id'"
first_resolution=$(resolve "0,ARRAY['failed'],'refunded_in_stripe'")
acting 45
race "$login" "$first_resolution" 1 "$login" "BEGIN; $(resolve "0,ARRAY['failed'],'refunded_otherwise'"); ROLLBACK" 1 rollback
assert_result sauna_admin "$recorded" ''
race "$login" "$first_resolution" 1 "$login" "$(resolve "0,ARRAY['failed'],'refunded_otherwise'")" ''
assert_result sauna_admin "$recorded" '1refunded_in_stripe'
assert_result sauna_admin "SELECT recorded_by='$(person 46)' AND problems='{failed}' FROM public.cancellation_refund_resolutions" t
handled '{failed}|1|refunded_in_stripe|t' 0
# The headline stays the same, but the person did not know about the dispute.
query sauna_admin -c "$(cancel_stop dispute_observed)"
assert_result "$login" "$shown" 'failed|failed|f|t'
handled '{dispute,failed}|1|refunded_in_stripe|f' 1
assert_result "$login" "$(resolve "1,ARRAY['failed'],'not_needed'")" ''
assert_result "$login" "$(resolve "1,ARRAY['failed','dispute'],'not_needed'")" 2
handled '{dispute,failed}|2|not_needed|t' 0
assert_result "$login" "$(resolve "2,ARRAY['failed','dispute'],'reopened'")" 3
handled '{dispute,failed}|3|reopened|f' 1
assert_result "$login" "$(resolve "3,ARRAY['failed','dispute'],'reopened'")" ''
assert_result "$login" "$(resolve "3,ARRAY['dispute','failed'],'refunded_otherwise'")" 4
# A statement changes neither the refund nor the seats.
assert_result sauna_admin "$live" 2
assert_result sauna_admin "$results" 0
assert_result sauna_admin "$releases" 0
assert_result sauna_admin "$stops" 1
query sauna_admin -c "DELETE FROM public.checkout_confirmation_history WHERE $for_booking AND kind='dispute_observed'"
handled '{failed}|4|refunded_otherwise|t' 0
for row in "4,'not_needed','{failed}'" "1001,'not_needed','{failed}'" "0,'not_needed','{failed}'" "5,'done','{failed}'" \
    "5,'not_needed','{failed,NULL}'" "5,'not_needed','{other}'" "5,'not_needed','{{failed},{dispute}}'"; do
    if query sauna_admin -c "INSERT INTO public.cancellation_refund_resolutions(facility_id,reservation_id,number,outcome,problems,recorded_by,recorded_at)
        SELECT '$site','$booking',v.*,'$staff_id',clock_timestamp() FROM (VALUES ($row::text[])) AS v" 2> "$run_dir/resolution-error.log"; then exit 1; fi
    grep -Eq 'ERROR:  (23505|23514):' "$run_dir/resolution-error.log"
done
# A second payment, and no problem left after an earlier record.
facility_case 59
query sauna_admin -c "INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
    VALUES ('evt_second_payment','$site','$booking','cs_test_accepted_59','checkout.session.completed',true,'pi_second_payment')"
handled '{other_payment}|0|-|f' 1
assert_result "$login" "$(resolve "0,ARRAY['other_payment'],'not_needed'")" 1
query sauna_admin -c "DELETE FROM public.checkout_event_receipts WHERE event_id='evt_second_payment'"
handled '{}|1|not_needed|t' 0
# The record still blocks the automatic refund, so it must be possible to take it back.
assert_result "$login" "$(resolve "1,ARRAY[]::text[],'not_needed'")" ''
assert_result "$login" "$(resolve "1,ARRAY[]::text[],'reopened'")" 2

# A record and the permit for the automatic refund exclude each other.
facility_case 51
waiting="SELECT count(*) FROM cancellation_refund.pending('$site',NULL,100) WHERE reservation_id='$booking'"
handled '{}|0|-|f' 0
query sauna_admin -c "UPDATE public.reservation_cancellations SET accepted_at=accepted_at-interval '24 hours' WHERE $for_booking"
handled '{delayed}|0|-|f' 1
read_dispatch sauna_dispatch_east "sha256(convert_to('facility-51','UTF8'))"
by_hand=$(resolve "0,ARRAY['delayed'],'refunded_otherwise'")
race "$login" "$by_hand" 1 sauna_dispatch_east "BEGIN; $authorize; ROLLBACK" t rollback
assert_result sauna_dispatch_east "$waiting" 1
race "$login" "$by_hand" 1 sauna_dispatch_east "$authorize" f
assert_result sauna_admin "$sent" 0
assert_result sauna_admin "$evidence" 0
assert_result sauna_dispatch_east "$state_sql" 'f|t'
assert_result sauna_dispatch_east "$waiting" 0
assert_result sauna_admin "$stops" 0
handled '{delayed}|1|refunded_otherwise|t' 0
assert_result "$login" "$(resolve "1,ARRAY['delayed'],'reopened'")" 2
assert_result sauna_dispatch_east "$waiting" 1
assert_result sauna_dispatch_east "$state_sql" 'f|f'
race sauna_dispatch_east "$authorize" t "$login" "$(resolve "2,ARRAY['delayed'],'refunded_otherwise'")" ''
# The refund that was just sent can still arrive, so nobody can record yet.
handled '{}|2|reopened|f' 0
assert_result sauna_admin "$sent" 1
# If a person paid as well, the success must not hide it.
query sauna_admin -c "INSERT INTO public.cancellation_refund_resolutions(facility_id,reservation_id,number,outcome,problems,recorded_by,recorded_at)
    VALUES ('$site','$booking',3,'refunded_otherwise','{delayed}','$staff_id',clock_timestamp())"
handled '{}|3|refunded_otherwise|t' 0
assert_result sauna_dispatch_east "$waiting" 1
observation_args="$stop_args,sha256(convert_to('facility-51','UTF8')),'JPY',1000"
assert_result sauna_dispatch_east "$(observation re_facility_51 succeeded)" succeeded
assert_result "$login" "$shown" 'succeeded|needs_review|t|t'
handled '{duplicate}|3|refunded_otherwise|f' 1
assert_result "$login" "$(resolve "3,ARRAY['duplicate'],'not_needed'")" 4
handled '{duplicate}|4|not_needed|t' 0
assert_result "$login" "$(resolve "4,ARRAY['duplicate'],'reopened'")" 5
handled '{duplicate}|5|reopened|f' 1

# Somebody paid by hand and recorded it only after the automatic refund had arrived.
facility_case 49
handled '{}|0|-|f' 0
for decision_name in refunded_in_stripe not_needed reopened; do
    assert_result "$login" "$(resolve "0,ARRAY[]::text[],'$decision_name'")" ''
done
assert_result "$login" "$(resolve "0,ARRAY[]::text[],'refunded_otherwise'")" 1
handled '{duplicate}|1|refunded_otherwise|f' 1
assert_result "$login" "$(resolve "1,ARRAY['duplicate'],'refunded_otherwise'")" 2
handled '{duplicate}|2|refunded_otherwise|t' 0

# The lookup later finds the refund that somebody made in Stripe and recorded.
facility_case 52
query sauna_admin -c "UPDATE public.reservation_cancellations SET accepted_at=accepted_at-interval '24 hours' WHERE $for_booking"
assert_result "$login" "$(resolve "0,ARRAY['delayed'],'refunded_in_stripe'")" 1
query sauna_admin -c "$(cancel_stop refund_observed)"
handled '{other_refund}|1|refunded_in_stripe|t' 0
query sauna_admin -c "$(cancel_stop dispute_observed)"
handled '{dispute,other_refund}|1|refunded_in_stripe|f' 1

# Giving up the seats is a separate decision, and only the release login acts on it.
give_up() {
    printf "SELECT decided_at IS NOT NULL FROM customer_cancellation.facility_release_seats('%s','%s','%s',%s,%s)" \
        "$site" "$booking" "$staff_id" "$staff_proof" "$1"
}
seats() { assert_result "$login" "SELECT seats FROM $everything WHERE booking_id='$booking'" "$1"; }
decisions="SELECT count(*) FROM public.cancellation_release_decisions"
facility_case 60 48
seats released
facility_case 45 47
seats held
assert_result "$login" "$(give_up 4)" ''
for outsider in 48 50; do acting "$outsider"; assert_result "$login" "$(give_up 4)" ''; done
acting 46
for revision in 3 5 0 NULL; do assert_result "$login" "$(give_up "$revision")" ''; done
query sauna_admin -c "$(cancel_stop refund_observed)"
assert_result "$login" "$(give_up 4)" ''
query sauna_admin -c "DELETE FROM public.checkout_confirmation_history WHERE $for_booking AND kind='refund_observed'"
assert_result "$login" "$(resolve "4,ARRAY['failed'],'reopened'")" 5
assert_result "$login" "$(give_up 5)" ''
assert_result "$login" "$(resolve "5,ARRAY['failed'],'refunded_otherwise'")" 6
decide_seats=$(give_up 6)
for actor in sauna_app sauna_checkout_east sauna_dispatch_east sauna_release_east; do expect_denial "$actor" "$decide_seats"; done
for actor in sauna_cancel_west sauna_cancel_unused; do expect_cancel_scope_denial "$actor" "$decide_seats"; done
race sauna_admin "UPDATE public.facility_memberships SET role='staff' WHERE user_id='$staff_id'" '' "$login" "$decide_seats" ''
query sauna_admin -c "UPDATE public.facility_memberships SET role='owner' WHERE user_id='$staff_id'"
assert_result sauna_admin "$decisions" 0
by_decision="SELECT resolved_at<=released_at FROM cancellation_release.complete_by_decision($release_args)"
by_decision_again="SELECT resolved_at,released_at FROM cancellation_release.decided_outcome($release_args)"
assert_result sauna_release_east "$by_decision" ''
first_decision=$decide_seats
acting 45
race "$login" "$first_decision" t "$login" "$(give_up 6)" ''
assert_result sauna_admin "SELECT decided_by='$(person 46)' AND resolution=6 FROM public.cancellation_release_decisions" t
seats releasing
assert_result sauna_admin "$live" 2
for actor in sauna_app sauna_cancel_east sauna_dispatch_east; do
    expect_denial "$actor" "$by_decision"
    expect_denial "$actor" "$by_decision_again"
done
assert_release_denied sauna_release_west "$by_decision"
assert_result sauna_release_east "$listed" decision
race sauna_release_east "$by_decision" t sauna_release_east "$by_decision" t rollback
seats released
assert_result sauna_admin "$live" 0
assert_result sauna_release_east "$listed" ''
freed=$(query sauna_release_east -c "$by_decision_again")
[[ -n $freed ]]
# Somebody else has the seats now. Nothing may touch them again.
resale=$(query sauna_admin -c "INSERT INTO public.inventory_claims
    SELECT facility_id,gen_random_uuid(),product_id,product_kind,resource_id,resource_capacity,
           starts_at,ends_at,seat_slots,clock_timestamp(),NULL FROM public.inventory_claims WHERE facility_id='$site'
           AND id=(SELECT claim_id FROM public.cancellation_claim_snapshots WHERE $for_booking AND position=0) RETURNING id")
assert_result sauna_release_east "$by_decision" t
assert_result sauna_release_east "$by_decision_again" "$freed"
assert_result sauna_release_east "SELECT * FROM cancellation_release.complete_after_refund($release_args)" ''
assert_result sauna_admin "SELECT released_at IS NULL FROM public.inventory_claims WHERE facility_id='$site' AND id='$resale'" t
query sauna_admin -c "DELETE FROM public.inventory_claims WHERE facility_id='$site' AND id='$resale'"
seats released
assert_result "$login" "$(give_up 6)" ''
assert_result sauna_admin "$results" 0
assert_result sauna_admin "$releases" 0

# Taking back the record afterwards must not restart the automatic refund.
facility_case 59
waiting="SELECT count(*) FROM cancellation_refund.pending('$site',NULL,100) WHERE reservation_id='$booking'"
query sauna_admin -c "UPDATE public.reservation_cancellations SET accepted_at=accepted_at-interval '24 hours' WHERE $for_booking"
assert_result "$login" "$(resolve "2,ARRAY['delayed'],'refunded_in_stripe'")" 3
# The allocation changed since the acceptance, which alone would have stopped the automatic release.
query sauna_admin -c "UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE facility_id='$site'
    AND id=(SELECT claim_id FROM public.cancellation_claim_snapshots WHERE $for_booking AND position=0)"
seats held
assert_result "$login" "$(give_up 3)" t
assert_result "$login" "$(resolve "3,ARRAY['delayed'],'reopened'")" 4
assert_result sauna_dispatch_east "$waiting" 0
assert_result sauna_dispatch_east "SELECT count(*) FROM cancellation_refund.prepare($release_args)" 0
by_decision="SELECT resolved_at<=released_at FROM cancellation_release.complete_by_decision($release_args)"
assert_result sauna_release_east "$by_decision" t
seats released
# A refund that was sent before the seats were given up can still succeed. That must not stay unnoticed.
facility_case 54
query sauna_admin -c "UPDATE public.reservation_cancellations SET accepted_at=accepted_at-interval '24 hours' WHERE $for_booking"
read_dispatch sauna_dispatch_east "sha256(convert_to('facility-54','UTF8'))"
assert_result sauna_dispatch_east "$authorize" t
assert_result "$login" "$(give_up 0)" ''
query sauna_admin -c "INSERT INTO public.cancellation_refund_resolutions(facility_id,reservation_id,number,outcome,problems,recorded_by,recorded_at)
    VALUES ('$site','$booking',1,'refunded_otherwise','{delayed}','$staff_id',clock_timestamp())"
assert_result "$login" "$(give_up 1)" t
assert_result sauna_dispatch_east "$state_sql" 't|f'
assert_result sauna_release_east "SELECT count(*) FROM cancellation_release.complete_by_decision($release_args)" 1
seats released
assert_result sauna_dispatch_east "$state_sql" 't|f'
handled '{}|1|refunded_otherwise|t' 0
observation_args="$stop_args,sha256(convert_to('facility-54','UTF8')),'JPY',1000"
assert_result sauna_dispatch_east "$(observation re_facility_54 succeeded)" succeeded
assert_result sauna_admin "$stops" 0
handled '{duplicate}|1|refunded_otherwise|f' 1
assert_result sauna_release_east "$listed" ''
# The automatic refund can still fail after that. Then it was not paid twice, but the failure is news.
assert_result sauna_dispatch_east "$(observation re_facility_54 failed)" stopped
handled '{failed}|1|refunded_otherwise|f' 1

# Seats that a changed allocation kept although the refund was settled.
facility_case 50
assert_result "$login" "$(give_up 0)" t
assert_result sauna_admin "SELECT resolution IS NULL FROM public.cancellation_release_decisions WHERE $for_booking" t
assert_result sauna_release_east "$listed" decision
assert_result sauna_release_east "SELECT count(*) FROM cancellation_release.complete_by_decision(${release_args/$request/$(person 97)})" 1
seats released
for table in cancellation_release_decisions cancellation_decided_releases; do
    assert_result sauna_admin "SELECT count(*) FROM pg_roles WHERE rolname LIKE 'sauna_%'
        AND rolname NOT IN ('sauna_admin','sauna_cancellation_owner','sauna_release_owner','sauna_dispatch_owner')
        AND (has_table_privilege(oid,'public.$table','SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
          OR has_any_column_privilege(oid,'public.$table','SELECT,INSERT,UPDATE,REFERENCES'))" 0
done

# What the customer reads. A statement never looks like a confirmed refund.
told() {
    assert_result "$login" "SELECT refund_state,needs_review,coalesce(refund_handling,'-') FROM customer_cancellation.reservations(
        '$site','$customer',sha256(convert_to('customer-$1','UTF8')),'$booking',NULL,1) LIMIT 1" "$2"
}
facility_case 45
told 45 'failed|t|facility_refund'
facility_case 47
told 47 'pending|t|-'
assert_result "$login" "$(resolve "0,ARRAY['dispute'],'not_needed'")" 1
told 47 'pending|t|facility_checked'
query sauna_admin -c "$(cancel_stop refund_observed)"
told 47 'pending|t|-'
query sauna_admin -c "DELETE FROM public.checkout_confirmation_history WHERE $for_booking AND kind='refund_observed'"
assert_result "$login" "$(resolve "1,ARRAY['dispute'],'reopened'")" 2
told 47 'pending|t|-'
facility_case 49
told 49 'succeeded|f|-'
# A refund that failed after its recorded success.
facility_case 54
told 54 'failed|t|-'
facility_case 50
told 50 'not_required|f|-'

printf 'Facility cancellation verified: roles, full refunds, own bookings, races, stops and release\n'
