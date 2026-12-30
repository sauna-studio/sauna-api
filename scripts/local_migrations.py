#!/usr/bin/env python3
"""Atlas Community workflow for owned local PostgreSQL only; never logs credentials."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

import local_postgres as db
from pglast import parse_sql, enums

ROOT = Path(__file__).resolve().parents[1]
ATLAS = ROOT.parent / '.tools/atlas/atlas'
MIGRATIONS = ROOT / 'db/migrations'
# A general DROP or ADD COLUMN rule would also admit unrelated changes.
# Pin the reviewed checkout CHECK replacement (#153), receipt origin (#177)
# and the facility's decision on a cancellation (#258).
REVIEWED_ALTERS = {
    '20261219100012': ('20261219100012_verified_checkout_confirmation.sql',
                       '0a78ba8bc475626fb656a289af7556f2bb8d4e4629e5a75f4d23f83f3fee44ca'),
    '20261219123305': ('20261219123305_recovered_checkout_event.sql',
                       '261d4ffcba51f8452358c5137f11f003e4b7b0727d3437b08f8a3e44a14f33b9'),
    '20261228055204': ('20261228055204_facility_cancellations.sql',
                       '59772560e529a7d7d1517719b0c3cbdcbdc55120f260f850c87415a9015f02d6'),
}
MARKER = 'sauna-local-atlas-v1'
SCRATCH = {'sauna_atlas_dev', 'sauna_atlas_replay'}
AVAILABILITY_TABLES = ('product_sales_rules', 'product_openings')
BLOCK_TABLES = ('inventory_blocks', 'inventory_block_registrations', 'inventory_block_releases')
HOLD_TABLES = ('inventory_holds', 'inventory_hold_claims', 'inventory_hold_expirations')
PRICE_TABLES = ('product_price_changes',)
STAFF_TABLES = ('facility_staff_names', 'staff_shifts', 'staff_shift_changes')
MESSAGE_TABLES = ('booking_conversations', 'booking_messages')
SETTINGS_TABLES = ('product_settings_changes',)
SCHEDULE_TABLES = ('product_schedule_changes', 'product_rule_changes', 'product_day_changes')
QUOTE_TABLES = ('cart_quotes', 'cart_quote_items')
RESERVATION_LINKS = ('reservation_holds', 'reservation_item_positions')
CANCELLATION_HISTORY = ('reservation_cancellations', 'cancellation_refund_starts',
                        'cancellation_refund_results', 'cancellation_inventory_releases', 'cancellation_request_roles',
                        'cancellation_claim_snapshots', 'cancellation_release_roles',
                        'cancellation_refund_roles', 'cancellation_refund_targets',
                        'cancellation_refund_dispatches', 'cancellation_refund_stops', 'cancellation_refund_resolutions',
                        'cancellation_release_decisions', 'cancellation_decided_releases', 'cancellation_refund_checks')
CANCELLATION_TABLES = ('facility_cancellation_policies', 'reservation_cancellation_terms')
CHECKOUT_TABLES = ('checkout_attempts', 'checkout_completion_observations', 'checkout_event_receipts',
                   'checkout_refund_evidence', 'checkout_refund_history', 'checkout_confirmation_history',
                   'checkout_confirmation_roles', 'refund_bindings')
PASSKEY_TABLES = ('webauthn_challenges', 'passkey_credentials', 'passkey_request_windows')
WORKSPACE_LINK_TABLES = ('workspace_link_intents', 'workspace_link_consumptions',
                         'workspace_link_authorizations', 'workspace_link_handoffs')
TABLES = WORKSPACE_LINK_TABLES + PASSKEY_TABLES + AVAILABILITY_TABLES + BLOCK_TABLES + PRICE_TABLES + STAFF_TABLES + MESSAGE_TABLES + SCHEDULE_TABLES + SETTINGS_TABLES + QUOTE_TABLES + HOLD_TABLES + RESERVATION_LINKS + CANCELLATION_TABLES + CHECKOUT_TABLES + CANCELLATION_HISTORY + ('facilities', 'users', 'facility_memberships', 'products', 'reservations', 'reservation_items', 'passkey_accounts', 'passkey_registration_intents', 'auth_sessions', 'passkey_management_intents', 'product_offerings', 'inventory_resources', 'inventory_product_resources', 'inventory_claims', 'workspace_employment_rechecks', 'workspace_employment_revocation_audit')


def guard(base='HEAD', directory=MIGRATIONS):
    """Reject unreviewed DDL and changes to migration SQL in the trusted Git base."""
    listed = subprocess.check_output(['git', 'ls-tree', '-r', '--name-only', base, '--', 'db/migrations'], cwd=ROOT, text=True)
    old = {}
    for name in listed.splitlines():
        if name.endswith('.sql'):
            old[Path(name).name] = subprocess.check_output(['git', 'show', f'{base}:{name}'], cwd=ROOT)
    if directory.is_symlink():
        raise RuntimeError('Refusing symlinked migration directory')
    current = {}
    versions = set()
    for path in sorted(directory.glob('*.sql')):
        if path.is_symlink() or not re.fullmatch(r'[0-9]{14}_[a-z0-9_]+\.sql', path.name):
            raise RuntimeError('Invalid migration name or symlink')
        version = path.name[:14]
        if version in versions:
            raise RuntimeError('Duplicate migration version')
        versions.add(version)
        current[path.name] = path.read_bytes()
        reviewed = REVIEWED_ALTERS.get(version)
        if reviewed is not None and (path.name, hashlib.sha256(current[path.name]).hexdigest()) != reviewed:
            raise RuntimeError('Checkout migration differs from the reviewed version')
        try:
            statements = parse_sql(current[path.name].decode())
        except Exception:
            raise RuntimeError('Migration SQL could not be parsed') from None
        if not statements:
            raise RuntimeError('Empty migration is not allowed')
        for statement in statements:
            node = statement.stmt
            kind = type(node).__name__
            allowed = kind in {'CreateStmt', 'IndexStmt'}
            if kind == 'AlterTableStmt':
                allowed = reviewed is not None or all(
                    command.subtype == enums.AlterTableType.AT_AddConstraint for command in node.cmds)
            if not allowed:
                raise RuntimeError('Migration requires a separately reviewed policy extension: ' + kind)
    if not current:
        raise RuntimeError('No migration SQL found')
    for name, content in old.items():
        if current.get(name) != content:
            raise RuntimeError('Previously committed migration was modified or removed')
    if old and any(name[:14] <= max(old)[:14] for name in current.keys() - old.keys()):
        raise RuntimeError('New migrations must follow the trusted base versions')
    return len(current)


def prepare():
    db.owned()
    for name in sorted(SCRATCH):
        state = db.query(f"SELECT pg_get_userbyid(datdba)||'|'||coalesce(shobj_description(oid,'pg_database'),'') FROM pg_database WHERE datname='{name}';").strip()
        if not state:
            db.query(f'CREATE DATABASE {name} OWNER sauna_admin;')
            db.query(f"COMMENT ON DATABASE {name} IS '{MARKER}';")
        elif state != 'sauna_admin|' + MARKER:
            raise RuntimeError('Refusing unowned scratch database')


@contextmanager
def configuration(target='sauna_local'):
    if target not in {'sauna_local', 'sauna_atlas_replay'}:
        raise RuntimeError('Unexpected Atlas target')
    prepare()
    db.verify_directory()
    password = db.verify_file(db.DIRECTORY / db.FILES['admin'])
    def url(database):
        return f'postgres://sauna_admin:{password}@127.0.0.1:55432/{database}?sslmode=disable&search_path=public'
    # Private ephemeral config keeps URL/password out of process argv and environment.
    with tempfile.TemporaryDirectory(prefix='sauna-atlas-') as temporary:
        config = Path(temporary) / 'atlas.hcl'
        fd = os.open(config, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        values = {'url': url(target), 'dev': url('sauna_atlas_dev'), 'src': (ROOT / 'db/schema.sql').as_uri()}
        with os.fdopen(fd, 'w') as stream:
            stream.write('env "local" {\n')
            for key, value in values.items():
                stream.write(f'  {key} = {json.dumps(value)}\n')
            stream.write('  migration {\n    dir = '+json.dumps(MIGRATIONS.as_uri())+'\n  }\n}\n')
        yield config


def atlas(args, config):
    if not ATLAS.is_file():
        raise RuntimeError('Workspace-local Atlas Community installation is required')
    # Fixed executable version and digest, not a binary replaced elsewhere on PATH.
    if hashlib.sha256(ATLAS.read_bytes()).hexdigest() != '4e5ffdc10b2b4fd3a06074aba72848150907d5316cacad7b19bae6c6ae3db991':
        raise RuntimeError('Atlas Community executable checksum mismatch')
    result = subprocess.run([str(ATLAS), *args, '--config', config.as_uri(), '--env', 'local'], cwd=ROOT, capture_output=True, text=True, timeout=120)
    if result.returncode:
        raise RuntimeError('Atlas command failed; credential-bearing diagnostics suppressed')
    return result.stdout


REFUND_BINDING_STATE = """
SELECT to_regclass('public.checkout_attempts') IS NOT NULL,
       to_regclass('public.cancellation_refund_results') IS NOT NULL,
       to_regclass('public.refund_bindings') IS NOT NULL, count(*)
FROM pg_catalog.pg_constraint c
WHERE confrelid=to_regclass('public.refund_bindings') AND contype='f' AND convalidated AND conenforced
  AND NOT condeferrable AND confupdtype='a' AND confdeltype='a' AND confmatchtype='s'
  AND ((conname='checkout_refund_binding_fk' AND conrelid=to_regclass('public.checkout_attempts'))
    OR (conname='cancellation_refund_binding_fk' AND conrelid=to_regclass('public.cancellation_refund_results')))
  AND ARRAY(SELECT a.attname FROM unnest(c.conkey) WITH ORDINALITY k(num,position)
            JOIN pg_catalog.pg_attribute a ON a.attrelid=c.conrelid AND a.attnum=k.num
            ORDER BY k.position)=ARRAY['facility_id','reservation_id','refund_id']::name[]
  AND ARRAY(SELECT a.attname FROM unnest(c.confkey) WITH ORDINALITY k(num,position)
            JOIN pg_catalog.pg_attribute a ON a.attrelid=c.confrelid AND a.attnum=k.num
            ORDER BY k.position)=ARRAY['facility_id','reservation_id','refund_id']::name[];
"""


class RefundUpgradeRequired(RuntimeError):
    pass


def guard_refund_upgrade():
    # An all-at-once apply cannot transfer old refund IDs between the
    # two DDL versions. Writers must remain paused throughout the upgrade.
    from local_integration_db import validate_schema
    from migration_ci import validated_inputs
    # The trusted CI guard imports this module without the local tooling.
    # Only the explicit apply path needs the checked manifest and schema.
    validate_schema(validated_inputs()['db/schema.sql'])
    state = db.query(REFUND_BINDING_STATE).strip()
    if state in {'f|f|f|0', 't|t|t|2'}:
        return
    if state in {'t|f|f|0', 't|t|f|0'}:
        tables = ['checkout_attempts']
        if state == 't|t|f|0':
            tables.append('cancellation_refund_results')
        if all(db.query(f'SELECT EXISTS (SELECT FROM public.{name} WHERE refund_id IS NOT NULL);').strip() == 'f'
               for name in tables):
            return
    raise RefundUpgradeRequired('Review the staged refund transfer in docs/LOCAL_MIGRATIONS.md before applying')


def grant_app(database='sauna_local'):
    db.configure_role()
    audit = 'public.workspace_employment_revocation_audit'
    names = ', '.join('public.' + name for name in TABLES if name not in WORKSPACE_LINK_TABLES + PASSKEY_TABLES + AVAILABILITY_TABLES + BLOCK_TABLES + PRICE_TABLES + STAFF_TABLES + MESSAGE_TABLES + SCHEDULE_TABLES + SETTINGS_TABLES + QUOTE_TABLES + HOLD_TABLES + RESERVATION_LINKS + CANCELLATION_TABLES + CHECKOUT_TABLES + CANCELLATION_HISTORY and 'public.' + name != audit)
    quotes = ', '.join('public.' + name for name in QUOTE_TABLES)
    holds = ', '.join('public.' + name for name in HOLD_TABLES)
    links = ', '.join('public.' + name for name in RESERVATION_LINKS)
    db.query(f'''BEGIN;
REVOKE CREATE ON SCHEMA public FROM PUBLIC, sauna_app;
GRANT USAGE ON SCHEMA public TO sauna_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON {names} TO sauna_app;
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
REVOKE ALL ON {quotes} FROM PUBLIC, sauna_app;
GRANT SELECT, INSERT ON {quotes} TO sauna_app;
REVOKE ALL ON {holds} FROM PUBLIC, sauna_app;
GRANT SELECT, INSERT ON {holds} TO sauna_app;
GRANT UPDATE (state) ON public.inventory_holds TO sauna_app;
REVOKE ALL ON {links} FROM PUBLIC, sauna_app;
REVOKE ALL (payment_status) ON public.reservation_holds FROM PUBLIC, sauna_app;
GRANT SELECT, INSERT ON public.reservation_item_positions TO sauna_app;
GRANT SELECT ON public.reservation_holds TO sauna_app;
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
REVOKE ALL ON public.checkout_attempts FROM PUBLIC, sauna_app;
GRANT SELECT ON public.checkout_attempts TO sauna_app;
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
REVOKE ALL ON {audit} FROM PUBLIC, sauna_app;
REVOKE ALL (claim_token, facility_id, user_id, revoked_at) ON {audit} FROM PUBLIC, sauna_app;
GRANT INSERT (claim_token, facility_id, user_id) ON {audit} TO sauna_app;
COMMIT;''', database=database)


def check_drift(config):
    sql = atlas(['schema', 'diff', '--from', 'env://url', '--to', 'env://src', '--exclude', 'atlas_schema_revisions', '--format', '{{ sql . }}'], config)
    if sql.strip():
        raise RuntimeError('Schema drift detected; no automatic repair was applied')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['generate', 'guard', 'apply', 'verify', 'test'])
    parser.add_argument('--name', default='initial_schema')
    parser.add_argument('--base', default='HEAD', help='Trusted Git base for migration immutability (CI: PR base SHA)')
    args = parser.parse_args()
    if args.action == 'guard':
        count = guard(args.base)
        print(f'Migration policy/immutability verified: {count} files')
        return
    if args.action == 'generate':
        if not re.fullmatch(r'[a-z][a-z0-9_]{0,60}', args.name):
            raise RuntimeError('Invalid migration name')
        MIGRATIONS.mkdir(exist_ok=True, parents=True)
        with configuration() as config:
            atlas(['migrate', 'diff', args.name], config)
        guard(args.base)
        print('Atlas migration generated; review schema and SQL before apply')
        return
    if args.action == 'test':
        # The shared replay DB may be in use. Only the isolated VM may grant
        # fixture writes to the read-only availability tables.
        if not re.fullmatch(r'[0-9a-f]{40}', args.base) or args.base == '0' * 40:
            parser.error('test requires an explicit full trusted --base SHA for isolated replay')
        subprocess.run([sys.executable, str(ROOT / 'scripts/migration_ci.py'),
                        '--runtime', 'apple', '--base', args.base], cwd=ROOT, check=True)
        return
    guard(args.base)
    if args.action == 'apply':
        guard_refund_upgrade()
    with configuration() as config:
        atlas(['migrate', 'validate'], config)
        if args.action == 'apply':
            atlas(['migrate', 'apply'], config)
        check_drift(config)
        if args.action == 'apply':
            grant_app()
    print('Local migration integrity and schema parity verified')


if __name__ == '__main__':
    try:
        main()
    except RefundUpgradeRequired as error:
        raise SystemExit(str(error)) from None
    except (RuntimeError, OSError, ValueError, subprocess.SubprocessError):
        raise SystemExit('Local migration action failed. Credentials and raw diagnostics are suppressed.') from None
