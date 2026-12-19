#!/usr/bin/env bash
# This test uses the replay cluster's synthetic facilities and fixed logins only.
: "${database:?Missing replay database}" "${run_dir:?Missing replay directory}"
[[ $database == sauna_atlas_replay && $(id -un) == postgres ]]
[[ $(query postgres -c 'SHOW listen_addresses') == '' && $(query postgres -c 'SHOW data_directory') == "$run_dir/cluster" ]]

policy_file="$run_dir/db/cancellation/publish_mvp_policy.sql"
site_a=03050000-0000-4000-8000-000000000001
site_b=03050000-0000-4000-8000-000000000002
site_c=03050000-0000-4000-8000-000000000003
site_d=03050000-0000-4000-8000-000000000004
site_e=03050000-0000-4000-8000-000000000005
policy_user=03050000-0000-4000-8000-000000000006
query sauna_admin <<SQL
INSERT INTO public.facilities(id,name,time_zone)
VALUES ('$site_a','Policy A','Asia/Tokyo'),('$site_b','Policy B','Asia/Tokyo'),
    ('$site_c','Policy C','Asia/Tokyo'),('$site_d','Policy D','Asia/Tokyo'),('$site_e','Policy E','Asia/Tokyo');
INSERT INTO public.users(id) VALUES ('$policy_user');
INSERT INTO public.facility_cancellation_policies VALUES
    ('$site_a','2001-01-01T00:00Z','at_least_24_hours_before','full_refund'),
    ('$site_c',clock_timestamp()+interval '1 day','at_least_24_hours_before','manual_review');
INSERT INTO public.reservations(facility_id,id,user_id,currency,total_minor,created_at) VALUES
    ('$site_a','$site_a','$policy_user','JPY',1200,'2002-01-01T00:00Z'),
    ('$site_b','$site_b','$policy_user','JPY',1200,'2002-01-01T00:00Z');
INSERT INTO public.reservation_cancellation_terms VALUES
    ('$site_a','$site_a','$policy_user','2002-01-01T00:00Z','2001-01-01T00:00Z','at_least_24_hours_before','full_refund'),
    ('$site_b','$site_b','$policy_user','2002-01-01T00:00Z',NULL,NULL,NULL);
SQL
saved_terms="SELECT row_to_json(t) FROM public.reservation_cancellation_terms t
    WHERE t.user_id='$policy_user' ORDER BY facility_id"
original_terms=$(query sauna_admin -c "$saved_terms")
assert_result sauna_admin "SELECT count(*) FROM public.reservation_cancellation_terms WHERE user_id='$policy_user'" 2

deny_publication() {
    local login=$1 reason=$2
    shift 2
    if query "$login" "$@" --file="$policy_file" > "$run_dir/policy-error.log" 2>&1; then return 1; fi
    grep -Fq "ERROR:  $reason" "$run_dir/policy-error.log"
}
policy_options=(--single-transaction --set="policy_database=$database" --set="policy_facility=$site_a")
deny_publication sauna_admin '42601:' --single-transaction --set="policy_database=$database"
deny_publication sauna_admin '42601:' --single-transaction --set="policy_facility=$site_a"
deny_publication sauna_admin '42P01:' --set="policy_database=$database" --set="policy_facility=$site_a"
deny_publication sauna_admin 'P0205: Unexpected policy owner' "${policy_options[@]}" --set=policy_database=other
deny_publication sauna_admin 'P0205: Unexpected policy publication target' "${policy_options[@]}" --set="policy_facility=$site_a'"
deny_publication sauna_admin 'P0205: Unexpected policy publication target' "${policy_options[@]}" \
    --command='SET TRANSACTION ISOLATION LEVEL REPEATABLE READ'
deny_publication sauna_admin 'P0205: Unknown policy facility' "${policy_options[@]}" --set="policy_facility=$policy_user"
deny_publication sauna_admin 'P0205: Future cancellation policy' "${policy_options[@]}" --set="policy_facility=$site_c"
for login in sauna_app sauna_checkout_east sauna_cancel_east sauna_release_east sauna_dispatch_east; do
    deny_publication "$login" 'P0205: Unexpected policy owner' "${policy_options[@]}"
done

policy_commands() {
    printf '\\set policy_database %s\n\\set policy_facility %s\n\\i %s\n' "$database" "$1" "$policy_file"
    printf "SELECT count(*) FROM public.facility_cancellation_policies WHERE facility_id='%s'" "$1"
}
policy_a=$(policy_commands "$site_a")
policy_b=$(policy_commands "$site_b")
policy_d=$(policy_commands "$site_d")
query postgres -c 'CREATE ROLE sauna_policy_extra NOLOGIN NOINHERIT'
race sauna_admin "UPDATE public.facilities SET name=name WHERE id='$site_a'" '' \
    sauna_admin "BEGIN;
$policy_a; COMMIT" policy_revoked rollback policy_membership
deny_publication sauna_admin 'P0205: Unexpected policy owner' "${policy_options[@]}"
deny_publication sauna_admin 'P0205: Unexpected policy owner' "${policy_options[@]}" --command='SET LOCAL ROLE sauna_policy_extra'
query postgres -c 'REVOKE sauna_policy_extra FROM sauna_admin'
assert_result sauna_admin "SELECT count(*) FROM public.facility_cancellation_policies WHERE facility_id='$site_a'" 1

race sauna_admin "$policy_a" 2 sauna_admin "BEGIN;
$policy_a; COMMIT" 2
site_versions="SELECT row_to_json(v) FROM public.facility_cancellation_policies v
    WHERE v.facility_id='$site_a' ORDER BY effective_at"
published=$(query sauna_admin -c "$site_versions")
query sauna_admin "${policy_options[@]}" --file="$policy_file"
assert_result sauna_admin "$site_versions" "$published"
assert_result sauna_admin "SELECT count(*) FROM public.facility_cancellation_policies
    WHERE facility_id='$site_a' AND effective_at>'2002-01-01T00:00Z' AND effective_at<=clock_timestamp()
        AND customer_rule='at_least_24_hours_before' AND closure_rule='manual_review'" 1
assert_result sauna_admin "SELECT count(*) FROM public.facility_cancellation_policies WHERE facility_id='$site_b'" 0
race sauna_admin "$policy_b" 1 sauna_admin "BEGIN;
$policy_b; COMMIT" 1 rollback
assert_result sauna_admin "$saved_terms" "$original_terms"

# A reservation committed while the publisher waited is visible after the lock.
race sauna_admin "UPDATE public.facilities SET name=name WHERE id='$site_d';
    INSERT INTO public.reservations(facility_id,user_id,currency,total_minor,created_at)
    VALUES ('$site_d','$policy_user','JPY',1200,clock_timestamp()+interval '1 day')" '' \
    sauna_admin "BEGIN;
$policy_d; COMMIT" policy_overlap
assert_result sauna_admin "SELECT count(*) FROM public.facility_cancellation_policies WHERE facility_id='$site_d'" 0

# Force exact microsecond equality, independent of the host's clock resolution.
query sauna_admin <<'SQL'
BEGIN;
CREATE FUNCTION public.policy_same_tick() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER
SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    INSERT INTO public.reservations(facility_id,user_id,currency,total_minor,created_at)
        VALUES (NEW.facility_id,'03050000-0000-4000-8000-000000000006','JPY',1200,NEW.effective_at);
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.policy_same_tick() FROM PUBLIC;
CREATE TRIGGER policy_same_tick BEFORE INSERT ON public.facility_cancellation_policies
    FOR EACH ROW WHEN (NEW.facility_id='03050000-0000-4000-8000-000000000005') EXECUTE FUNCTION public.policy_same_tick();
COMMIT;
SQL
deny_publication sauna_admin 'P0205: Policy overlaps an existing reservation' "${policy_options[@]}" --set="policy_facility=$site_e"
query sauna_admin <<'SQL'
CREATE OR REPLACE FUNCTION public.policy_same_tick() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER
SET search_path=pg_catalog,pg_temp AS $$ BEGIN RETURN NULL; END; $$;
SQL
deny_publication sauna_admin 'P0205: Missing published policy' "${policy_options[@]}" --set="policy_facility=$site_e"
assert_result sauna_admin "SELECT count(*) FROM public.reservations WHERE facility_id='$site_e'" 0
assert_result sauna_admin "SELECT count(*) FROM public.facility_cancellation_policies WHERE facility_id='$site_e'" 0
query sauna_admin -c 'DROP TRIGGER policy_same_tick ON public.facility_cancellation_policies;
    DROP FUNCTION public.policy_same_tick()'

# Retrying an old command after a subsequent business change cannot reverse it.
query sauna_admin -c "INSERT INTO public.facility_cancellation_policies VALUES
    ('$site_a',clock_timestamp(),'at_least_24_hours_before','full_refund')"
superseded=$(query sauna_admin -c "$site_versions")
deny_publication sauna_admin 'P0205: Superseded MVP policy' "${policy_options[@]}"
assert_result sauna_admin "$site_versions" "$superseded"
assert_result sauna_admin "$saved_terms" "$original_terms"
printf 'MVP policy publication verified: explicit targets, ownership, concurrent retries and immutable terms\n'
