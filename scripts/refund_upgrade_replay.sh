#!/usr/bin/env bash
# The caller has already completed the empty-database replay. This
# separate cluster database simulates a site with paid reservations.
: "${database:?Missing upgrade database}" "${run_dir:?Missing replay directory}"
[[ $database == sauna_ci_refund_upgrade && $(id -un) == postgres ]]
[[ $(query postgres -c 'SHOW listen_addresses') == '' && $(query postgres -c 'SHOW data_directory') == "$run_dir/cluster" ]]
if query sauna_app -c 'SELECT 1' > "$run_dir/upgrade-app.log" 2>&1; then exit 1; fi
grep -Fq 'pg_hba.conf rejects connection' "$run_dir/upgrade-app.log"
assert_result sauna_admin "SELECT current_database()='$database' AND inet_client_addr() IS NULL
    AND current_user=session_user AND current_user='sauna_admin'
    AND NOT EXISTS (SELECT FROM information_schema.tables WHERE table_schema='public')" t

dir="$run_dir/db/migrations"
state="$(cat "$run_dir/db/upgrade/refund_binding_state.sql")"
assert_result sauna_admin "$state" 'f|f|f|0'
upgrade_url="postgres://sauna_admin@/$database?host=$run_dir/socket&sslmode=disable&search_path=public"
upgrade_apply() {
    "$run_dir/atlas" migrate apply --url "$upgrade_url" --dir "file://$dir" "$@" > "$run_dir/upgrade.log" 2>&1
}
migrations=("$dir"/*.sql)
before=0
for file in "${migrations[@]}"; do
    [[ $file != "$dir/20261219150504_refund_bindings.sql" ]] || break
    before=$((before+1))
done
[[ $before -gt 0 && $before -lt ${#migrations[@]} ]]
[[ ${migrations[before+1]} == "$dir/20261219150538_require_refund_bindings.sql" ]]
upgrade_apply "$before"
assert_result sauna_admin "$state" 't|t|f|0'
assert_result sauna_admin "SELECT count(*)=$before AND bool_and(applied=total)
    AND to_regclass('public.refund_bindings') IS NULL FROM public.atlas_schema_revisions" t
query sauna_admin -c "BEGIN; SET LOCAL sauna.disposable_refund_upgrade='on';
    $(cat "$run_dir/scripts/fixtures/refund_upgrade.sql")
    COMMIT;"
upgrade_apply 1
assert_result sauna_admin "$state" 't|t|t|0'
assert_result sauna_admin "SELECT max(version)='20261219150504' AND bool_and(applied=total)
    AND (SELECT count(*) FROM public.refund_bindings)=0 FROM public.atlas_schema_revisions" t

transfer="$run_dir/db/upgrade/transfer_refund_bindings.sql"
transfer_refunds() {
    query sauna_admin -c "SET sauna.refund_binding_target='$database'" -f "$transfer"
}
expect_transfer_error() {
    local message=$1
    shift
    if "$@" > "$run_dir/transfer-error.log" 2>&1; then exit 1; fi
    grep -Fq "P0200: $message" "$run_dir/transfer-error.log"
}
# Compare the old business rows and Atlas journal within PostgreSQL.
snapshot_upgrade_sources() {
    query sauna_admin -c "SELECT encode(sha256(convert_to(string_agg(record,',' ORDER BY record),'UTF8')),'hex') FROM (
        SELECT row_to_json(a)::text AS record FROM public.checkout_attempts a
        UNION ALL SELECT row_to_json(d)::text FROM public.cancellation_refund_results d
        UNION ALL SELECT row_to_json(r)::text FROM public.atlas_schema_revisions r WHERE r.version<='20261219150504'
    ) AS originals"
}
expect_transfer_error 'Unexpected refund transfer target' query sauna_admin -f "$transfer"
query sauna_admin -c "UPDATE public.checkout_attempts SET refund_id='re_legacy_cancel' WHERE payment_id='pi_upgrade_1'"
before_rejection=$(snapshot_upgrade_sources)
expect_transfer_error 'Inconsistent existing refund records' transfer_refunds
[[ $before_rejection == "$(snapshot_upgrade_sources)" ]]
assert_result sauna_admin "SELECT count(*) FROM public.refund_bindings" 0
assert_result sauna_admin "SELECT count(*) FROM public.checkout_attempts WHERE refund_id='re_legacy_cancel'" 1
query sauna_admin -c "UPDATE public.checkout_attempts SET refund_id='legacy_pending' WHERE payment_id='pi_upgrade_1'"
query sauna_admin -c "INSERT INTO public.refund_bindings
    SELECT 're_unrelated',a.facility_id,a.reservation_id,a.payment_id,a.paid_at,a.expires_at,NULL,s.request_id
    FROM public.checkout_attempts a JOIN public.cancellation_refund_starts s USING (facility_id,reservation_id)
    WHERE a.payment_id='pi_upgrade_8'"
before_rejection=$(snapshot_upgrade_sources)
expect_transfer_error 'Inconsistent existing refund records' transfer_refunds
[[ $before_rejection == "$(snapshot_upgrade_sources)" ]]
assert_result sauna_admin "SELECT count(*)=1 AND bool_and(refund_id='re_unrelated') FROM public.refund_bindings" t
query sauna_admin -c "DELETE FROM public.refund_bindings WHERE refund_id='re_unrelated'"

originals=$(snapshot_upgrade_sources)
[[ -n $originals ]]
query sauna_admin -c "BEGIN;
    CREATE FUNCTION public.omit_one_binding() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER
    SET search_path=pg_catalog,pg_temp AS 'BEGIN RETURN NULL; END;';
    REVOKE ALL ON FUNCTION public.omit_one_binding() FROM PUBLIC;
    CREATE TRIGGER omit_one BEFORE INSERT ON public.refund_bindings FOR EACH ROW
        WHEN (NEW.refund_id='legacy_pending') EXECUTE FUNCTION public.omit_one_binding();
    COMMIT;"
expect_transfer_error 'Incomplete refund transfer' transfer_refunds
assert_result sauna_admin "SELECT count(*) FROM public.refund_bindings" 0
[[ $originals == "$(snapshot_upgrade_sources)" ]]
query sauna_admin -c "DROP TRIGGER omit_one ON public.refund_bindings; DROP FUNCTION public.omit_one_binding()"
# Verify the final pre-pause commit is visible even if the maintenance
# connection normally runs with a transaction-level snapshot.
query sauna_admin -c "UPDATE public.checkout_attempts SET refund_id='previous_id' WHERE payment_id='pi_upgrade_1'"
race sauna_admin "UPDATE public.checkout_attempts SET refund_id='legacy_pending' WHERE payment_id='pi_upgrade_1'" '' \
    sauna_admin "SET default_transaction_isolation='repeatable read'; SET sauna.refund_binding_target='$database';
    $(cat "$transfer")" ''
for pass in initial repeat; do
    if [[ $pass == repeat ]]; then transfer_refunds; fi
    assert_result sauna_admin "SELECT count(*)=4
        AND count(*) FILTER (WHERE late_refund_id=refund_id AND refund_id IN
            ('legacy_pending','re_legacy_success','legacy_failure') AND request_id IS NULL)=3
        AND count(*) FILTER (WHERE refund_id='re_legacy_cancel' AND late_refund_id IS NULL AND request_id IS NOT NULL)=1
        FROM public.refund_bindings" t
    [[ $originals == "$(snapshot_upgrade_sources)" ]]
done
upgrade_apply 1
assert_result sauna_admin "$state" 't|t|t|2'
assert_result sauna_admin "BEGIN;
    ALTER TABLE public.checkout_attempts DROP CONSTRAINT checkout_refund_binding_fk;
    ALTER TABLE public.refund_bindings ADD UNIQUE (facility_id,refund_id);
    ALTER TABLE public.checkout_attempts ADD CONSTRAINT checkout_refund_binding_fk
        FOREIGN KEY (facility_id,refund_id) REFERENCES public.refund_bindings(facility_id,refund_id);
    SELECT bool_and(convalidated AND conenforced) FROM pg_constraint
        WHERE conname='checkout_refund_binding_fk';
    $state
    ROLLBACK;" $'t\nt|t|t|1'
assert_result sauna_admin "$state" 't|t|t|2'
assert_result sauna_admin "SELECT max(version)='20261219150538' AND bool_and(applied=total)
    FROM public.atlas_schema_revisions" t
assert_result sauna_admin "SELECT count(*)=2 AND bool_and(convalidated AND conenforced) FROM pg_constraint
    WHERE contype='f' AND confrelid='public.refund_bindings'::regclass
    AND conname IN ('checkout_refund_binding_fk','cancellation_refund_binding_fk')" t
expect_transfer_error 'Unexpected refund transfer version' transfer_refunds
[[ $originals == "$(snapshot_upgrade_sources)" ]]

# Use distinct payments at distinct sites. The individual refund-ID
# indexes cannot detect a collision between these two writers.
late_record() {
    printf '%s' "DO \$late\$
    BEGIN
        PERFORM pg_advisory_xact_lock(hashtextextended('$2',200));
        INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
        SELECT facility_id,reservation_id,state,'refund_pending' FROM public.checkout_attempts
        WHERE payment_id='pi_upgrade_$1' AND state='refunding';
        WITH bind AS (
            INSERT INTO public.refund_bindings(refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,late_refund_id)
            SELECT '$2',facility_id,reservation_id,payment_id,paid_at,expires_at,'$2' FROM public.checkout_attempts
            WHERE payment_id='pi_upgrade_$1' AND state IN ('refunding','refund_pending')
            ON CONFLICT DO NOTHING
        )
        UPDATE public.checkout_attempts SET state='refund_pending',refund_id='$2'
        WHERE payment_id='pi_upgrade_$1' AND state IN ('refunding','refund_pending')
          AND (refund_id IS NULL OR refund_id='$2');
        IF NOT FOUND THEN RAISE EXCEPTION 'Expected late refund'; END IF;
    END;
    \$late\$"
}
cancel_record() {
    printf '%s' "DO \$cancel\$
    BEGIN
        PERFORM pg_advisory_xact_lock(hashtextextended('$2',200));
        INSERT INTO public.refund_bindings(refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,request_id)
        SELECT '$2',a.facility_id,a.reservation_id,a.payment_id,a.paid_at,a.expires_at,s.request_id
        FROM public.checkout_attempts a JOIN public.cancellation_refund_starts s USING (facility_id,reservation_id)
        WHERE a.payment_id='pi_upgrade_$1' ON CONFLICT DO NOTHING;
        INSERT INTO public.cancellation_refund_results
        SELECT s.facility_id,s.reservation_id,s.request_id,s.refund_minor,s.accepted_at,'succeeded',
               s.refund_key,s.started_at,'$2',s.started_at
        FROM public.checkout_attempts a JOIN public.cancellation_refund_starts s USING (facility_id,reservation_id)
        WHERE a.payment_id='pi_upgrade_$1' ON CONFLICT DO NOTHING;
        IF NOT EXISTS (SELECT FROM public.cancellation_refund_results d JOIN public.checkout_attempts a
                       USING (facility_id,reservation_id) WHERE d.refund_id='$2' AND a.payment_id='pi_upgrade_$1') THEN
            RAISE EXCEPTION 'Expected confirmed cancellation refund';
        END IF;
    END;
    \$cancel\$"
}
check_refund_race() {
    local late=$1 cancellation=$2 refund=$3 winner=$4
    assert_result sauna_admin "SELECT count(*)=1 AND bool_and(payment_id='pi_upgrade_$winner')
        FROM public.refund_bindings WHERE refund_id='$refund'" t
    assert_result sauna_admin "SELECT count(*)=1 AND bool_and(CASE WHEN $late=$winner
        THEN state='refund_pending' AND refund_id IS NOT DISTINCT FROM '$refund'
        ELSE state='refunding' AND refund_id IS NULL END)
        FROM public.checkout_attempts WHERE payment_id='pi_upgrade_$late'" t
    assert_result sauna_admin "SELECT count(*)=CASE WHEN $late=$winner THEN 1 ELSE 0 END
        FROM public.checkout_refund_history h JOIN public.checkout_attempts a USING (facility_id,reservation_id)
        WHERE a.payment_id='pi_upgrade_$late' AND h.state='refund_pending'" t
    assert_result sauna_admin "SELECT count(*)=CASE WHEN $cancellation=$winner THEN 1 ELSE 0 END
        AND count(*) FILTER (WHERE d.refund_id='$refund')=count(*)
        FROM public.cancellation_refund_results d JOIN public.checkout_attempts a USING (facility_id,reservation_id)
        WHERE a.payment_id='pi_upgrade_$cancellation'" t
}
race sauna_admin "$(late_record 7 re_cross_one)" '' sauna_admin "$(cancel_record 8 re_cross_one)" cancellation_refund_binding_fk commit refund_advisory
check_refund_race 7 8 re_cross_one 7
query sauna_admin -c "$(late_record 7 re_cross_one)"
check_refund_race 7 8 re_cross_one 7
race sauna_admin "$(cancel_record 10 re_cross_two)" '' sauna_admin "$(late_record 9 re_cross_two)" checkout_refund_binding_fk commit refund_advisory
check_refund_race 9 10 re_cross_two 10
query sauna_admin -c "$(cancel_record 10 re_cross_two)"
check_refund_race 9 10 re_cross_two 10
race sauna_admin "$(late_record 11 re_cross_three)" '' sauna_admin "$(cancel_record 12 re_cross_three)" '' rollback refund_advisory
check_refund_race 11 12 re_cross_three 12
race sauna_admin "$(cancel_record 14 re_cross_four)" '' sauna_admin "$(late_record 13 re_cross_four)" '' rollback refund_advisory
check_refund_race 13 14 re_cross_four 13

assert_result sauna_admin "SELECT count(*) FROM public.refund_bindings" 8
assert_result sauna_admin "SELECT count(*) FROM public.cancellation_inventory_releases" 0
upgrade_apply
all_revisions="SELECT count(*),max(version),bool_and(applied=total) FROM public.atlas_schema_revisions"
upgraded=$(query sauna_admin -c "$all_revisions")
[[ $upgraded == "${#migrations[@]}|"*'|t' ]]
upgrade_apply
assert_result sauna_admin "$all_revisions" "$upgraded"
printf 'Refund binding upgrade verified: old records, duplicate refusal, both orders, rollback and retry\n'
