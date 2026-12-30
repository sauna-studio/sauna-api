#!/usr/bin/env python3
"""Run Swift tests against a fresh local PostgreSQL VM, preserving existing DBs."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import errno
import json
import os
from pathlib import Path
import platform
import re
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import uuid

import cancellation_database
import confirmation_database
import migration_ci
import postgresql_prerequisites as prerequisites
import worker_database
from pglast import parse_sql, enums

ROOT = Path(__file__).resolve().parents[1]
PORT = 55433
PORT_WAIT_SECONDS = 35
LABEL = 'studio.sauna.integration-db'
RESTRICTED_DATABASE = 'sauna_employment_worker_test'

BOOTSTRAP = r'''set -eu
umask 077
run_dir=$(mktemp -d /tmp/sauna-integration.XXXXXXXX)
cp /input/schema.sql "$run_dir/schema.sql"
cp /input/start.sh "$run_dir/start.sh"
cp /input/prerequisites-bootstrap.sql "$run_dir/prerequisites-bootstrap.sql"
cp /input/prerequisites-verify.sql "$run_dir/prerequisites-verify.sql"
cp /approved/app-password "$run_dir/app-password"
chmod 600 "$run_dir/app-password"
if [ "${2:-restricted}" = fixture ]; then
    cp /approved/assertion-password "$run_dir/assertion-password"
    chmod 600 "$run_dir/assertion-password"
    cp /input/001_grants.sql /input/002_verification.sql /input/003_verify.sql "$run_dir/"
fi
chown -R postgres:postgres "$run_dir"
exec gosu postgres env -i PATH=/usr/lib/postgresql/18/bin:/usr/local/bin:/usr/bin:/bin HOME="$run_dir" LANG=C.UTF-8 /bin/bash "$run_dir/start.sh" "$run_dir" "${1:-0.0.0.0}" "${2:-restricted}" "${3:-}"
'''

START = r'''set -euo pipefail
umask 077
run_dir=$1
listen=$2
audit=$3
run_id=${4:-}
case "$audit" in
  restricted) database=__RESTRICTED_DATABASE__; [[ -z $run_id ]] ;;
  fixture)
    database=sauna_atlas_replay
    [[ $run_id =~ ^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$ ]] ;;
  *) exit 1 ;;
esac
case "$listen" in
  0.0.0.0) cidr=0.0.0.0/0 ;;
  127.0.0.1) cidr=127.0.0.1/32 ;;
  *) exit 1 ;;
esac
cluster="$run_dir/cluster"
socket="$run_dir/socket"
mkdir -m 700 "$socket"
initdb --pgdata="$cluster" --auth-local=peer --auth-host=reject > "$run_dir/init.log" 2>&1
printf 'sauna_ci postgres sauna_admin\n' > "$cluster/pg_ident.conf"
printf 'local all postgres peer\nlocal all sauna_admin peer map=sauna_ci\n' > "$cluster/pg_hba.conf"
options="-c unix_socket_directories='$socket' -c unix_socket_permissions=0700 -c password_encryption=scram-sha-256 -c log_statement=none -c log_min_error_statement=panic -c log_error_verbosity=terse -c sauna.disposable_integration=on"
logins=sauna_app
if [[ -n $run_id ]]; then
    printf 'sauna_install postgres sauna_assertion_install\n' >> "$cluster/pg_ident.conf"
    printf 'local sauna_atlas_replay sauna_assertion_install peer map=sauna_install\n' >> "$cluster/pg_hba.conf"
    logins=sauna_app,sauna_assertion
    options="$options -c sauna.integration_run=$run_id"
fi
pg_ctl --pgdata="$cluster" --log="$run_dir/server.log" --options="-c listen_addresses='' $options" --wait start > /dev/null
trap 'pg_ctl --pgdata="$cluster" --mode=immediate --wait stop > /dev/null 2>&1 || true' EXIT
psql --no-password --no-psqlrc --host="$socket" --username=postgres --dbname=postgres --set=ON_ERROR_STOP=1 <<SQL > "$run_dir/setup.log" 2>&1
CREATE ROLE sauna_admin LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
CREATE ROLE sauna_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
CREATE DATABASE "$database" OWNER sauna_admin;
SQL
# Only fixed reviewed prerequisite SQL is staged; no data-defined superuser program.
bootstrap_sql=$(cat "$run_dir/prerequisites-bootstrap.sql")
verify_sql=$(cat "$run_dir/prerequisites-verify.sql")
psql --no-password --no-psqlrc --host="$socket" --username=postgres --dbname="$database" --set=ON_ERROR_STOP=1 --command="SET statement_timeout='10s';
$bootstrap_sql" > "$run_dir/prerequisites.log" 2>&1
[[ $(psql --no-password --no-psqlrc --host="$socket" --username=sauna_admin --dbname="$database" --set=ON_ERROR_STOP=1 --tuples-only --no-align --command="$verify_sql") == 1 ]]
psql --no-password --no-psqlrc --host="$socket" --username=postgres --dbname=postgres --set=ON_ERROR_STOP=1 --set=secret_file="$run_dir/app-password" <<'SQL' >> "$run_dir/setup.log" 2>&1
SELECT set_config('sauna.integration_password_file', :'secret_file', false);
DO $body$
DECLARE value text := rtrim(pg_read_file(current_setting('sauna.integration_password_file')), E'\n');
BEGIN
 IF value !~ '^[A-Za-z0-9_-]{48}$' THEN RAISE EXCEPTION 'Invalid approved password file'; END IF;
 EXECUTE format('ALTER ROLE sauna_app PASSWORD %L', value);
END;
$body$;
SQL
rm "$run_dir/app-password"
if [[ -n $run_id ]]; then
    psql -X -w -q -h "$socket" -U postgres -d postgres -v ON_ERROR_STOP=1 \
        -v secret_file="$run_dir/assertion-password" <<'SQL' >> "$run_dir/setup.log" 2>&1
CREATE ROLE sauna_assertion_owner NOLOGIN NOINHERIT;
CREATE ROLE sauna_assertion LOGIN NOINHERIT;
CREATE ROLE sauna_assertion_install LOGIN NOINHERIT;
GRANT sauna_assertion_owner TO sauna_assertion_install WITH INHERIT FALSE, SET TRUE, ADMIN FALSE;
SELECT set_config('sauna.integration_password_file', :'secret_file', false);
DO $body$
DECLARE value text := pg_read_file(current_setting('sauna.integration_password_file'));
BEGIN
 IF value !~ '^[A-Za-z0-9_-]{48}$' THEN RAISE EXCEPTION 'Invalid assertion password file'; END IF;
 EXECUTE format('ALTER ROLE sauna_assertion PASSWORD %L', value);
END;
$body$;
SQL
    rm "$run_dir/assertion-password"
fi
# Do not allow psql's single-backslash-command mode for candidate input.
schema_sql=$(cat "$run_dir/schema.sql")
psql --no-password --no-psqlrc --host="$socket" --username=sauna_admin --dbname="$database" --set=ON_ERROR_STOP=1 --command="SET statement_timeout='10s';
$schema_sql" > "$run_dir/schema.log" 2>&1
psql --no-password --no-psqlrc --host="$socket" --username=sauna_admin --dbname="$database" --set=ON_ERROR_STOP=1 <<'SQL' > "$run_dir/grants.log" 2>&1
BEGIN;
REVOKE CREATE ON SCHEMA public FROM PUBLIC, sauna_app;
GRANT USAGE ON SCHEMA public TO sauna_app;
GRANT SELECT,INSERT,UPDATE,DELETE ON ALL TABLES IN SCHEMA public TO sauna_app;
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
# Only disposable fixtures may edit operating hours, remove holds or inspect audit rows.
if [[ "$audit" == fixture ]]; then
    grants=$(cat "$run_dir/001_grants.sql")
    definitions=$(cat "$run_dir/002_verification.sql")
    verify=$(cat "$run_dir/003_verify.sql")
    permission_query() {
        psql -X -w -qAt -h "$socket" -U "$1" -d "$database" -v ON_ERROR_STOP=1 -c "SET statement_timeout='10s'; $2"
    }
    {
        permission_query sauna_admin "BEGIN;
            CREATE SCHEMA passkey_assertion;
            REVOKE ALL ON SCHEMA passkey_assertion FROM PUBLIC;
            GRANT CREATE ON SCHEMA passkey_assertion TO sauna_assertion_owner;
            $grants COMMIT;"
        permission_query sauna_assertion_install "BEGIN; SET LOCAL ROLE sauna_assertion_owner; $definitions COMMIT;"
        permission_query sauna_admin 'REVOKE CREATE ON SCHEMA passkey_assertion FROM sauna_assertion_owner'
        psql -X -w -q -h "$socket" -U postgres -d postgres -v ON_ERROR_STOP=1 -c '
            REVOKE sauna_assertion_owner FROM sauna_assertion_install;
            ALTER ROLE sauna_assertion_install NOLOGIN;'
        verified=$(permission_query sauna_admin "$verify")
        [[ $verified == t ]]
    } >> "$run_dir/grants.log" 2>&1
    psql --no-password --no-psqlrc --host="$socket" --username=sauna_admin --dbname="$database" --set=ON_ERROR_STOP=1 \
      --command='GRANT SELECT, DELETE ON public.workspace_employment_revocation_audit TO sauna_app;
                 GRANT DELETE ON public.webauthn_challenges, public.passkey_credentials TO sauna_app;
                 GRANT DELETE ON public.cart_quotes, public.cart_quote_items TO sauna_app;
                 GRANT UPDATE (issued_at, expires_at) ON public.cart_quotes TO sauna_app;
                 GRANT DELETE ON public.inventory_holds, public.inventory_hold_claims TO sauna_app;
                 GRANT DELETE ON public.reservation_holds, public.reservation_item_positions TO sauna_app;
                 GRANT UPDATE (payment_status) ON public.reservation_holds TO sauna_app;
                 GRANT INSERT, DELETE ON public.facility_cancellation_policies TO sauna_app;
                 GRANT DELETE ON public.reservation_cancellation_terms TO sauna_app;
                 GRANT UPDATE (created_at) ON public.reservations TO sauna_app;
                 GRANT DELETE ON public.checkout_attempts TO sauna_app;
                 GRANT DELETE ON public.checkout_completion_observations TO sauna_app;
                 GRANT DELETE ON public.checkout_refund_evidence TO sauna_app;
                 GRANT DELETE ON public.checkout_event_receipts TO sauna_app;
                 GRANT SELECT, DELETE ON public.checkout_refund_history TO sauna_app;
                 GRANT SELECT (facility_id), DELETE ON public.refund_bindings TO sauna_app;
                 GRANT UPDATE (created_at, expires_at) ON public.inventory_holds TO sauna_app;
                 GRANT UPDATE, DELETE ON public.inventory_hold_expirations TO sauna_app;
                 GRANT INSERT, UPDATE, DELETE ON public.product_sales_rules, public.product_openings,
                     public.inventory_blocks TO sauna_app;
                 GRANT DELETE ON public.inventory_block_registrations, public.inventory_block_releases, public.product_price_changes TO sauna_app;
                 GRANT DELETE ON public.facility_staff_names, public.staff_shifts, public.staff_shift_changes TO sauna_app;
                 GRANT DELETE ON public.booking_conversations, public.booking_messages TO sauna_app;
                 GRANT DELETE ON public.product_schedule_changes, public.product_rule_changes, public.product_day_changes,
                     public.product_settings_changes TO sauna_app;' >> "$run_dir/grants.log" 2>&1
fi
[[ $(psql --no-password --no-psqlrc --host="$socket" --username=sauna_admin --dbname="$database" --set=ON_ERROR_STOP=1 --tuples-only --no-align --command="$verify_sql") == 1 ]]
# Keep TCP closed until object privileges, installer revocation and file removal have completed.
printf 'sauna_ci postgres sauna_admin\n' > "$cluster/pg_ident.conf"
printf 'local all postgres peer\nlocal all sauna_admin peer map=sauna_ci\nhost %s %s %s scram-sha-256\nhost all all 0.0.0.0/0 reject\nhost all all ::0/0 reject\n' "$database" "$logins" "$cidr" > "$cluster/pg_hba.conf"
pg_ctl --pgdata="$cluster" --mode=fast --log="$run_dir/server.log" --options="-c listen_addresses='$listen' $options" --wait restart > /dev/null
verified=$(psql -X -w -qAt -h "$socket" -U postgres -d postgres -v ON_ERROR_STOP=1 -c "
    SELECT current_setting('listen_addresses')='$listen' AND current_setting('data_directory')='$cluster'
        AND coalesce(current_setting('sauna.integration_run',true),'')='$run_id'
        AND count(*) FILTER (WHERE error IS NOT NULL)=0
        AND count(*) FILTER (WHERE type <> 'local' AND auth_method <> 'reject')=1
        AND count(*) FILTER (WHERE type='host' AND auth_method='scram-sha-256'
            AND database=ARRAY['$database'] AND user_name=string_to_array('$logins',','))=1
        AND NOT EXISTS (SELECT 1 FROM pg_roles r WHERE rolname='sauna_assertion_install'
            AND (rolcanlogin OR EXISTS (SELECT 1 FROM pg_auth_members WHERE r.oid IN (roleid,member))))
        AND NOT EXISTS (SELECT 1 FROM pg_stat_activity WHERE usename='sauna_assertion_install')
    FROM pg_hba_file_rules")
[[ $verified == t ]]
touch /tmp/sauna-integration-ready
while sleep 30; do :; done
'''.replace('__RESTRICTED_DATABASE__', RESTRICTED_DATABASE)


def command(args, timeout=30):
    result = subprocess.run(args, cwd=ROOT, capture_output=True, text=True, timeout=timeout)
    if result.returncode:
        raise RuntimeError('Integration DB command failed; raw diagnostics suppressed')
    return result.stdout


def approved_password():
    common = Path(command(['git', 'rev-parse', '--git-common-dir']).strip())
    if not common.is_absolute():
        common = ROOT / common
    base = common.resolve().parent / '.local'
    for directory in [base, base / 'secrets']:
        info = directory.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
            raise RuntimeError('Approved private credential directory is required')
    path = base / 'secrets/postgres-app-password'
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o600 or info.st_size not in (48, 49):
        raise RuntimeError('Approved owner-only local app password file is required')
    return path


def stage_password(source, destination):
    # Apple file sharing accepts directories. Never mount the parent secrets
    # directory: it also contains an administrator credential.
    fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, 'rb') as reader:
        info = os.fstat(reader.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o600 or info.st_size not in (48, 49):
            raise RuntimeError('Credential file changed before staging')
        out = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(out, 'wb') as writer:
            writer.write(reader.read(64))


def ensure_port_free():
    # After a server-side close, a plain bind remained busy for ~30 s on
    # macOS (#111). Reuse options could mask an unrelated listener.
    start = time.monotonic()
    deadline = start + PORT_WAIT_SECONDS
    announced = False
    while True:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            try:
                probe.bind(('127.0.0.1', PORT))
            except OSError as error:
                if error.errno != errno.EADDRINUSE:
                    raise
            else:
                if time.monotonic() < deadline:
                    return
                break
        now = time.monotonic()
        if now >= deadline:
            break
        if not announced and now - start >= 2:
            print(f'Waiting for loopback port {PORT} (EADDRINUSE, {PORT_WAIT_SECONDS}s total limit)',
                  file=sys.stderr, flush=True)
            announced = True
        time.sleep(min(0.5 if announced else 0.1, deadline - now))
        if time.monotonic() >= deadline:
            break
    raise RuntimeError('Integration port check timed out; no listener was stopped')


def validate_schema(content):
    try:
        statements = parse_sql(content.decode('utf-8'))
    except Exception:
        raise RuntimeError('Candidate schema must contain PostgreSQL DDL only') from None
    if not statements:
        raise RuntimeError('Candidate schema cannot be empty')
    for statement in statements:
        node = statement.stmt
        kind = type(node).__name__
        if kind == 'AlterTableStmt':
            if not all(cmd.subtype == enums.AlterTableType.AT_AddConstraint for cmd in node.cmds):
                raise RuntimeError('Schema alteration requires a reviewed policy extension')
        elif kind not in {'CreateStmt', 'IndexStmt'}:
            raise RuntimeError('Schema statement requires a reviewed policy extension')


def cleanup(name, owner):
    def exists():
        return name in command(['container', 'list', '--all', '--quiet']).splitlines()

    if not exists():
        return
    # --rm can finish between the list and either operation. Only a fresh
    # inventory can distinguish that race from a real cleanup failure (#111).
    try:
        inspection = command(['container', 'inspect', name])
    except RuntimeError:
        if exists():
            raise
        return
    items = json.loads(inspection)
    if not isinstance(items, list) or len(items) != 1 or not isinstance(items[0], dict):
        raise RuntimeError('Unexpected integration container metadata')
    config = items[0].get('configuration')
    if (not isinstance(config, dict) or config.get('id') != name
            or not isinstance(config.get('labels'), dict) or config['labels'].get(LABEL) != owner):
        raise RuntimeError('Refusing to remove a foreign integration container')
    try:
        command(['container', 'delete', '--force', name])
    except RuntimeError:
        if exists():
            raise


# Apple container's first clock correction can put a newly issued session
# in the future (#111, apple/containerization#1019). Elapsed time alone
# cannot establish that the guest clock changed.
WAIT_FOR_CLOCK_STEP = r'''use strict;
use warnings;
use Errno qw(ECANCELED);
use Time::HiRes qw(CLOCK_REALTIME);
require 'syscall.ph';
use constant TFD_TIMER_ABSTIME => 1;
use constant TFD_TIMER_CANCEL_ON_SET => 2;

die unless length(pack('l!', 0)) == 8;
my $timer = syscall(&SYS_timerfd_create, CLOCK_REALTIME, 0);
die if $timer < 0;
open(my $handle, '<&=', $timer) or die;
my $spec = pack('l!4', 0, 0, time() + 120, 0);
my $flags = TFD_TIMER_ABSTIME | TFD_TIMER_CANCEL_ON_SET;
die unless syscall(&SYS_timerfd_settime, $timer, $flags, $spec, 0) == 0;
my $ready = '';
vec($ready, $timer, 1) = 1;
die unless select($ready, undef, undef, 40) == 1;
my $bytes = sysread($handle, my $value, 8);
die if defined($bytes) || $! != ECANCELED;
print "clock stepped\n";
'''


# Visibility of wait_event varies by role. A transaction-ID lock can have no
# database OID, so scope waits by the connected backend before counting them.
SAMPLE = r'''set -euo pipefail
sockets=(/tmp/sauna-integration.*/socket)
[[ ${#sockets[@]} == 1 && -S "${sockets[0]}/.s.PGSQL.5432" ]]
exec env -i PGOPTIONS='-c default_transaction_read_only=on -c statement_timeout=2000' \
    /usr/lib/postgresql/18/bin/psql -X -w -Atq -v ON_ERROR_STOP=1 -h "${sockets[0]}" -U sauna_admin -d "$1" <<'SQL'
SELECT (extract(epoch FROM clock_timestamp()) * 1000000)::bigint,
       count(DISTINCT a.pid), count(DISTINCT l.pid), current_setting('max_connections')
FROM pg_stat_activity a LEFT JOIN pg_locks l ON l.pid = a.pid AND NOT l.granted
WHERE a.datname = current_database() AND a.usename IN ('sauna_app','sauna_assertion');
SQL
'''

FAILURES = (RuntimeError, OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError, KeyboardInterrupt)


@contextmanager
def phase(mode, stage):
    try:
        yield
    except FAILURES:
        print(f'Local integration failed ({mode}, {stage})', file=sys.stderr, flush=True)
        raise


def sample_database(name, database, stop):
    observations = backwards = max_backwards_us = peak = waiting = 0
    previous = None
    try:
        while True:
            sample = command(['container', 'exec', '--user', 'postgres', name,
                              '/bin/bash', '-c', SAMPLE, 'observe', database], timeout=6)
            if not re.fullmatch(r'[0-9]{1,19}(?:\|[0-9]{1,6}){3}\n?', sample):
                raise RuntimeError('Unexpected integration sample')
            now, connections, blocked, limit = map(int, sample.split('|'))
            if not 0 <= blocked <= connections < limit:
                raise RuntimeError('Invalid integration counters')
            last_limit = limit
            observations += 1
            if previous is not None and now < previous:
                backwards += 1
                max_backwards_us = max(max_backwards_us, previous - now)
            previous = now
            peak = max(peak, connections)
            waiting = max(waiting, blocked)
            if stop.wait(0.25):
                break
    finally:
        if observations:
            print(f'PostgreSQL samples={observations} backwards={backwards} '
                  f'max_backwards_ms={(max_backwards_us + 999) // 1000} '
                  f'peak_connections={peak} peak_lock_waiters={waiting} max_connections={last_limit}', flush=True)


def run_swift(args, env, name, mode, observe):
    def run():
        with phase(mode, 'Swift tests'):
            status = subprocess.run(args, cwd=ROOT, env=env, timeout=1200).returncode
        if status:
            print(f'Local integration failed ({mode}, Swift tests)', file=sys.stderr, flush=True)
        return status

    if not observe:
        return run()

    stop = threading.Event()

    def observe_database():
        try:
            sample_database(name, env['PGDATABASE'], stop)
        except FAILURES:
            print(f'Local integration failed ({mode}, observation)', file=sys.stderr, flush=True)
            return False
        return True

    with ThreadPoolExecutor(max_workers=1) as executor:
        try:
            with phase(mode, 'observation'):
                monitor = executor.submit(observe_database)
            status = run()
        finally:
            stop.set()
        observed = monitor.result()
        return status or int(not observed)


def run_tests(scratch=None, test_filter=None, restrict_employment_audit=False, observe=False,
              confirmation_worker=False, cancellation_worker=False):
    isolated = confirmation_worker or cancellation_worker
    if isolated and (test_filter is not None or restrict_employment_audit or observe or
                     (confirmation_worker and cancellation_worker)):
        raise RuntimeError('Worker tests require an isolated run')
    mode = 'restricted' if restrict_employment_audit else 'fixture'
    if isolated:
        mode = 'cancellation' if cancellation_worker else 'worker'
    with phase(mode, 'platform'):
        if platform.system() != 'Darwin':
            raise RuntimeError('Local integration tests require Apple container on macOS')
    with phase(mode, 'port check'):
        ensure_port_free()
    with phase(mode, 'input validation'):
        snapshot = migration_ci.validated_inputs()
        validate_schema(snapshot['db/schema.sql'])
        prerequisites.validate_manifest(snapshot.get('db/postgresql-prerequisites.json'))
    if not isolated:
        with phase(mode, 'credential check'):
            password = approved_password()
    owner = str(uuid.uuid4())
    name = 'sauna-integration-db-' + owner
    with tempfile.TemporaryDirectory(prefix='sauna-integration-db-') as temporary:
        with phase(mode, 'fixture staging'):
            directory = Path(temporary)
            directory.chmod(0o700)
            public = directory / 'public'
            private = directory / 'credential'
            public.mkdir(mode=0o700)
            private.mkdir(mode=0o700)
            (public / 'schema.sql').write_bytes(snapshot['db/schema.sql'])
            (public / 'prerequisites-bootstrap.sql').write_text(prerequisites.BOOTSTRAP_SQL)
            (public / 'prerequisites-verify.sql').write_text(prerequisites.VERIFY_SQL)
            if isolated:
                fixture = cancellation_database if cancellation_worker else confirmation_database
                for relative in (cancellation_database.INPUTS if cancellation_worker else migration_ci.CONFIRMATION_INPUTS):
                    destination = public / relative
                    destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                    destination.write_bytes(snapshot[relative])
                (public / 'start.sh').write_text(fixture.START)
                bootstrap = [fixture.BOOTSTRAP, 'integration-db', '0.0.0.0', mode, owner]
                if cancellation_worker:
                    customer = worker_database.create_password(directory, 'customer-password')
                    cancellation = worker_database.create_password(directory, 'cancellation-password')
                    dispatch = worker_database.create_password(directory, 'dispatch-password')
                    release = worker_database.create_password(directory, 'release-password')
                    delivery = worker_database.create_password(directory, 'delivery-password')
                    sessions, digests = cancellation_database.create_sessions(directory, private)
                    credentials = [(source, private / source.name)
                                   for source in (customer, cancellation, dispatch, release, delivery)]
                else:
                    password = confirmation_database.create_password(directory)
                    credentials = [(password, private / 'worker-password')]
            else:
                (public / 'start.sh').write_text(START)
                bootstrap = [BOOTSTRAP, 'integration-db', '0.0.0.0', mode]
                credentials = [(password, private / 'app-password')]
                if mode == 'fixture':
                    for relative in migration_ci.ASSERTION_SQL:
                        (public / Path(relative).name).write_bytes(snapshot[relative])
                    assertion = worker_database.create_password(directory, 'assertion-password')
                    credentials.append((assertion, private / 'assertion-password'))
                    bootstrap.append(owner)
            for source, staged in credentials:
                stage_password(source, staged)
        try:
            with phase(mode, 'VM startup'):
                command(['container', 'run', '--detach', '--rm', '--name', name,
                         '--label', LABEL + '=' + owner, '--read-only', '--tmpfs', '/tmp',
                         '--cpus', '2', '--memory', '768M', '--no-dns',
                         '--publish', f'127.0.0.1:{PORT}:5432', '--entrypoint', '/bin/sh',
                         '--mount', f'type=bind,source={public},target=/input,readonly',
                         '--mount', f'type=bind,source={private},target=/approved,readonly',
                         migration_ci.IMAGE, '-c', *bootstrap], timeout=60)
            with phase(mode, 'database readiness'):
                deadline = time.monotonic() + 40
                while True:
                    ready = subprocess.run(['container', 'exec', '--user', 'postgres', name,
                                            '/usr/bin/test', '-f', '/tmp/sauna-integration-ready'],
                                           capture_output=True, timeout=10)
                    if ready.returncode == 0:
                        break
                    if time.monotonic() > deadline:
                        raise RuntimeError('Fresh integration database did not become ready; logs remain private')
                    time.sleep(0.5)
            with phase(mode, 'staged file removal'):
                for _, staged in credentials:
                    staged.unlink()
                if cancellation_worker:
                    digests.unlink()
            with phase(mode, 'guest clock change'):
                print('Waiting for the disposable VM clock to change before starting Swift tests', flush=True)
                result = command(['container', 'exec', '--user', 'postgres', name,
                                  '/usr/bin/env', '-i', '/usr/bin/perl', '-e', WAIT_FOR_CLOCK_STEP], timeout=50)
                if result != 'clock stepped\n':
                    raise RuntimeError('Guest clock change was not confirmed')
            args = ['xcrun', 'swift', 'test', '--force-resolved-versions']
            if scratch:
                args += ['--scratch-path', scratch]
            if confirmation_worker:
                with phase(mode, 'Swift tests'):
                    return confirmation_database.run_swift(args, ROOT, password, owner)
            if cancellation_worker:
                with phase(mode, 'Swift tests'):
                    return cancellation_database.run_swift(args, ROOT, customer, cancellation, dispatch,
                                                           release, delivery, sessions, owner)
            env = {key: value for key, value in os.environ.items()
                   if not key.startswith(('SAUNA_', 'PG'))}
            env.update(PGHOST='127.0.0.1', PGPORT=str(PORT), PGUSER='sauna_app',
                       PGDATABASE=RESTRICTED_DATABASE if restrict_employment_audit else 'sauna_atlas_replay',
                       PGPASSWORD_FILE=str(password))
            if mode == 'fixture':
                env.update(SAUNA_ASSERTION_PASSWORD_FILE=str(assertion), SAUNA_ASSERTION_RUN_ID=owner)
            if test_filter:
                args += ['--filter', test_filter]
            print('Swift tests use a new owned PostgreSQL VM on loopback:55433; existing DBs are unchanged', flush=True)
            return run_swift(args, env, name, mode, observe)
        finally:
            with phase(mode, 'VM cleanup'):
                cleanup(name, owner)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--scratch-path')
    parser.add_argument('--filter')
    parser.add_argument('--observe', action='store_true', help='Sample aggregate counts in the disposable database')
    parser.add_argument('--restrict-employment-audit', action='store_true',
                        help='Use INSERT-only audit privileges instead of Swift fixture privileges')
    workers = parser.add_mutually_exclusive_group()
    workers.add_argument('--confirmation-worker', action='store_true',
                         help='Run only the isolated facility confirmation role tests')
    workers.add_argument('--cancellation-worker', action='store_true',
                         help='Run only the isolated customer and cancellation role tests')
    args = parser.parse_args()
    if ((args.confirmation_worker or args.cancellation_worker)
            and (args.filter is not None or args.restrict_employment_audit or args.observe)):
        parser.error('Worker tests cannot be combined with --filter, --restrict-employment-audit or --observe')
    if args.restrict_employment_audit and args.filter is None:
        args.filter = 'executableStartsSyntheticEmploymentWorkerAndExitsWithSIGTERM'
    def terminate(_signal, _frame):
        raise KeyboardInterrupt()
    signal.signal(signal.SIGTERM, terminate)
    return run_tests(args.scratch_path, args.filter, args.restrict_employment_audit, args.observe,
                     args.confirmation_worker, args.cancellation_worker)


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except FAILURES:
        raise SystemExit('Local integration test failed; credential-bearing diagnostics suppressed') from None
