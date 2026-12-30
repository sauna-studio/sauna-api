#!/usr/bin/env bash
set -euo pipefail
umask 077

run_dir=${1:?A freshly owned disposable directory is required}
[[ $(id -un) == postgres && $run_dir =~ ^/tmp/sauna-migration-run\.[A-Za-z0-9]+$ ]]
[[ ! -L $run_dir && $(readlink -f "$run_dir") == "$run_dir" ]]
for variable in $(compgen -v); do
    case "$variable" in PG*|ATLAS*) unset "$variable" ;; esac
done
[[ $(stat -c %u "$run_dir") == "$(id -u)" && $(stat -c %a "$run_dir") == 700 ]]
[[ $(postgres --version) == 'postgres (PostgreSQL) 18.'* ]]

cluster="$run_dir/cluster"
socket="$run_dir/socket"
mkdir -m 700 "$socket"
initdb --pgdata="$cluster" --username=postgres --auth-local=peer --auth-host=reject > "$run_dir/init.log" 2>&1
# Peer retains kernel identity checks. These exact mappings exercise SQL role
# separation; they do not pretend that one OS user becomes multiple isolated users.
cat > "$cluster/pg_ident.conf" <<'CONF'
sauna_ci postgres sauna_admin
sauna_ci postgres sauna_app
sauna_assertion_test postgres sauna_assertion
sauna_assertion_test postgres sauna_assertion_install
sauna_audit postgres sauna_audit_reviewer
sauna_confirmation postgres sauna_confirmation_test
sauna_worker postgres sauna_checkout_east
sauna_worker postgres sauna_checkout_west
sauna_worker postgres sauna_checkout_unused
sauna_worker postgres sauna_checkout_install
sauna_cancellation postgres sauna_cancel_east
sauna_cancellation postgres sauna_cancel_west
sauna_cancellation postgres sauna_cancel_unused
sauna_cancellation postgres sauna_cancel_install
sauna_release postgres sauna_release_east
sauna_release postgres sauna_release_west
sauna_release postgres sauna_release_unused
sauna_release postgres sauna_release_install
sauna_dispatch postgres sauna_dispatch_east
sauna_dispatch postgres sauna_dispatch_west
sauna_dispatch postgres sauna_dispatch_unused
sauna_dispatch postgres sauna_dispatch_install
CONF
cat > "$cluster/pg_hba.conf" <<'CONF'
local sauna_audit_sandbox sauna_audit_reviewer peer map=sauna_audit
local all sauna_audit_reviewer reject
local sauna_atlas_replay sauna_assertion,sauna_assertion_install peer map=sauna_assertion_test
local all sauna_assertion,sauna_assertion_install reject
local sauna_atlas_replay sauna_confirmation_test peer map=sauna_confirmation
local all sauna_confirmation_test reject
local sauna_atlas_replay sauna_checkout_east,sauna_checkout_west,sauna_checkout_unused,sauna_checkout_install peer map=sauna_worker
local all sauna_checkout_east,sauna_checkout_west,sauna_checkout_unused,sauna_checkout_install reject
local sauna_atlas_replay sauna_cancel_east,sauna_cancel_west,sauna_cancel_unused,sauna_cancel_install peer map=sauna_cancellation
local all sauna_cancel_east,sauna_cancel_west,sauna_cancel_unused,sauna_cancel_install reject
local sauna_atlas_replay sauna_release_east,sauna_release_west,sauna_release_unused,sauna_release_install peer map=sauna_release
local sauna_atlas_replay sauna_dispatch_east,sauna_dispatch_west,sauna_dispatch_unused,sauna_dispatch_install peer map=sauna_dispatch
local all sauna_release_east,sauna_release_west,sauna_release_unused,sauna_release_install reject
local all sauna_dispatch_east,sauna_dispatch_west,sauna_dispatch_unused,sauna_dispatch_install reject
local sauna_ci_refund_upgrade sauna_admin peer map=sauna_ci
local sauna_ci_refund_upgrade all reject
local all all peer map=sauna_ci
host all all 0.0.0.0/0 reject
host all all ::0/0 reject
CONF
# The bootstrap superuser is needed only to create this disposable cluster's roles.
sed -i '1i local all postgres peer' "$cluster/pg_hba.conf"
started=0
cleanup() {
    if [[ $started == 1 ]]; then pg_ctl --pgdata="$cluster" --mode=immediate --wait stop > /dev/null 2>&1; fi
}
trap cleanup EXIT
pg_ctl --pgdata="$cluster" --log="$run_dir/server.log" --options="-c listen_addresses='' -c unix_socket_directories='$socket' -c unix_socket_permissions=0700 -c log_statement=none" --wait start > /dev/null
started=1
psql_cmd() {
    psql --no-password --no-psqlrc --host="$socket" --username="$1" --dbname="$2" --set=ON_ERROR_STOP=1 --tuples-only --no-align "${@:3}"
}
psql_cmd postgres postgres <<'SQL' > /dev/null
CREATE ROLE sauna_admin LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
CREATE ROLE sauna_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
CREATE ROLE sauna_audit_reviewer LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
CREATE ROLE sauna_confirmation_test LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
CREATE DATABASE sauna_atlas_replay OWNER sauna_admin;
CREATE DATABASE sauna_ci_dev OWNER sauna_admin;
CREATE DATABASE sauna_audit_sandbox OWNER sauna_admin;
CREATE DATABASE sauna_ci_refund_upgrade OWNER sauna_admin;
SQL
[[ $(psql_cmd postgres postgres -c 'SHOW listen_addresses') == '' ]]
[[ $(psql_cmd sauna_app sauna_atlas_replay -c "SELECT session_user=current_user AND session_user='sauna_app'") == t ]]
# Extension lifecycle is separate from Atlas CE; see tracking Issue64. Never
# accept arbitrary candidate SQL for bootstrap-superuser execution.
bootstrap_sql=$(cat "$run_dir/prerequisites-bootstrap.sql")
verify_sql=$(cat "$run_dir/prerequisites-verify.sql")
for database in sauna_atlas_replay sauna_ci_dev sauna_audit_sandbox sauna_ci_refund_upgrade; do
    psql_cmd postgres "$database" --command="SET statement_timeout='10s';
$bootstrap_sql" > "$run_dir/prerequisites.log" 2>&1
    [[ $(psql_cmd sauna_admin "$database" --command="$verify_sql") == 1 ]]
done
# These negative states exist only in this fresh, credential-free cluster.
psql_cmd postgres postgres -c 'CREATE DATABASE sauna_ci_prereq_probe OWNER sauna_admin' > /dev/null
[[ $(psql_cmd sauna_admin sauna_ci_prereq_probe --command="$verify_sql") == 0 ]]
psql_cmd postgres sauna_ci_prereq_probe -c "CREATE SCHEMA extensions AUTHORIZATION postgres; CREATE EXTENSION btree_gist WITH SCHEMA extensions VERSION '1.7'; GRANT USAGE ON SCHEMA extensions TO sauna_admin,sauna_app;" > /dev/null
[[ $(psql_cmd sauna_admin sauna_ci_prereq_probe --command="$verify_sql") == 0 ]]
psql_cmd postgres sauna_ci_prereq_probe -c 'DROP EXTENSION btree_gist; DROP SCHEMA extensions;' > /dev/null
psql_cmd postgres sauna_ci_prereq_probe --command="SET statement_timeout='10s';
$bootstrap_sql" > /dev/null
[[ $(psql_cmd sauna_admin sauna_ci_prereq_probe --command="$verify_sql") == 1 ]]
psql_cmd postgres sauna_ci_prereq_probe -c 'ALTER SCHEMA extensions RENAME TO sauna_unexpected_extensions' > /dev/null
[[ $(psql_cmd sauna_admin sauna_ci_prereq_probe --command="$verify_sql") == 0 ]]
psql_cmd postgres sauna_ci_prereq_probe -c 'ALTER SCHEMA sauna_unexpected_extensions RENAME TO extensions' > /dev/null
[[ $(psql_cmd sauna_admin sauna_ci_prereq_probe --command="$verify_sql") == 1 ]]
psql_cmd postgres postgres -c 'CREATE ROLE sauna_ci_unexpected_owner NOLOGIN' > /dev/null
psql_cmd postgres sauna_ci_prereq_probe -c 'ALTER SCHEMA extensions OWNER TO sauna_ci_unexpected_owner' > /dev/null
[[ $(psql_cmd sauna_admin sauna_ci_prereq_probe --command="$verify_sql") == 0 ]]
# Changing ownership rewrites owner ACL entries, so restore explicit USAGE
# before asserting each independent privilege canary's clean baseline.
psql_cmd postgres sauna_ci_prereq_probe -c 'ALTER SCHEMA extensions OWNER TO postgres; GRANT USAGE ON SCHEMA extensions TO sauna_admin,sauna_app; REVOKE CREATE ON SCHEMA extensions FROM sauna_admin,sauna_app;' > /dev/null
[[ $(psql_cmd sauna_admin sauna_ci_prereq_probe --command="$verify_sql") == 1 ]]
psql_cmd postgres sauna_ci_prereq_probe -c 'GRANT CREATE ON SCHEMA extensions TO sauna_app' > /dev/null
[[ $(psql_cmd sauna_admin sauna_ci_prereq_probe --command="$verify_sql") == 0 ]]
psql_cmd postgres sauna_ci_prereq_probe -c 'REVOKE CREATE ON SCHEMA extensions FROM sauna_app' > /dev/null
[[ $(psql_cmd sauna_admin sauna_ci_prereq_probe --command="$verify_sql") == 1 ]]
psql_cmd postgres postgres -c 'GRANT pg_read_server_files TO sauna_app' > /dev/null
[[ $(psql_cmd sauna_admin sauna_ci_prereq_probe --command="$verify_sql") == 0 ]]
psql_cmd postgres postgres -c 'REVOKE pg_read_server_files FROM sauna_app' > /dev/null
[[ $(psql_cmd sauna_admin sauna_ci_prereq_probe --command="$verify_sql") == 1 ]]
psql_cmd postgres postgres -c 'GRANT pg_execute_server_program TO sauna_admin' > /dev/null
[[ $(psql_cmd sauna_admin sauna_ci_prereq_probe --command="$verify_sql") == 0 ]]
psql_cmd postgres postgres -c 'REVOKE pg_execute_server_program FROM sauna_admin' > /dev/null
[[ $(psql_cmd sauna_admin sauna_ci_prereq_probe --command="$verify_sql") == 1 ]]
psql_cmd postgres sauna_ci_prereq_probe -c "DROP EXTENSION btree_gist; GRANT CREATE ON SCHEMA extensions TO sauna_ci_unexpected_owner; GRANT CREATE ON DATABASE sauna_ci_prereq_probe TO sauna_ci_unexpected_owner; SET ROLE sauna_ci_unexpected_owner; CREATE EXTENSION btree_gist WITH SCHEMA extensions VERSION '1.8'; RESET ROLE; REVOKE CREATE ON SCHEMA extensions FROM sauna_ci_unexpected_owner; REVOKE CREATE ON DATABASE sauna_ci_prereq_probe FROM sauna_ci_unexpected_owner;" > /dev/null
[[ $(psql_cmd sauna_admin sauna_ci_prereq_probe --command="$verify_sql") == 0 ]]
printf 'PostgreSQL prerequisite missing/version/namespace/owner/privilege canaries passed\n'
# The socket is explicit in the driver URL; no PGHOST/service/password settings
# can redirect Atlas toward the developer's active database.
target="postgres://sauna_admin@/sauna_atlas_replay?host=$socket&sslmode=disable&search_path=public"
dev="postgres://sauna_admin@/sauna_ci_dev?host=$socket&sslmode=disable&search_path=public"
atlas="$run_dir/atlas"
[[ $(psql_cmd sauna_admin sauna_atlas_replay -c "SELECT count(*) FROM information_schema.tables WHERE table_schema='public'") == 0 ]]
"$atlas" migrate validate --dir "file://$run_dir/db/migrations" > "$run_dir/validate.log" 2>&1
"$atlas" migrate apply --url "$target" --dir "file://$run_dir/db/migrations" > "$run_dir/apply.log" 2>&1
journal_before=$(psql_cmd sauna_admin sauna_atlas_replay -c 'SELECT row_to_json(r)::text FROM public.atlas_schema_revisions r ORDER BY version')
[[ -n $journal_before ]]
"$atlas" migrate apply --url "$target" --dir "file://$run_dir/db/migrations" > "$run_dir/reapply.log" 2>&1
journal_after=$(psql_cmd sauna_admin sauna_atlas_replay -c 'SELECT row_to_json(r)::text FROM public.atlas_schema_revisions r ORDER BY version')
[[ $journal_before == "$journal_after" ]]
check_diff() {
    "$atlas" schema diff --from "$target" --to "file://$run_dir/db/schema.sql" --dev-url "$dev" --exclude atlas_schema_revisions --format '{{ sql . }}' > "$run_dir/diff.sql" 2> "$run_dir/diff.log"
    [[ ! -s "$run_dir/diff.sql" ]]
}
check_diff
[[ $(psql_cmd sauna_admin sauna_atlas_replay --command="$verify_sql") == 1 ]]
[[ $(psql_cmd sauna_admin sauna_ci_dev --command="$verify_sql") == 1 ]]
psql_cmd sauna_admin sauna_atlas_replay -c 'ALTER TABLE public.facilities ADD COLUMN sauna_ci_drift_probe integer' > /dev/null
# Check the actual diff result and retained column separately: a command failure
# or a verifier that silently repairs the database must not pass this canary.
"$atlas" schema diff --from "$target" --to "file://$run_dir/db/schema.sql" --dev-url "$dev" --exclude atlas_schema_revisions --format '{{ sql . }}' > "$run_dir/drift.sql" 2> "$run_dir/drift.log"
[[ -s "$run_dir/drift.sql" ]]
grep -q sauna_ci_drift_probe "$run_dir/drift.sql"
[[ $(psql_cmd sauna_admin sauna_atlas_replay -c "SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='facilities' AND column_name='sauna_ci_drift_probe'") == 1 ]]
psql_cmd sauna_admin sauna_atlas_replay -c 'ALTER TABLE public.facilities DROP COLUMN sauna_ci_drift_probe' > /dev/null
check_diff
# Column parity alone would not prove that Atlas CE still inspects exclusion
# constraints after an upgrade. Detect its removal without silently repairing it.
exclusion_definition=$(psql_cmd sauna_admin sauna_atlas_replay -c "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid='public.inventory_claims'::regclass AND conname='inventory_claim_no_overlap' AND contype='x'")
[[ -n $exclusion_definition ]]
psql_cmd sauna_admin sauna_atlas_replay -c 'ALTER TABLE public.inventory_claims DROP CONSTRAINT inventory_claim_no_overlap' > /dev/null
"$atlas" schema diff --from "$target" --to "file://$run_dir/db/schema.sql" --dev-url "$dev" --exclude atlas_schema_revisions --format '{{ sql . }}' > "$run_dir/exclusion-drift.sql" 2> "$run_dir/exclusion-drift.log"
[[ -s "$run_dir/exclusion-drift.sql" ]]
grep -q inventory_claim_no_overlap "$run_dir/exclusion-drift.sql"
[[ $(psql_cmd sauna_admin sauna_atlas_replay -c "SELECT count(*) FROM pg_constraint WHERE conrelid='public.inventory_claims'::regclass AND conname='inventory_claim_no_overlap'") == 0 ]]
psql_cmd sauna_admin sauna_atlas_replay -c "ALTER TABLE public.inventory_claims ADD CONSTRAINT inventory_claim_no_overlap $exclusion_definition" > /dev/null
check_diff
psql_cmd sauna_admin sauna_atlas_replay <<'SQL' > /dev/null
BEGIN;
REVOKE CREATE ON SCHEMA public FROM PUBLIC, sauna_app;
GRANT USAGE ON SCHEMA public TO sauna_app;
GRANT SELECT,INSERT,UPDATE,DELETE ON ALL TABLES IN SCHEMA public TO sauna_app;
REVOKE ALL ON public.atlas_schema_revisions FROM sauna_app;
REVOKE ALL ON public.inventory_blocks, public.inventory_block_registrations, public.inventory_block_releases FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, id, resource_id, starts_at, ends_at, released_at) ON public.inventory_blocks FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, block_id, request_id, user_id, reason, recorded_at) ON public.inventory_block_registrations FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, block_id, released_at, user_id, recorded_at) ON public.inventory_block_releases FROM PUBLIC, sauna_app;
GRANT SELECT ON public.inventory_blocks, public.inventory_block_registrations, public.inventory_block_releases TO sauna_app;
GRANT INSERT (facility_id, id, resource_id, starts_at, ends_at), UPDATE (released_at) ON public.inventory_blocks TO sauna_app;
GRANT INSERT (facility_id, block_id, request_id, user_id, reason) ON public.inventory_block_registrations TO sauna_app;
GRANT INSERT (facility_id, block_id, released_at, user_id) ON public.inventory_block_releases TO sauna_app;
REVOKE ALL ON public.product_price_changes FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, product_id, revision, user_id, currency, previous_minor, price_minor, recorded_at) ON public.product_price_changes FROM PUBLIC, sauna_app;
GRANT SELECT ON public.product_price_changes TO sauna_app;
GRANT INSERT (facility_id, product_id, revision, user_id, currency, previous_minor, price_minor) ON public.product_price_changes TO sauna_app;
REVOKE ALL ON public.facility_staff_names, public.staff_shifts, public.staff_shift_changes FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, user_id, name, revision, updated_by, updated_at) ON public.facility_staff_names FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, id, user_id, kind, starts_at, ends_at, leave_category, cancelled_at) ON public.staff_shifts FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, shift_id, revision, request_id, user_id, starts_at, ends_at, leave_category, cancelled, recorded_at) ON public.staff_shift_changes FROM PUBLIC, sauna_app;
GRANT SELECT ON public.facility_staff_names, public.staff_shifts, public.staff_shift_changes TO sauna_app;
GRANT INSERT (facility_id, user_id, name, updated_by), UPDATE (name, revision, updated_by, updated_at) ON public.facility_staff_names TO sauna_app;
GRANT INSERT (facility_id, id, user_id, kind, starts_at, ends_at, leave_category), UPDATE (starts_at, ends_at, leave_category, cancelled_at) ON public.staff_shifts TO sauna_app;
GRANT INSERT (facility_id, shift_id, revision, request_id, user_id, starts_at, ends_at, leave_category, cancelled) ON public.staff_shift_changes TO sauna_app;
REVOKE ALL ON public.booking_conversations, public.booking_messages FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, last_number, last_customer_number, handled_number, last_message_at, dismissed_by, dismissed_at) ON public.booking_conversations FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, number, request_id, sender_id, from_customer, body, sent_at) ON public.booking_messages FROM PUBLIC, sauna_app;
GRANT SELECT ON public.booking_conversations, public.booking_messages TO sauna_app;
GRANT INSERT (facility_id, reservation_id), UPDATE (last_number, last_customer_number, handled_number, last_message_at, dismissed_by, dismissed_at) ON public.booking_conversations TO sauna_app;
GRANT INSERT (facility_id, reservation_id, number, request_id, sender_id, from_customer, body, sent_at) ON public.booking_messages TO sauna_app;
REVOKE ALL ON public.product_sales_rules, public.product_openings FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, product_id, kind, slot_minutes, check_in_minute, check_out_minute) ON public.product_sales_rules FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, product_id, opens_at, closes_at) ON public.product_openings FROM PUBLIC, sauna_app;
GRANT SELECT, INSERT ON public.product_sales_rules TO sauna_app;
GRANT UPDATE (slot_minutes, check_in_minute, check_out_minute) ON public.product_sales_rules TO sauna_app;
GRANT SELECT, INSERT, DELETE ON public.product_openings TO sauna_app;
GRANT UPDATE (opens_at, closes_at) ON public.product_openings TO sauna_app;
REVOKE ALL ON public.product_schedule_changes, public.product_rule_changes, public.product_day_changes FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, product_id, revision, user_id, recorded_at) ON public.product_schedule_changes FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, product_id, revision, previously_set, previous_slot_minutes, previous_check_in_minute, previous_check_out_minute, slot_minutes, check_in_minute, check_out_minute) ON public.product_rule_changes FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, product_id, revision, day, previous_opens_minute, previous_closes_minute, opens_minute, closes_minute) ON public.product_day_changes FROM PUBLIC, sauna_app;
GRANT SELECT ON public.product_schedule_changes, public.product_rule_changes, public.product_day_changes TO sauna_app;
GRANT INSERT (facility_id, product_id, revision, user_id) ON public.product_schedule_changes TO sauna_app;
GRANT INSERT ON public.product_rule_changes, public.product_day_changes TO sauna_app;
REVOKE ALL ON public.product_settings_changes FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, product_id, revision, user_id, kind, previous_name, name, previous_published, published, previous_capacity, previous_minimum_duration_minutes, previous_maximum_duration_minutes, previous_minimum_nights, previous_maximum_nights, capacity, minimum_duration_minutes, maximum_duration_minutes, minimum_nights, maximum_nights, recorded_at) ON public.product_settings_changes FROM PUBLIC, sauna_app;
GRANT SELECT ON public.product_settings_changes TO sauna_app;
GRANT INSERT (facility_id, product_id, revision, user_id, kind, previous_name, name, previous_published, published, previous_capacity, previous_minimum_duration_minutes, previous_maximum_duration_minutes, previous_minimum_nights, previous_maximum_nights, capacity, minimum_duration_minutes, maximum_duration_minutes, minimum_nights, maximum_nights) ON public.product_settings_changes TO sauna_app;
REVOKE UPDATE,DELETE ON public.inventory_holds, public.inventory_hold_claims, public.inventory_hold_expirations FROM sauna_app;
GRANT UPDATE (state) ON public.inventory_holds TO sauna_app;
REVOKE UPDATE,DELETE ON public.cart_quotes, public.cart_quote_items FROM sauna_app;
REVOKE UPDATE,DELETE ON public.reservation_item_positions FROM sauna_app;
REVOKE INSERT,UPDATE,DELETE ON public.reservation_holds FROM sauna_app;
GRANT INSERT (facility_id, reservation_id, user_id, hold_id, reservation_status) ON public.reservation_holds TO sauna_app;
REVOKE UPDATE ON public.reservations FROM PUBLIC, sauna_app;
REVOKE UPDATE (facility_id, id, created_at) ON public.reservations FROM PUBLIC, sauna_app;
GRANT UPDATE (user_id, status, currency, total_minor) ON public.reservations TO sauna_app;
REVOKE ALL ON public.facility_cancellation_policies, public.reservation_cancellation_terms FROM PUBLIC, sauna_app;
GRANT SELECT ON public.facility_cancellation_policies, public.reservation_cancellation_terms TO sauna_app;
GRANT INSERT (facility_id, reservation_id, user_id, policy_effective_at, customer_rule, closure_rule) ON public.reservation_cancellation_terms TO sauna_app;
REVOKE ALL ON public.passkey_request_windows FROM PUBLIC, sauna_app;
REVOKE ALL (profile, started_at, attempts) ON public.passkey_request_windows FROM PUBLIC, sauna_app;
GRANT SELECT (profile, started_at, attempts) ON public.passkey_request_windows TO sauna_app;
GRANT INSERT (profile) ON public.passkey_request_windows TO sauna_app;
GRANT UPDATE (started_at, attempts) ON public.passkey_request_windows TO sauna_app;
REVOKE ALL ON public.webauthn_challenges FROM PUBLIC, sauna_app;
REVOKE ALL (id, challenge, binding_hash, rp_id, origin, purpose, created_at, expires_at, consumed_at) ON public.webauthn_challenges FROM PUBLIC, sauna_app;
GRANT SELECT (id, challenge, binding_hash, rp_id, origin, purpose, created_at, expires_at, consumed_at) ON public.webauthn_challenges TO sauna_app;
GRANT INSERT (id, challenge, binding_hash, rp_id, origin, purpose, created_at, expires_at) ON public.webauthn_challenges TO sauna_app;
GRANT UPDATE (consumed_at) ON public.webauthn_challenges TO sauna_app;
REVOKE ALL ON public.workspace_link_intents FROM PUBLIC, sauna_app;
REVOKE ALL (intent_id, user_id, session_hash, rp_id, origin, challenge, created_at, expires_at) ON public.workspace_link_intents FROM PUBLIC, sauna_app;
GRANT SELECT (intent_id, user_id, session_hash, rp_id, origin, created_at, expires_at) ON public.workspace_link_intents TO sauna_app;
GRANT INSERT (intent_id, user_id, session_hash, rp_id, origin, challenge, created_at, expires_at) ON public.workspace_link_intents TO sauna_app;
REVOKE ALL ON public.workspace_link_consumptions FROM PUBLIC, sauna_app;
REVOKE ALL (intent_id, user_id, created_at, expires_at, consumed_at) ON public.workspace_link_consumptions FROM PUBLIC, sauna_app;
GRANT SELECT (intent_id) ON public.workspace_link_consumptions TO sauna_app;
GRANT INSERT (intent_id, user_id, created_at, expires_at, consumed_at) ON public.workspace_link_consumptions TO sauna_app;
REVOKE ALL ON public.workspace_link_authorizations FROM PUBLIC, sauna_app;
REVOKE ALL (intent_id, user_id, consumed_at, expires_at, credential_id, authorized_at) ON public.workspace_link_authorizations FROM PUBLIC, sauna_app;
GRANT SELECT (intent_id, user_id, expires_at, credential_id, authorized_at) ON public.workspace_link_authorizations TO sauna_app;
REVOKE ALL ON public.workspace_link_handoffs FROM PUBLIC, sauna_app;
REVOKE ALL (intent_id, user_id, authorized_at, expires_at, handed_off_at) ON public.workspace_link_handoffs FROM PUBLIC, sauna_app;
GRANT SELECT (intent_id) ON public.workspace_link_handoffs TO sauna_app;
GRANT INSERT (intent_id, user_id, authorized_at, expires_at, handed_off_at) ON public.workspace_link_handoffs TO sauna_app;
REVOKE ALL ON public.passkey_credentials FROM PUBLIC, sauna_app;
REVOKE ALL (id, user_id, user_handle, public_key_cose, sign_count, backup_eligible, is_backed_up, created_at, last_used_at, revoked_at) ON public.passkey_credentials FROM PUBLIC, sauna_app;
GRANT SELECT (id, user_id, user_handle, sign_count, backup_eligible, created_at, last_used_at, revoked_at) ON public.passkey_credentials TO sauna_app;
GRANT INSERT (id, user_id, user_handle, public_key_cose, sign_count, backup_eligible, is_backed_up) ON public.passkey_credentials TO sauna_app;
GRANT UPDATE (sign_count, is_backed_up, last_used_at, revoked_at) ON public.passkey_credentials TO sauna_app;
REVOKE INSERT,UPDATE,DELETE ON public.checkout_attempts FROM sauna_app;
GRANT INSERT (facility_id, reservation_id, user_id, reservation_status, create_key, refund_key, currency, total_minor, expires_at, created_at) ON public.checkout_attempts TO sauna_app;
GRANT UPDATE (state, session_id, payment_id, paid_at, refund_id, refund_started_at) ON public.checkout_attempts TO sauna_app;
REVOKE ALL ON public.checkout_completion_observations FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, observed_at) ON public.checkout_completion_observations FROM PUBLIC, sauna_app;
GRANT SELECT (facility_id, reservation_id), INSERT (facility_id, reservation_id) ON public.checkout_completion_observations TO sauna_app;
REVOKE ALL ON public.checkout_event_receipts FROM PUBLIC, sauna_app;
GRANT SELECT ON public.checkout_event_receipts TO sauna_app;
GRANT INSERT (event_id, facility_id, reservation_id, session_id, event_type, paid, payment_id, recovered) ON public.checkout_event_receipts TO sauna_app;
REVOKE ALL ON public.checkout_refund_evidence FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, kind, charge_digest, recorded_at) ON public.checkout_refund_evidence FROM PUBLIC, sauna_app;
GRANT SELECT (facility_id, reservation_id, kind, charge_digest), INSERT (facility_id, reservation_id, kind, charge_digest) ON public.checkout_refund_evidence TO sauna_app;
REVOKE ALL ON public.checkout_refund_history FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, previous_state, state, recorded_at) ON public.checkout_refund_history FROM PUBLIC, sauna_app;
GRANT INSERT (facility_id, reservation_id, previous_state, state) ON public.checkout_refund_history TO sauna_app;
REVOKE ALL ON public.refund_bindings FROM PUBLIC, sauna_app;
REVOKE ALL (refund_id, facility_id, reservation_id, payment_id, paid_at, expires_at, late_refund_id, request_id) ON public.refund_bindings FROM PUBLIC, sauna_app;
GRANT INSERT (refund_id, facility_id, reservation_id, payment_id, paid_at, expires_at, late_refund_id) ON public.refund_bindings TO sauna_app;
REVOKE ALL ON public.checkout_confirmation_roles FROM PUBLIC, sauna_app;
REVOKE ALL (role_oid, role_name, facility_id, enabled) ON public.checkout_confirmation_roles FROM PUBLIC, sauna_app;
REVOKE ALL ON public.cancellation_request_roles FROM PUBLIC, sauna_app;
REVOKE ALL (role_oid, role_name, facility_id, enabled) ON public.cancellation_request_roles FROM PUBLIC, sauna_app;
REVOKE ALL ON public.cancellation_release_roles FROM PUBLIC, sauna_app;
REVOKE ALL (role_oid, role_name, facility_id, enabled) ON public.cancellation_release_roles FROM PUBLIC, sauna_app;
REVOKE ALL ON public.cancellation_refund_roles FROM PUBLIC, sauna_app;
REVOKE ALL (role_oid, role_name, facility_id, enabled) ON public.cancellation_refund_roles FROM PUBLIC, sauna_app;
REVOKE ALL ON public.cancellation_refund_targets FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, request_id, refund_key, started_at, create_key, session_id, payment_id, currency, refund_minor, checkout_created_at, expires_at, paid_at) ON public.cancellation_refund_targets FROM PUBLIC, sauna_app;
REVOKE ALL ON public.cancellation_refund_dispatches FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, request_id, refund_key, started_at, charge_digest, authorized_at) ON public.cancellation_refund_dispatches FROM PUBLIC, sauna_app;
REVOKE ALL ON public.cancellation_refund_stops FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, request_id, refund_key, started_at, reason, recorded_at) ON public.cancellation_refund_stops FROM PUBLIC, sauna_app;
REVOKE ALL ON public.cancellation_refund_resolutions FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, number, outcome, problems, recorded_by, recorded_at) ON public.cancellation_refund_resolutions FROM PUBLIC, sauna_app;
REVOKE ALL ON public.cancellation_release_decisions FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, request_id, hold_id, resolution, decided_by, decided_at) ON public.cancellation_release_decisions FROM PUBLIC, sauna_app;
REVOKE ALL ON public.cancellation_decided_releases FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, decided_at, released_at) ON public.cancellation_decided_releases FROM PUBLIC, sauna_app;
REVOKE ALL ON public.cancellation_refund_checks FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, checked_at) ON public.cancellation_refund_checks FROM PUBLIC, sauna_app;
REVOKE ALL ON public.checkout_confirmation_history FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, kind, event_id, session_id, payment_id, paid, currency, total_minor, created_at, expires_at, paid_at, reservation_status, recorded_at) ON public.checkout_confirmation_history FROM PUBLIC, sauna_app;
REVOKE ALL ON public.reservation_cancellations FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, request_id, user_id, hold_id, confirmation_kind, payment_id, currency, total_minor, reservation_created_at, checkout_created_at, hold_expires_at, confirmed_at, policy_effective_at, customer_rule, first_item_id, first_use_at, accepted_at, fee_minor, refund_minor, decided_by, closure_reason) ON public.reservation_cancellations FROM PUBLIC, sauna_app;
REVOKE ALL ON public.cancellation_refund_starts FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, request_id, refund_minor, accepted_at, refund_key, started_at) ON public.cancellation_refund_starts FROM PUBLIC, sauna_app;
REVOKE ALL ON public.cancellation_refund_results FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, request_id, refund_minor, accepted_at, result, refund_key, started_at, refund_id, resolved_at) ON public.cancellation_refund_results FROM PUBLIC, sauna_app;
REVOKE ALL ON public.cancellation_inventory_releases FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, request_id, hold_id, resolved_at, released_at) ON public.cancellation_inventory_releases FROM PUBLIC, sauna_app;
REVOKE ALL ON public.cancellation_claim_snapshots FROM PUBLIC, sauna_app;
REVOKE ALL (facility_id, reservation_id, request_id, hold_id, quote_id, position, item_id, claim_id, product_id, product_kind, resource_id, resource_capacity, starts_at, ends_at, seat_slots, claim_created_at, people, tents, unit_price_minor, quantity, total_minor) ON public.cancellation_claim_snapshots FROM PUBLIC, sauna_app;
REVOKE ALL ON public.workspace_employment_revocation_audit FROM PUBLIC, sauna_app;
REVOKE ALL (claim_token, facility_id, user_id, revoked_at) ON public.workspace_employment_revocation_audit FROM PUBLIC, sauna_app;
GRANT INSERT (claim_token, facility_id, user_id) ON public.workspace_employment_revocation_audit TO sauna_app;
COMMIT;
SQL
# Only this rollback fixture seeds and mutates synthetic parents. These grants
# do not describe the privileges of a deployed confirmation worker.
psql_cmd sauna_admin sauna_atlas_replay <<'SQL' > /dev/null
BEGIN;
GRANT USAGE ON SCHEMA public TO sauna_confirmation_test;
GRANT INSERT (id) ON public.users TO sauna_confirmation_test;
GRANT INSERT (id, name, time_zone) ON public.facilities TO sauna_confirmation_test;
GRANT INSERT ON public.cart_quotes TO sauna_confirmation_test;
GRANT INSERT (facility_id, id, user_id, quote_id, request_id, created_at, expires_at, state) ON public.inventory_holds TO sauna_confirmation_test;
GRANT INSERT (facility_id, id, user_id, status, currency, total_minor), SELECT (facility_id, id), UPDATE (status, currency, total_minor) ON public.reservations TO sauna_confirmation_test;
GRANT INSERT (facility_id, reservation_id, user_id, hold_id, reservation_status, payment_status) ON public.reservation_holds TO sauna_confirmation_test;
GRANT INSERT (facility_id, reservation_id, user_id, reservation_status, create_key, refund_key, currency, total_minor, expires_at, created_at, state, session_id, payment_id, paid_at), SELECT (facility_id, reservation_id), UPDATE (payment_id, paid_at) ON public.checkout_attempts TO sauna_confirmation_test;
GRANT INSERT (event_id, facility_id, reservation_id, session_id, event_type, paid, payment_id) ON public.checkout_event_receipts TO sauna_confirmation_test;
GRANT INSERT (facility_id, reservation_id, kind, event_id, session_id, payment_id, currency, total_minor, created_at, expires_at, paid_at, reservation_status) ON public.checkout_confirmation_history TO sauna_confirmation_test;
COMMIT;
SQL
if psql_cmd sauna_confirmation_test sauna_ci_dev -c 'SELECT current_user' > "$run_dir/confirmation-denial.log" 2>&1; then
    exit 1
fi
grep -Fq 'pg_hba.conf rejects connection' "$run_dir/confirmation-denial.log"
[[ -s "$run_dir/db/tests/016_confirmation_permissions.sql" && -s "$run_dir/db/tests/017_confirmation_history.sql" ]]
[[ -s "$run_dir/db/tests/018_reservation_cancellation_terms.sql" ]]
[[ -s "$run_dir/db/tests/019_cancellation_permissions.sql" ]]
[[ -s "$run_dir/db/tests/020_cancellation_roles.sql" ]]
[[ -s "$run_dir/db/tests/021_workspace_link_intents.sql" ]]
[[ -s "$run_dir/db/tests/022_inventory_block_records.sql" ]]
[[ -s "$run_dir/db/tests/023_product_price_changes.sql" ]]
[[ -s "$run_dir/db/tests/024_product_schedule.sql" ]]
[[ -s "$run_dir/db/tests/025_product_settings_changes.sql" ]]
[[ -s "$run_dir/db/tests/026_staff_shifts.sql" ]]
[[ -s "$run_dir/db/tests/027_booking_messages.sql" ]]
availability_tables='public.product_sales_rules, public.product_openings, public.inventory_blocks'
restore_availability='
GRANT INSERT, SELECT ON public.product_sales_rules, public.product_openings TO sauna_app;
GRANT DELETE ON public.product_openings TO sauna_app;
GRANT UPDATE (slot_minutes, check_in_minute, check_out_minute) ON public.product_sales_rules TO sauna_app;
GRANT UPDATE (opens_at, closes_at) ON public.product_openings TO sauna_app;
GRANT INSERT (facility_id, id, resource_id, starts_at, ends_at), UPDATE (released_at) ON public.inventory_blocks TO sauna_app;'
count=0
for file in "$run_dir"/db/tests/*.sql; do
    [[ -f $file && ! -L $file ]]
    if [[ ${file##*/} == 008_availability.sql ]]; then
        # Only this rollback fixture needs to move availability inputs between facilities and kinds.
        psql_cmd sauna_admin sauna_atlas_replay -c "GRANT INSERT,UPDATE ON $availability_tables TO sauna_app; GRANT UPDATE ON public.inventory_hold_expirations TO sauna_app" > /dev/null
    fi
    if [[ ${file##*/} == 018_reservation_cancellation_terms.sql ]]; then
        # The app must not gain policy-writing privileges to test references.
        psql_cmd sauna_admin sauna_atlas_replay <<'SQL' > /dev/null
BEGIN;
INSERT INTO public.facilities(id, name, time_zone)
VALUES ('01800000-0000-4000-8000-000000000001', 'Synthetic policy', 'Asia/Tokyo');
INSERT INTO public.facility_cancellation_policies VALUES
    ('01800000-0000-4000-8000-000000000001', '2020-01-01T00:00:00Z', 'before_start', 'manual_review'),
    ('01800000-0000-4000-8000-000000000001', '2099-01-01T00:00:00Z', 'manual_review', 'full_refund');
COMMIT;
SQL
    fi
    if [[ ${file##*/} == 017_confirmation_history.sql ]]; then
        psql_cmd sauna_confirmation_test sauna_atlas_replay --file="$file" > "$run_dir/confirmation-test.log" 2>&1
    else
        psql_cmd sauna_app sauna_atlas_replay --file="$file" > "$run_dir/app-test.log" 2>&1
    fi
    if [[ ${file##*/} == 008_availability.sql ]]; then
        psql_cmd sauna_admin sauna_atlas_replay -c "REVOKE INSERT,UPDATE ON $availability_tables FROM sauna_app; REVOKE UPDATE ON public.inventory_hold_expirations FROM sauna_app" > /dev/null
        # Revoking the table privileges also drops the narrower column grants.
        psql_cmd sauna_admin sauna_atlas_replay -c "$restore_availability" > /dev/null
    fi
    if [[ ${file##*/} == 018_reservation_cancellation_terms.sql ]]; then
        psql_cmd sauna_admin sauna_atlas_replay <<'SQL' > /dev/null
BEGIN;
DELETE FROM public.facility_cancellation_policies WHERE facility_id='01800000-0000-4000-8000-000000000001';
DELETE FROM public.facilities WHERE id='01800000-0000-4000-8000-000000000001';
COMMIT;
SQL
    fi
    count=$((count + 1))
done
[[ $count -gt 0 ]]
psql_cmd sauna_app sauna_atlas_replay <<'SQL' > /dev/null
DO $$
DECLARE input record;
BEGIN
    FOR input IN SELECT * FROM (VALUES
        ('public.product_sales_rules'::regclass, ARRAY['INSERT']),
        ('public.product_openings'::regclass, ARRAY['INSERT', 'DELETE']),
        ('public.inventory_blocks'::regclass, ARRAY[]::text[])
    ) AS v(name, allowed) LOOP
        IF NOT has_table_privilege(input.name, 'SELECT')
           OR ARRAY(SELECT p FROM unnest(ARRAY['INSERT', 'UPDATE', 'DELETE', 'TRUNCATE']) AS p
                    WHERE has_table_privilege(input.name, p)) <> input.allowed THEN
            RAISE EXCEPTION 'Unexpected table privileges for availability inputs';
        END IF;
    END LOOP;
END $$;
SQL
# Rolled-back fixture tests cannot leave synthetic business rows behind.
[[ $(psql_cmd sauna_admin sauna_atlas_replay -c 'SELECT (SELECT count(*) FROM public.facilities)+(SELECT count(*) FROM public.users)') == 0 ]]
# The next fixtures commit synthetic data for visibility across different logins.
/bin/bash "$run_dir/scripts/confirmation_replay.sh" "$run_dir"
assertion_sql=$(cat "$run_dir/db/assertion/003_verify.sql")
assertion_verified=$(psql_cmd sauna_admin sauna_atlas_replay --command="$assertion_sql")
[[ $assertion_verified == t ]]
# Run the actual retention SQL against three synthetic events after checking ownership refusal.
retention_file="$run_dir/audit-retention-apply.sql"
expect_retention_refusal() {
    if psql_cmd "$1" "$2" --file="$retention_file" > "$run_dir/retention-refusal.log" 2>&1; then
        return 1
    fi
    grep -Fq 'Refusing unowned audit sandbox database' "$run_dir/retention-refusal.log"
}
expect_retention_refusal sauna_admin sauna_audit_sandbox
psql_cmd sauna_admin sauna_audit_sandbox --command="COMMENT ON DATABASE sauna_audit_sandbox IS 'an-unexpected-marker'" > /dev/null
expect_retention_refusal sauna_admin sauna_audit_sandbox
psql_cmd sauna_admin sauna_atlas_replay --command="COMMENT ON DATABASE sauna_atlas_replay IS 'sauna-local-atlas-v1'" > /dev/null
expect_retention_refusal sauna_admin sauna_atlas_replay
psql_cmd sauna_admin sauna_audit_sandbox --file="$run_dir/audit-retention-marker.sql" > /dev/null
expect_retention_refusal sauna_admin sauna_atlas_replay
expect_retention_refusal sauna_app sauna_audit_sandbox
psql_cmd postgres postgres --command="ALTER DATABASE sauna_audit_sandbox OWNER TO postgres" > /dev/null
expect_retention_refusal sauna_admin sauna_audit_sandbox
psql_cmd postgres postgres --command="ALTER DATABASE sauna_audit_sandbox OWNER TO sauna_admin" > /dev/null
audit_target="postgres://sauna_admin@/sauna_audit_sandbox?host=$socket&sslmode=disable&search_path=public"
"$atlas" migrate apply --url "$audit_target" --dir "file://$run_dir/db/migrations" > "$run_dir/audit-apply.log" 2>&1
psql_cmd sauna_admin sauna_audit_sandbox <<'SQL' > /dev/null
INSERT INTO public.workspace_employment_revocation_audit (claim_token, facility_id, user_id, revoked_at)
SELECT ('46000000-0000-0000-0000-00000000000' || id)::uuid,
       facility,
       '46000000-0000-0000-0000-000000000005',
       statement_timestamp() - make_interval(days => age)
FROM (VALUES (4, 35, '46000000-0000-0000-0000-000000000006'::uuid),
             (2, 40, '46000000-0000-0000-0000-000000000006'::uuid),
             (3, 5,  '46000000-0000-0000-0000-000000000004'::uuid),
             (1, 60, '46000000-0000-0000-0000-000000000004'::uuid)) seed(id, age, facility);

CREATE SCHEMA audit_review;
REVOKE ALL ON SCHEMA audit_review FROM PUBLIC;
-- A caller-set value cannot define the facility boundary. The barrier keeps
-- caller predicates from receiving values outside the chosen facility.
CREATE VIEW audit_review.employment_revocations WITH (security_barrier = true) AS
SELECT claim_token, facility_id, user_id, revoked_at
FROM public.workspace_employment_revocation_audit
WHERE facility_id = '46000000-0000-0000-0000-000000000004'::uuid;
GRANT USAGE ON SCHEMA audit_review TO sauna_audit_reviewer;
GRANT SELECT ON audit_review.employment_revocations TO sauna_audit_reviewer;
SQL
audit_review() {
    psql_cmd sauna_audit_reviewer sauna_audit_sandbox "$@"
}
[[ $(audit_review -c "SELECT session_user=current_user AND current_user='sauna_audit_reviewer'") == t ]]
[[ $(audit_review -c "SELECT string_agg(right(claim_token::text, 1), ',' ORDER BY revoked_at) FROM audit_review.employment_revocations") == '1,3' ]]
[[ $(audit_review -c "SELECT count(*) FROM audit_review.employment_revocations WHERE facility_id='46000000-0000-0000-0000-000000000006'") == 0 ]]
[[ $(audit_review -c "SELECT string_agg(column_name, ',' ORDER BY ordinal_position)
    FROM information_schema.columns WHERE table_schema='audit_review' AND table_name='employment_revocations'") == 'claim_token,facility_id,user_id,revoked_at' ]]
expect_audit_review_denial() {
    if audit_review --set=VERBOSITY=verbose --command="$1" > "$run_dir/audit-review-denial.log" 2>&1; then
        return 1
    fi
    grep -Fq 'ERROR:  42501:' "$run_dir/audit-review-denial.log"
}
expect_audit_review_denial 'SELECT * FROM public.workspace_employment_revocation_audit'
expect_audit_review_denial 'INSERT INTO audit_review.employment_revocations DEFAULT VALUES'
expect_audit_review_denial 'UPDATE audit_review.employment_revocations SET revoked_at=statement_timestamp()'
expect_audit_review_denial 'DELETE FROM audit_review.employment_revocations'
expect_audit_review_denial 'DELETE FROM public.workspace_employment_revocation_audit'
expect_audit_review_denial 'SET ROLE sauna_admin'
expect_audit_review_denial 'SET ROLE sauna_app'
if psql_cmd sauna_audit_reviewer sauna_atlas_replay -c 'SELECT current_user' > "$run_dir/audit-review-connection.log" 2>&1; then
    exit 1
fi
grep -Fq 'pg_hba.conf rejects connection' "$run_dir/audit-review-connection.log"
printf 'Facility audit reviewer canaries passed: scoped SELECT and denied base table, writes, role changes, and replay connection\n'
retention_count() {
    psql_cmd sauna_admin sauna_audit_sandbox --quiet --file="$1"
}
audit_remaining() {
    psql_cmd sauna_admin sauna_audit_sandbox --command="SELECT string_agg(right(claim_token::text, 1), ',' ORDER BY revoked_at) FROM public.workspace_employment_revocation_audit"
}
[[ $(retention_count "$run_dir/audit-retention-preview.sql") == 1 && $(audit_remaining) == '1,2,4,3' ]]
# Hold the oldest row in another transaction until the first batch completes.
# The readiness marker must follow a successful row lock so this cannot pass
# because the retention batch ran before its competing transaction.
coproc AUDIT_LOCK {
    psql_cmd sauna_admin sauna_audit_sandbox --quiet > "$run_dir/audit-lock.log" 2>&1
}
audit_holder_pid=$AUDIT_LOCK_PID
audit_lock_input=${AUDIT_LOCK[1]}
cat >&"$audit_lock_input" <<'SQL'
BEGIN;
SET LOCAL statement_timeout = '5s';
SET LOCAL idle_in_transaction_session_timeout = '20s';
SELECT claim_token FROM public.workspace_employment_revocation_audit
ORDER BY revoked_at, claim_token LIMIT 1 FOR UPDATE \gset
\echo audit-lock-acquired
SQL
audit_lock_deadline=$((SECONDS + 5))
until grep -Fxq audit-lock-acquired "$run_dir/audit-lock.log"; do
    [[ $SECONDS -lt $audit_lock_deadline ]] && kill -0 "$audit_holder_pid" 2>/dev/null || exit 1
    sleep 0.05
done
[[ $(retention_count "$retention_file") == 1 && $(audit_remaining) == '1,4,3' ]]
printf 'ROLLBACK;\n\\q\n' >&"$audit_lock_input"
wait "$audit_holder_pid"
[[ $(retention_count "$retention_file") == 1 && $(audit_remaining) == '4,3' ]]
[[ $(retention_count "$retention_file") == 1 && $(audit_remaining) == 3 ]]
[[ $(retention_count "$retention_file") == 0 && $(audit_remaining) == 3 ]]
[[ $(psql_cmd sauna_admin sauna_atlas_replay --command="$verify_sql") == 1 ]]
[[ $(psql_cmd sauna_admin sauna_ci_dev --command="$verify_sql") == 1 ]]
printf 'PostgreSQL 18 peer replay passed: fresh apply, unchanged reapply journal, schema parity, retained drift detection, %s restricted-role SQL suites, guarded audit retention with a locked row\n' "$count"
