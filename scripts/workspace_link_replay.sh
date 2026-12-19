#!/usr/bin/env bash
# Sourced only after the disposable assertion roles and synthetic accounts exist.
: "${database:?Missing replay database}" "${run_dir:?Missing replay directory}"
: "${user_a:?}" "${user_b:?}" "${id_a:?}" "${id_b:?}" "${id_c:?}"
[[ $database == sauna_atlas_replay && $run_dir =~ ^/tmp/sauna-migration-run\.[A-Za-z0-9]+$ ]]
assert_result sauna_admin "SELECT current_database()='sauna_atlas_replay' AND inet_client_addr() IS NULL
    AND current_setting('listen_addresses')=''" t

link_reject() {
    expect_denial "$1" "$2" "$3"
    grep -Fq "constraint \"$4\"" "$run_dir/confirmation-error.log"
}

check_link_winner() {
    local actor="$1" stage="$2" event="$3" insert="$4" first="$5" second="$6" outcome="$7"
    local saved="$5" retry='' sql
    sql="ON CONFLICT (intent_id) DO NOTHING RETURNING intent_id='$link_id'"
    if [[ $outcome == rollback ]]; then saved="$second"; retry=t; fi
    race "$actor" "$insert $first $sql" t "$actor" "$insert $second $sql" "$retry" "$outcome"
    assert_result sauna_admin "SELECT count(*)=1 AND bool_and($event=$saved)
        FROM public.workspace_link_$stage WHERE intent_id='$link_id'" t
}

link_session="decode(repeat('73',32),'hex')"
link_site="http://localhost:5174"
start_time="timestamptz '2026-12-19 12:00:00+00'"
end_time="($start_time + interval '5 minutes')"
query sauna_app -c "INSERT INTO public.auth_sessions (token_hash,user_id,credential_id,origin,created_at,expires_at)
    VALUES ($link_session,'$user_a',$id_a,'$link_site',$start_time,$end_time)"
link_effects="SELECT (SELECT count(*) FROM public.auth_sessions WHERE user_id IN ('$user_a','$user_b'))=1
    AND (SELECT count(*) FROM public.auth_sessions WHERE token_hash=$link_session AND user_id='$user_a'
        AND credential_id=$id_a AND origin='$link_site' AND revoked_at IS NULL)=1
    AND NOT EXISTS (SELECT FROM public.facility_memberships WHERE user_id IN ('$user_a','$user_b'))
    AND NOT EXISTS (SELECT FROM public.workspace_employment_rechecks WHERE user_id IN ('$user_a','$user_b'))"
assert_result sauna_admin "$link_effects" t

for actor in sauna_app sauna_assertion; do
    for table in intents consumptions authorizations handoffs; do
        expect_denial "$actor" "DELETE FROM public.workspace_link_$table"
        expect_denial "$actor" "UPDATE public.workspace_link_$table SET intent_id=gen_random_uuid()"
        expect_denial "$actor" "BEGIN; TRUNCATE public.workspace_link_$table CASCADE; ROLLBACK"
    done
done

link_id='23000000-0000-4000-8000-000000000010'
link_nonce="decode(repeat('75',32),'hex')"
link_issue="INSERT INTO public.workspace_link_intents VALUES
    ('$link_id','$user_a',$link_session,'localhost','$link_site',$link_nonce,$start_time,$end_time)"
link_consume="INSERT INTO public.workspace_link_consumptions VALUES
    ('$link_id','$user_a',$start_time,$end_time,$start_time)"
link_authorize="INSERT INTO public.workspace_link_authorizations VALUES
    ('$link_id','$user_a',$start_time,$end_time,$id_c,$start_time)"
link_handoff="INSERT INTO public.workspace_link_handoffs VALUES
    ('$link_id','$user_a',$start_time,$end_time,$start_time)"

link_reject sauna_app "$link_consume" 23503 workspace_link_consumption_intent_fk
expect_denial sauna_assertion "$link_issue"
expect_denial sauna_app "$link_issue RETURNING challenge"
assert_result sauna_app "$link_issue RETURNING intent_id='$link_id'" t
link_reject sauna_assertion "$link_authorize" 23503 workspace_link_authorization_consumption_fk
expect_denial sauna_assertion "$link_consume"
expect_denial sauna_app "$link_consume RETURNING consumed_at"
assert_result sauna_app "$link_consume RETURNING intent_id='$link_id'" t
link_reject sauna_app "$link_handoff" 23503 workspace_link_handoff_authorization_fk
expect_denial sauna_app "$link_authorize"
expect_denial sauna_assertion "$link_authorize RETURNING credential_id"
link_reject sauna_assertion "${link_authorize/$id_c/$id_b}" 23503 workspace_link_authorization_credential_fk
assert_result sauna_assertion "SELECT count(*) FROM public.workspace_link_intents i
    JOIN public.workspace_link_consumptions c USING (intent_id,user_id,created_at,expires_at)
    WHERE i.intent_id='$link_id' AND i.challenge=$link_nonce AND i.session_hash=$link_session
        AND i.rp_id='localhost' AND i.origin='$link_site' AND i.user_id='$user_a'" 1
assert_result sauna_assertion "$link_authorize RETURNING intent_id='$link_id'" t
expect_denial sauna_assertion "$link_handoff"
expect_denial sauna_app "$link_handoff RETURNING handed_off_at"
assert_result sauna_app "$link_handoff RETURNING intent_id='$link_id'" t
assert_result sauna_app "SELECT count(*) FROM public.workspace_link_intents i
    JOIN public.workspace_link_authorizations a USING (intent_id,user_id,expires_at)
    WHERE i.intent_id='$link_id' AND a.credential_id=$id_c AND a.authorized_at=$start_time" 1
link_reject sauna_app "INSERT INTO public.workspace_link_consumptions VALUES
    ('$link_id','$user_a',$start_time,$end_time,$start_time+interval '1 microsecond')" 23505 workspace_link_consumptions_pkey
link_reject sauna_assertion "INSERT INTO public.workspace_link_authorizations VALUES
    ('$link_id','$user_a',$start_time,$end_time,$id_c,$start_time+interval '1 microsecond')" 23505 workspace_link_authorizations_pkey
link_reject sauna_app "$link_handoff" 23505 workspace_link_handoffs_pkey

link_tick="interval '1 microsecond'"
for decision in commit rollback; do
    if [[ $decision == commit ]]; then
        link_id='23000000-0000-4000-8000-000000000011'
        link_nonce="decode(repeat('76',32),'hex')"
        offset=1
    else
        link_id='23000000-0000-4000-8000-000000000012'
        link_nonce="decode(repeat('77',32),'hex')"
        offset=2
    fi
    issued="($start_time + $offset * $link_tick)"
    spent="($start_time + ($offset + 2) * $link_tick)"
    authorized="($start_time + ($offset + 4) * $link_tick)"
    add_request="INSERT INTO public.workspace_link_intents
        (intent_id,user_id,session_hash,rp_id,origin,expires_at,challenge,created_at)
        SELECT '$link_id','$user_a',$link_session,'localhost','$link_site',$end_time,"
    if [[ $decision == commit ]]; then
        first_nonce=$link_nonce
        second_nonce="decode(repeat('78',32),'hex')"
    else
        first_nonce="decode(repeat('79',32),'hex')"
        second_nonce=$link_nonce
    fi
    conflict="ON CONFLICT (intent_id) DO NOTHING RETURNING intent_id='$link_id'"
    expect_retry=''
    if [[ $decision == rollback ]]; then expect_retry=t; fi
    race sauna_app "$add_request $first_nonce, $start_time+$link_tick $conflict" t \
        sauna_app "$add_request $second_nonce, $start_time+2*$link_tick $conflict" "$expect_retry" "$decision"
    assert_result sauna_admin "SELECT count(*)=1 AND bool_and(created_at=$issued AND challenge=$link_nonce)
        FROM public.workspace_link_intents WHERE intent_id='$link_id'" t
    link_reject sauna_app "$add_request decode(repeat('80',32),'hex'),$start_time" 23505 workspace_link_intents_pkey

    consume="INSERT INTO public.workspace_link_consumptions SELECT '$link_id','$user_a',$issued,$end_time,"
    approve="INSERT INTO public.workspace_link_authorizations SELECT '$link_id','$user_a',$spent,$end_time,$id_c,"
    deliver="INSERT INTO public.workspace_link_handoffs SELECT '$link_id','$user_a',$authorized,$end_time,"
    link_reject sauna_app "$consume $issued-$link_tick" 23514 workspace_link_consumption_time
    link_reject sauna_app "$consume $end_time" 23514 workspace_link_consumption_time
    link_reject sauna_app "INSERT INTO public.workspace_link_consumptions VALUES
        ('$link_id','$user_a',$start_time,$end_time,$spent)" 23503 workspace_link_consumption_intent_fk
    check_link_winner sauna_app consumptions consumed_at "$consume" \
        "$start_time+3*$link_tick" "$start_time+4*$link_tick" "$decision"

    link_reject sauna_assertion "$approve $spent-$link_tick" 23514 workspace_link_authorization_time
    link_reject sauna_assertion "$approve $end_time" 23514 workspace_link_authorization_time
    link_reject sauna_assertion "INSERT INTO public.workspace_link_authorizations VALUES
        ('$link_id','$user_b',$spent,$end_time,$id_b,$authorized)" 23503 workspace_link_authorization_consumption_fk
    link_reject sauna_assertion "INSERT INTO public.workspace_link_authorizations VALUES
        ('$link_id','$user_a',$spent,$end_time+$link_tick,$id_c,$authorized)" 23503 workspace_link_authorization_consumption_fk
    check_link_winner sauna_assertion authorizations authorized_at "$approve" \
        "$start_time+5*$link_tick" "$start_time+6*$link_tick" "$decision"

    link_reject sauna_app "$deliver $authorized-$link_tick" 23514 workspace_link_handoff_time
    link_reject sauna_app "$deliver $end_time" 23514 workspace_link_handoff_time
    link_reject sauna_app "INSERT INTO public.workspace_link_handoffs VALUES
        ('$link_id','$user_a',$authorized-$link_tick,$end_time,$authorized)" 23503 workspace_link_handoff_authorization_fk
    check_link_winner sauna_app handoffs handed_off_at "$deliver" \
        "$start_time+7*$link_tick" "$end_time-$link_tick" "$decision"
done

assert_result sauna_admin "$link_effects" t
printf 'Workspace link records verified: staff sessions, independent privileges, ordered events, contention and rollback\n'
