import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
import unittest
from unittest.mock import patch

import local_integration_db as integration
import local_migrations as migrations
import local_postgres as db


RECOVERY_FILE = '20261219123305_recovered_checkout_event.sql'
RECOVERY_SQL = """-- Modify "checkout_event_receipts" table
ALTER TABLE "checkout_event_receipts" ADD CONSTRAINT "checkout_recovery_paid" CHECK ((NOT recovered) OR paid), ADD COLUMN "recovered" boolean NOT NULL DEFAULT false;
"""
DECISION_FILE = '20261228055204_facility_cancellations.sql'
DECISION_SQL = """-- Modify "reservation_cancellations" table
ALTER TABLE "reservation_cancellations" DROP CONSTRAINT "cancellation_price_valid", ADD CONSTRAINT "cancellation_price_valid" CHECK ((total_minor > 0) AND
CASE
    WHEN ((decided_by IS NOT NULL) OR (customer_rule = 'before_start'::text) OR ((first_use_at - accepted_at) >= '24:00:00'::interval)) THEN ((fee_minor = 0) AND (refund_minor = total_minor))
    ELSE ((fee_minor = total_minor) AND (refund_minor = 0))
END), ADD CONSTRAINT "cancellation_decision_valid" CHECK (((decided_by IS NULL) = (closure_reason IS NULL)) AND ((decided_by IS NULL) OR (decided_by <> user_id)) AND ((closure_reason IS NULL) OR (closure_reason = ANY (ARRAY['maintenance'::text, 'flood'::text, 'weather'::text, 'other'::text])))), ADD COLUMN "decided_by" uuid NULL, ADD COLUMN "closure_reason" text NULL, ADD CONSTRAINT "reservation_cancellations_decided_by_fkey" FOREIGN KEY ("decided_by") REFERENCES "users" ("id") ON UPDATE NO ACTION ON DELETE NO ACTION;
"""
CHECKOUT_FILE = '20261219100012_verified_checkout_confirmation.sql'
CHECKOUT_SQL = """-- Modify "checkout_attempts" table
ALTER TABLE "checkout_attempts" DROP CONSTRAINT "checkout_release_valid", ADD CONSTRAINT "checkout_release_valid" CHECK ((reservation_status = 'pending_payment'::text) OR ((reservation_status = 'confirmed'::text) AND (state = 'paid_on_time'::text)) OR ((reservation_status = 'expired'::text) AND (state = ANY (ARRAY['expired'::text, 'refunded'::text]))));
"""


class MigrationPolicyTests(unittest.TestCase):
    def run_guard(self, sql, old=None, filename='20261101010000_example.sql'):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            (directory / filename).write_text(sql)
            listed = '' if old is None else 'db/migrations/' + filename + '\n'
            effects = [listed] if old is None else [listed, old.encode()]
            with patch.object(migrations.subprocess, 'check_output', side_effect=effects):
                return migrations.guard(directory=directory)

    def test_additive_ddl_and_misleading_string_literal(self):
        self.assertEqual(self.run_guard("CREATE TABLE example (id uuid PRIMARY KEY, value text DEFAULT 'DROP TABLE'); CREATE INDEX example_value ON example(value);"), 1)

    def test_destructive_and_unknown_sql_fail_closed(self):
        for sql in ['DROP /* obfuscated */ TABLE example', 'TRUNCATE example',
                    'DELETE FROM example', 'ALTER TABLE example DROP COLUMN value',
                    "CREATE FUNCTION dangerous() RETURNS int LANGUAGE sql AS 'SELECT 1'",
                    'DO $$ BEGIN EXECUTE \'DROP TABLE example\'; END $$',
                    'CREATE TABLE safe(id int); DROP TABLE safe']:
            with self.subTest(sql=sql), self.assertRaises(RuntimeError):
                self.run_guard(sql)

    def test_invalid_sql_fails_closed(self):
        with self.assertRaises(RuntimeError):
            self.run_guard('this is not valid SQL;')

    def test_reviewed_recovery_preserves_prior_check_and_history(self):
        self.assertEqual(self.run_guard(RECOVERY_SQL, filename=RECOVERY_FILE), 1)
        self.assertEqual(self.run_guard(RECOVERY_SQL, old=RECOVERY_SQL, filename=RECOVERY_FILE), 1)
        with self.assertRaisesRegex(RuntimeError, 'modified or removed'):
            self.run_guard(RECOVERY_SQL, old='CREATE TABLE old (id int);', filename=RECOVERY_FILE)
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            (directory / CHECKOUT_FILE).write_text(CHECKOUT_SQL)
            (directory / RECOVERY_FILE).write_text(RECOVERY_SQL)
            listed = f'db/migrations/{CHECKOUT_FILE}\n'
            with patch.object(migrations.subprocess, 'check_output', side_effect=[listed, CHECKOUT_SQL.encode()]):
                self.assertEqual(migrations.guard(directory=directory), 2)
            later = '20261219123306_later.sql'
            (directory / later).write_text('CREATE TABLE later (id int);')
            effects = [listed + f'db/migrations/{later}\n', CHECKOUT_SQL.encode(), (directory / later).read_bytes()]
            with patch.object(migrations.subprocess, 'check_output', side_effect=effects), \
                    self.assertRaisesRegex(RuntimeError, 'follow the trusted base'):
                migrations.guard(directory=directory)

    def test_recovery_accepts_only_the_reviewed_name_version_and_bytes(self):
        for filename, sql in [
            ('20261219123305_other.sql', RECOVERY_SQL),
            ('20261219123305_other.sql', 'CREATE TABLE other (id int);'),
            ('20261219123306_recovered_checkout_event.sql', RECOVERY_SQL),
            (CHECKOUT_FILE, RECOVERY_SQL),
            (RECOVERY_FILE, CHECKOUT_SQL),
            ('20261219123306_other.sql', 'ALTER TABLE other ADD COLUMN recovered boolean;'),
        ]:
            with self.subTest(filename=filename, sql=sql), self.assertRaises(RuntimeError):
                self.run_guard(sql, filename=filename)
        for modified in [
            RECOVERY_SQL.replace('checkout_event_receipts', 'checkout_attempts'),
            RECOVERY_SQL.replace('DEFAULT false', 'DEFAULT true'),
            RECOVERY_SQL.replace(' NOT NULL', ''),
            RECOVERY_SQL.replace(' OR paid', ' OR NOT paid'),
            RECOVERY_SQL.replace('paid),', 'paid) NOT VALID,'),
            RECOVERY_SQL.replace('ADD CONSTRAINT "checkout_recovery_paid" CHECK ((NOT recovered) OR paid), ', ''),
            RECOVERY_SQL + 'CREATE TABLE other (id int);',
            RECOVERY_SQL + 'DROP TABLE checkout_attempts;',
            RECOVERY_SQL + '\n',
            RECOVERY_SQL.rstrip(),
            'CREATE TABLE other (id int);',
        ]:
            with self.subTest(sql=modified), self.assertRaises(RuntimeError):
                self.run_guard(modified, filename=RECOVERY_FILE)

    def test_facility_decision_accepts_only_the_reviewed_name_version_and_bytes(self):
        self.assertEqual(self.run_guard(DECISION_SQL, filename=DECISION_FILE), 1)
        self.assertEqual(self.run_guard(DECISION_SQL, old=DECISION_SQL, filename=DECISION_FILE), 1)
        with self.assertRaisesRegex(RuntimeError, 'modified or removed'):
            self.run_guard(DECISION_SQL, old='CREATE TABLE original (id int);', filename=DECISION_FILE)
        for filename, sql in [
            ('20261228055204_other.sql', DECISION_SQL),
            ('20261228055205_facility_cancellations.sql', DECISION_SQL),
            (RECOVERY_FILE, DECISION_SQL),
            (CHECKOUT_FILE, DECISION_SQL),
            (DECISION_FILE, RECOVERY_SQL),
            (DECISION_FILE, 'CREATE TABLE other (id int);'),
        ]:
            with self.subTest(filename=filename), self.assertRaises(RuntimeError):
                self.run_guard(sql, filename=filename)

    def test_facility_decision_rejects_weaker_rules(self):
        for old, new in [
            ('(decided_by IS NOT NULL) OR ', ''),
            ("'24:00:00'", "'01:00:00'"),
            ('(refund_minor = total_minor)', '(refund_minor <= total_minor)'),
            ('((decided_by IS NULL) = (closure_reason IS NULL)) AND ', ''),
            ('(decided_by <> user_id)', 'true'),
            ("'other'::text", "'other'::text, 'any'::text"),
            ('"decided_by" uuid NULL', '"decided_by" uuid NULL DEFAULT gen_random_uuid()'),
            ('ON DELETE NO ACTION', 'ON DELETE CASCADE'),
            ('ON DELETE NO ACTION;', 'ON DELETE NO ACTION NOT VALID;'),
            ('"reservation_cancellations" DROP', '"reservations" DROP'),
        ]:
            self.assertEqual(DECISION_SQL.count(old), 1, old)
            with self.subTest(old=old), self.assertRaisesRegex(RuntimeError, 'differs from the reviewed'):
                self.run_guard(DECISION_SQL.replace(old, new), filename=DECISION_FILE)
        for modified in [DECISION_SQL + '\n', DECISION_SQL.rstrip(), DECISION_SQL + 'DROP TABLE reservations;']:
            with self.assertRaises(RuntimeError):
                self.run_guard(modified, filename=DECISION_FILE)

    def test_reviewed_checkout_replacement_accepted_as_new_and_unchanged(self):
        self.assertEqual(self.run_guard(CHECKOUT_SQL, filename=CHECKOUT_FILE), 1)
        self.assertEqual(self.run_guard(CHECKOUT_SQL, old=CHECKOUT_SQL, filename=CHECKOUT_FILE), 1)
        with self.assertRaisesRegex(RuntimeError, 'modified or removed'):
            self.run_guard(CHECKOUT_SQL, old='CREATE TABLE original (id int);', filename=CHECKOUT_FILE)

    def test_reviewed_checkout_version_requires_exact_name_and_bytes(self):
        for filename in ['20261219100012_other.sql', '20261219100013_verified_checkout_confirmation.sql']:
            with self.subTest(filename=filename), self.assertRaises(RuntimeError):
                self.run_guard(CHECKOUT_SQL, filename=filename)
        for modified in [
            CHECKOUT_SQL.replace('checkout_attempts', 'reservations'),
            CHECKOUT_SQL.replace('checkout_release_valid', 'checkout_payment_valid'),
            CHECKOUT_SQL.replace('paid_on_time', 'payment_unresolved'),
            CHECKOUT_SQL.replace('", ADD', '" CASCADE, ADD'),
            CHECKOUT_SQL.replace(';', ' NOT VALID;'),
            CHECKOUT_SQL.replace(', ADD', '; ALTER TABLE "checkout_attempts" ADD'),
            CHECKOUT_SQL + 'CREATE TABLE extra (id int);',
            CHECKOUT_SQL + 'DROP TABLE reservations;',
            CHECKOUT_SQL + '\n',
            'CREATE TABLE other (id int);',
        ]:
            with self.subTest(modified=modified), self.assertRaises(RuntimeError):
                self.run_guard(modified, filename=CHECKOUT_FILE)
        with self.assertRaises(RuntimeError):
            self.run_guard('CREATE TABLE other (id int);', filename='20261219100012_other.sql')
        with self.assertRaisesRegex(RuntimeError, 'Invalid migration name'):
            self.run_guard('CREATE TABLE other (id int);', filename='２０２６１２１９１０００１２_other.sql')

    def test_reviewed_checkout_does_not_exempt_other_files_history_or_order(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            (directory / CHECKOUT_FILE).write_text(CHECKOUT_SQL)
            original = b'CREATE TABLE old(id int);'
            for name, sql, expected in [
                ('20261219100011_old.sql', None, 'modified or removed'),
                ('20261219100011_old.sql', original + b'\n', 'modified or removed'),
                ('20261219100013_later.sql', original, 'follow'),
            ]:
                with self.subTest(name=name, sql=sql):
                    if sql is not None:
                        (directory / name).write_bytes(sql)
                    with patch.object(migrations.subprocess, 'check_output', side_effect=['db/migrations/' + name + '\n', original]):
                        with self.assertRaisesRegex(RuntimeError, expected):
                            migrations.guard(directory=directory)
                    (directory / name).unlink(missing_ok=True)
            for name in ['20261219100011_before.sql', '20261219100013_after.sql']:
                (directory / name).write_text('ALTER TABLE reservations DROP COLUMN status;')
                with self.subTest(name=name), patch.object(migrations.subprocess, 'check_output', return_value=''):
                    with self.assertRaisesRegex(RuntimeError, 'policy extension'):
                        migrations.guard(directory=directory)
                (directory / name).unlink()

    def test_two_names_cannot_share_a_migration_version(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            earlier = '20261219100011_a.sql'
            original = b'CREATE TABLE a(id int);'
            (directory / earlier).write_bytes(original)
            (directory / '20261219100011_b.sql').write_text('CREATE TABLE b(id int);')
            for history in [[''], ['db/migrations/' + earlier + '\n', original]]:
                with self.subTest(history=history), patch.object(migrations.subprocess, 'check_output', side_effect=history):
                    with self.assertRaisesRegex(RuntimeError, 'version'):
                        migrations.guard(directory=directory)

    def test_rewritten_history_rejected_independently_of_checksum(self):
        # atlas.sum can be regenerated by an editor; Git baseline bytes cannot be
        # substituted by that checksum, even when both versions are additive SQL.
        with self.assertRaisesRegex(RuntimeError, 'modified or removed'):
            self.run_guard('CREATE TABLE example(id int, extra text);', old='CREATE TABLE example(id int);')

    def test_unchanged_committed_migration_accepted(self):
        sql = 'CREATE TABLE example(id int);'
        self.assertEqual(self.run_guard(sql, old=sql), 1)

    def test_removed_history_and_backdated_new_file_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            old_name = '20261102000000_old.sql'
            sql = b'CREATE TABLE old(id int);'
            with patch.object(migrations.subprocess, 'check_output', side_effect=['db/migrations/' + old_name + '\n', sql]):
                with self.assertRaises(RuntimeError):
                    migrations.guard(directory=directory)
            (directory / old_name).write_bytes(sql)
            (directory / '20261101000000_earlier.sql').write_text('CREATE TABLE earlier(id int);')
            with patch.object(migrations.subprocess, 'check_output', side_effect=['db/migrations/' + old_name + '\n', sql]):
                with self.assertRaisesRegex(RuntimeError, 'follow'):
                    migrations.guard(directory=directory)

    def test_foreign_scratch_database_is_rejected_without_modification(self):
        with patch.object(db, 'owned'), patch.object(db, 'query', return_value='someone_else|') as query:
            with self.assertRaisesRegex(RuntimeError, 'unowned'):
                migrations.prepare()
            self.assertEqual(query.call_count, 1)
            self.assertNotIn('DROP', query.call_args.args[0])

    def test_test_action_never_touches_the_shared_replay_database(self):
        base = 'a' * 40
        with patch.object(db, 'owned') as owned, patch.object(db, 'query') as query, \
             patch.object(migrations, 'grant_app') as grant, patch.object(migrations.subprocess, 'run') as run:
            for argv in [[], ['--base', 'HEAD'], ['--base', '0' * 40]]:
                with self.subTest(argv=argv), patch.object(sys, 'argv', ['local_migrations.py', 'test', *argv]), \
                     patch('sys.stderr'), self.assertRaises(SystemExit):
                    migrations.main()
            run.assert_not_called()
            with patch.object(sys, 'argv', ['local_migrations.py', 'test', '--base', base]):
                migrations.main()
            run.assert_called_once_with([sys.executable, str(migrations.ROOT / 'scripts/migration_ci.py'),
                                         '--runtime', 'apple', '--base', base], cwd=migrations.ROOT, check=True)
            owned.assert_not_called()
            grant.assert_not_called()
            query.assert_not_called()

    def test_apply_checks_manifest_and_schema_before_accessing_the_database(self):
        with patch.object(db, 'query') as query, patch.object(migrations, 'guard'), \
             patch.object(sys, 'argv', ['local_migrations.py', 'apply']), patch.object(migrations, 'configuration') as config:
            with patch.object(integration.migration_ci, 'validated_inputs', side_effect=RuntimeError('Invalid manifest')), \
                 self.assertRaisesRegex(RuntimeError, 'manifest'):
                migrations.main()
            with patch.object(integration.migration_ci, 'validated_inputs', return_value={'db/schema.sql': b'SELECT 1;'}), \
                 self.assertRaisesRegex(RuntimeError, 'Schema statement'):
                migrations.main()
            query.assert_not_called()
            config.assert_not_called()

    @patch.object(integration.migration_ci, 'validated_inputs', return_value={'db/schema.sql': b'CREATE TABLE sample(id int);'})
    def test_apply_refuses_existing_refunds_and_partial_upgrades_before_touching_atlas(self, _inputs):
        for responses in [['t|f|f|0', 't'], ['t|t|f|0', 'f', 't'],
                          ['t|t|t|0'], ['t|t|t|1'], [''], ['t|t|f|0', '']]:
            with self.subTest(state=responses), patch.object(db, 'query', side_effect=responses) as query, \
                 patch.object(sys, 'argv', ['local_migrations.py', 'apply']), patch.object(migrations, 'guard'), \
                 patch.object(migrations, 'configuration') as config, patch.object(migrations, 'grant_app') as grant, \
                 patch.object(migrations, 'atlas'), patch.object(migrations, 'check_drift'):
                with self.assertRaisesRegex(migrations.RefundUpgradeRequired, 'refund'):
                    migrations.main()
                config.assert_not_called()
                grant.assert_not_called()
                self.assertEqual(query.call_count, len(responses))
                self.assertTrue(all(call.args[0].lstrip().startswith('SELECT') for call in query.call_args_list))
                if len(responses) == 3:
                    self.assertIn('public.checkout_attempts WHERE refund_id IS NOT NULL', query.call_args_list[1].args[0])
                    self.assertIn('public.cancellation_refund_results WHERE refund_id IS NOT NULL', query.call_args.args[0])

    @patch.object(integration.migration_ci, 'validated_inputs', return_value={'db/schema.sql': b'CREATE TABLE sample(id int);'})
    def test_apply_accepts_no_old_refund_ids_or_both_verified_binding_constraints(self, _inputs):
        for responses in [['f|f|f|0'], ['t|f|f|0', 'f'], ['t|t|f|0', 'f', 'f'], ['t|t|t|2']]:
            with self.subTest(state=responses), patch.object(db, 'query', side_effect=responses) as query, \
                 patch.object(sys, 'argv', ['local_migrations.py', 'apply']), patch.object(migrations, 'guard'), \
                 patch.object(migrations, 'configuration'), patch.object(migrations, 'atlas') as atlas, patch('builtins.print'), \
                 patch.object(migrations, 'check_drift'), patch.object(migrations, 'grant_app') as grant:
                migrations.main()
                self.assertEqual(query.call_count, len(responses))
                self.assertEqual(atlas.call_args.args[0], ['migrate', 'apply'])
                grant.assert_called_once_with()

    def test_drift_after_apply_prevents_granting_access_to_refund_bindings(self):
        with patch.object(sys, 'argv', ['local_migrations.py', 'apply']), patch.object(migrations, 'guard'), \
             patch.object(migrations, 'guard_refund_upgrade'), patch.object(migrations, 'configuration'), \
             patch.object(migrations, 'atlas', side_effect=['', '', 'missing reverse foreign key']), \
             patch.object(migrations, 'grant_app') as grant:
            with self.assertRaisesRegex(RuntimeError, 'Schema drift'):
                migrations.main()
            grant.assert_not_called()

    def test_database_and_role_rejected_before_execution(self):
        with patch.object(db, 'command') as command:
            for kwargs in [{'database': 'production'}, {'role': 'root'}, {'database': 'sauna_local;DROP DATABASE other'}]:
                with self.assertRaises(RuntimeError):
                    db.query('SELECT 1', **kwargs)
            command.assert_not_called()

    def test_forward_apply_grants_cover_schema_tables_without_ddl_privileges(self):
        tables = {statement.stmt.relation.relname for statement in migrations.parse_sql((migrations.ROOT / 'db/schema.sql').read_text())
                  if type(statement.stmt).__name__ == 'CreateStmt'}
        self.assertEqual(set(migrations.TABLES), tables)
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        sql = query.call_args.args[0]
        for table in tables:
            self.assertIn('public.' + table, sql)
        crud_grant = next(line for line in sql.splitlines() if line.startswith('GRANT SELECT'))
        audit_table = 'public.workspace_employment_revocation_audit'
        self.assertNotIn(audit_table, crud_grant)
        for name in migrations.AVAILABILITY_TABLES:
            self.assertNotIn('public.' + name, crud_grant)
        self.assertEqual(migrations.QUOTE_TABLES, ('cart_quotes', 'cart_quote_items'))
        quotes = ', '.join('public.' + name for name in migrations.QUOTE_TABLES)
        self.assertIn(f'REVOKE ALL ON {quotes} FROM PUBLIC, sauna_app;', sql)
        self.assertIn(f'GRANT SELECT, INSERT ON {quotes} TO sauna_app;', sql)
        for name in migrations.QUOTE_TABLES:
            self.assertNotIn('public.' + name, crud_grant)
        self.assertEqual(migrations.HOLD_TABLES, ('inventory_holds', 'inventory_hold_claims', 'inventory_hold_expirations'))
        holds = ', '.join('public.' + name for name in migrations.HOLD_TABLES)
        self.assertIn(f'REVOKE ALL ON {holds} FROM PUBLIC, sauna_app;', sql)
        self.assertIn(f'GRANT SELECT, INSERT ON {holds} TO sauna_app;', sql)
        self.assertIn('GRANT UPDATE (state) ON public.inventory_holds TO sauna_app;', sql)
        for name in migrations.HOLD_TABLES:
            self.assertNotIn('public.' + name, crud_grant)
        self.assertEqual(migrations.RESERVATION_LINKS, ('reservation_holds', 'reservation_item_positions'))
        links = ', '.join('public.' + name for name in migrations.RESERVATION_LINKS)
        self.assertIn(f'REVOKE ALL ON {links} FROM PUBLIC, sauna_app;', sql)
        self.assertIn('REVOKE ALL (payment_status) ON public.reservation_holds FROM PUBLIC, sauna_app;', sql)
        self.assertIn('GRANT SELECT, INSERT ON public.reservation_item_positions TO sauna_app;', sql)
        self.assertIn('GRANT SELECT ON public.reservation_holds TO sauna_app;', sql)
        self.assertIn('GRANT INSERT (facility_id, reservation_id, user_id, hold_id, reservation_status) ON public.reservation_holds TO sauna_app;', sql)
        self.assertNotIn('GRANT SELECT, INSERT ON public.reservation_holds', sql)
        for name in migrations.RESERVATION_LINKS:
            self.assertNotIn('public.' + name, crud_grant)
        self.assertNotIn('public.checkout_attempts', crud_grant)
        self.assertNotIn('public.checkout_completion_observations', crud_grant)
        self.assertNotIn('public.checkout_refund_evidence', crud_grant)
        self.assertNotIn('public.checkout_refund_history', crud_grant)
        self.assertNotIn('public.checkout_confirmation_history', crud_grant)
        self.assertNotIn('public.checkout_confirmation_roles', crud_grant)
        self.assertNotIn('public.webauthn_challenges', crud_grant)
        self.assertNotIn('public.passkey_credentials', crud_grant)
        self.assertNotIn('public.passkey_request_windows', crud_grant)
        self.assertIn('REVOKE ALL ON public.checkout_attempts FROM PUBLIC, sauna_app;', sql)
        self.assertIn('GRANT SELECT ON public.checkout_attempts TO sauna_app;', sql)
        self.assertIn('GRANT INSERT (facility_id, reservation_id, user_id, reservation_status, create_key, refund_key, currency, total_minor, expires_at, created_at) ON public.checkout_attempts TO sauna_app;', sql)
        self.assertIn('GRANT UPDATE (state, session_id, payment_id, paid_at, refund_id, refund_started_at) ON public.checkout_attempts TO sauna_app;', sql)
        self.assertIn(f'REVOKE ALL ON {audit_table} FROM PUBLIC, sauna_app;', sql)
        self.assertIn(f'GRANT INSERT (claim_token, facility_id, user_id) ON {audit_table} TO sauna_app;', sql)
        self.assertNotIn('GRANT CREATE', sql)
        self.assertNotIn('TRUNCATE', sql)

    def test_passkey_permissions_match_the_identity_queries_in_all_three_setups(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        restricted, fixture = integration.START.split('if [[ "$audit" == fixture ]]; then')
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        challenge = 'id, challenge, binding_hash, rp_id, origin, purpose, created_at, expires_at'
        credential = 'id, user_id, user_handle, public_key_cose, sign_count, backup_eligible'
        timestamps = 'created_at, last_used_at, revoked_at'
        privileges = {
            'passkey_request_windows': ('profile, started_at, attempts', 'profile, started_at, attempts',
                                        'profile', 'started_at, attempts'),
            'webauthn_challenges': (f'{challenge}, consumed_at', f'{challenge}, consumed_at',
                                    challenge, 'consumed_at'),
            'passkey_credentials': (f'{credential}, is_backed_up, {timestamps}',
                                    f'id, user_id, user_handle, sign_count, backup_eligible, {timestamps}',
                                    f'{credential}, is_backed_up', 'sign_count, is_backed_up, last_used_at, revoked_at'),
        }
        for table, (columns, read, insert, update) in privileges.items():
            expected = [
                f'REVOKE ALL ON public.{table} FROM PUBLIC, sauna_app;',
                f'REVOKE ALL ({columns}) ON public.{table} FROM PUBLIC, sauna_app;',
                f'GRANT SELECT ({read}) ON public.{table} TO sauna_app;',
                f'GRANT INSERT ({insert}) ON public.{table} TO sauna_app;',
                f'GRANT UPDATE ({update}) ON public.{table} TO sauna_app;',
            ]
            for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', restricted)]:
                with self.subTest(table=table, name=name):
                    self.assertEqual([line.strip() for line in script.splitlines() if table in line], expected)
            cleanup = [] if table == 'passkey_request_windows' else [
                'GRANT DELETE ON public.webauthn_challenges, public.passkey_credentials TO sauna_app;']
            self.assertEqual([line.strip() for line in fixture.splitlines() if table in line], cleanup)

    def test_block_records_are_append_only_in_all_three_setups(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        restricted, fixture = integration.START.split('if [[ "$audit" == fixture ]]; then')
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text().split("availability_tables=")[0]
        self.assertEqual(migrations.BLOCK_TABLES,
                         ('inventory_blocks', 'inventory_block_registrations', 'inventory_block_releases'))
        names = ', '.join('public.' + name for name in migrations.BLOCK_TABLES)
        expected = [
            f'REVOKE ALL ON {names} FROM PUBLIC, sauna_app;',
            'REVOKE ALL (facility_id, id, resource_id, starts_at, ends_at, released_at) ON public.inventory_blocks FROM PUBLIC, sauna_app;',
            'REVOKE ALL (facility_id, block_id, request_id, user_id, reason, recorded_at) ON public.inventory_block_registrations FROM PUBLIC, sauna_app;',
            'REVOKE ALL (facility_id, block_id, released_at, user_id, recorded_at) ON public.inventory_block_releases FROM PUBLIC, sauna_app;',
            f'GRANT SELECT ON {names} TO sauna_app;',
            'GRANT INSERT (facility_id, id, resource_id, starts_at, ends_at), UPDATE (released_at) ON public.inventory_blocks TO sauna_app;',
            'GRANT INSERT (facility_id, block_id, request_id, user_id, reason) ON public.inventory_block_registrations TO sauna_app;',
            'GRANT INSERT (facility_id, block_id, released_at, user_id) ON public.inventory_block_releases TO sauna_app;',
        ]
        for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', restricted)]:
            with self.subTest(name=name):
                self.assertEqual([line.strip() for line in script.splitlines() if 'public.inventory_block' in line], expected)
        self.assertEqual([line.strip() for line in fixture.splitlines() if 'inventory_block_' in line],
                         ['GRANT DELETE ON public.inventory_block_registrations, public.inventory_block_releases, public.product_price_changes TO sauna_app;'])

    def test_schedules_can_change_and_their_history_cannot_in_all_three_setups(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        restricted, fixture = integration.START.split('if [[ "$audit" == fixture ]]; then')
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text().split("availability_tables=")[0]
        self.assertEqual(migrations.SCHEDULE_TABLES, ('product_schedule_changes', 'product_rule_changes', 'product_day_changes'))
        header, rules, days = ('public.' + name for name in migrations.SCHEDULE_TABLES)
        expected = [
            'REVOKE ALL ON public.product_sales_rules, public.product_openings FROM PUBLIC, sauna_app;',
            'REVOKE ALL (facility_id, product_id, kind, slot_minutes, check_in_minute, check_out_minute) ON public.product_sales_rules FROM PUBLIC, sauna_app;',
            'REVOKE ALL (facility_id, product_id, opens_at, closes_at) ON public.product_openings FROM PUBLIC, sauna_app;',
            'GRANT SELECT, INSERT ON public.product_sales_rules TO sauna_app;',
            'GRANT UPDATE (slot_minutes, check_in_minute, check_out_minute) ON public.product_sales_rules TO sauna_app;',
            'GRANT SELECT, INSERT, DELETE ON public.product_openings TO sauna_app;',
            'GRANT UPDATE (opens_at, closes_at) ON public.product_openings TO sauna_app;',
            f'REVOKE ALL ON {header}, {rules}, {days} FROM PUBLIC, sauna_app;',
            f'REVOKE ALL (facility_id, product_id, revision, user_id, recorded_at) ON {header} FROM PUBLIC, sauna_app;',
            f'REVOKE ALL (facility_id, product_id, revision, previously_set, previous_slot_minutes, previous_check_in_minute, previous_check_out_minute, slot_minutes, check_in_minute, check_out_minute) ON {rules} FROM PUBLIC, sauna_app;',
            f'REVOKE ALL (facility_id, product_id, revision, day, previous_opens_minute, previous_closes_minute, opens_minute, closes_minute) ON {days} FROM PUBLIC, sauna_app;',
            f'GRANT SELECT ON {header}, {rules}, {days} TO sauna_app;',
            f'GRANT INSERT (facility_id, product_id, revision, user_id) ON {header} TO sauna_app;',
            f'GRANT INSERT ON {rules}, {days} TO sauna_app;',
        ]
        tables = ('public.product_sales_rules', 'public.product_openings', header, rules, days)
        for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', restricted)]:
            with self.subTest(name=name):
                self.assertEqual([line.strip() for line in script.splitlines() if any(table in line for table in tables)], expected)
        self.assertEqual(sum(header in line for line in fixture.splitlines()), 1)

    def test_settings_changes_are_append_only_in_all_three_setups(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        restricted, fixture = integration.START.split('if [[ "$audit" == fixture ]]; then')
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        self.assertEqual(migrations.SETTINGS_TABLES, ('product_settings_changes',))
        table = 'public.product_settings_changes'
        limits = 'capacity, minimum_duration_minutes, maximum_duration_minutes, minimum_nights, maximum_nights'
        columns = ('facility_id, product_id, revision, user_id, kind, previous_name, name, previous_published, published, '
                   + ', '.join('previous_' + name for name in limits.split(', ')) + ', ' + limits)
        expected = [
            f'REVOKE ALL ON {table} FROM PUBLIC, sauna_app;',
            f'REVOKE ALL ({columns}, recorded_at) ON {table} FROM PUBLIC, sauna_app;',
            f'GRANT SELECT ON {table} TO sauna_app;',
            f'GRANT INSERT ({columns}) ON {table} TO sauna_app;',
        ]
        for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', restricted)]:
            with self.subTest(name=name):
                self.assertEqual([line.strip() for line in script.splitlines() if table in line], expected)
        self.assertEqual(sum(table in line for line in fixture.splitlines()), 1)

    def test_price_changes_are_append_only_in_all_three_setups(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        restricted, fixture = integration.START.split('if [[ "$audit" == fixture ]]; then')
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        self.assertEqual(migrations.PRICE_TABLES, ('product_price_changes',))
        table, columns = 'public.product_price_changes', 'facility_id, product_id, revision, user_id, currency, previous_minor, price_minor'
        expected = [
            f'REVOKE ALL ON {table} FROM PUBLIC, sauna_app;',
            f'REVOKE ALL ({columns}, recorded_at) ON {table} FROM PUBLIC, sauna_app;',
            f'GRANT SELECT ON {table} TO sauna_app;',
            f'GRANT INSERT ({columns}) ON {table} TO sauna_app;',
        ]
        for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', restricted)]:
            with self.subTest(name=name):
                self.assertEqual([line.strip() for line in script.splitlines() if table in line], expected)
        self.assertEqual(sum(table in line for line in fixture.splitlines()), 1)

    def test_staff_entries_cannot_be_deleted_and_their_changes_are_append_only(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        restricted, fixture = integration.START.split('if [[ "$audit" == fixture ]]; then')
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        names, shifts, changes = tables = migrations.STAFF_TABLES
        self.assertEqual(tables, ('facility_staff_names', 'staff_shifts', 'staff_shift_changes'))
        listed = ', '.join('public.' + name for name in tables)
        period = 'starts_at, ends_at, leave_category'
        record = f'facility_id, shift_id, revision, request_id, user_id, {period}, cancelled'
        expected = [
            f'REVOKE ALL ON {listed} FROM PUBLIC, sauna_app;',
            f'REVOKE ALL (facility_id, user_id, name, revision, updated_by, updated_at) ON public.{names} FROM PUBLIC, sauna_app;',
            f'REVOKE ALL (facility_id, id, user_id, kind, {period}, cancelled_at) ON public.{shifts} FROM PUBLIC, sauna_app;',
            f'REVOKE ALL ({record}, recorded_at) ON public.{changes} FROM PUBLIC, sauna_app;',
            f'GRANT SELECT ON {listed} TO sauna_app;',
            f'GRANT INSERT (facility_id, user_id, name, updated_by), UPDATE (name, revision, updated_by, updated_at) '
            f'ON public.{names} TO sauna_app;',
            f'GRANT INSERT (facility_id, id, user_id, kind, {period}), UPDATE ({period}, cancelled_at) ON public.{shifts} TO sauna_app;',
            f'GRANT INSERT ({record}) ON public.{changes} TO sauna_app;',
        ]
        for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', restricted)]:
            with self.subTest(name=name):
                lines = [line.strip() for line in script.splitlines() if any('public.' + table in line for table in tables)]
                self.assertEqual(lines, expected)
        self.assertEqual([line.strip() for line in fixture.splitlines() if 'public.' + shifts in line],
                         [f'GRANT DELETE ON {listed} TO sauna_app;'])

    def test_booking_messages_are_append_only(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        restricted, fixture = integration.START.split('if [[ "$audit" == fixture ]]; then')
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        conversations, messages = tables = migrations.MESSAGE_TABLES
        self.assertEqual(tables, ('booking_conversations', 'booking_messages'))
        listed = ', '.join('public.' + name for name in tables)
        booking = 'facility_id, reservation_id'
        summary = 'last_number, last_customer_number, handled_number, last_message_at, dismissed_by, dismissed_at'
        record = f'{booking}, number, request_id, sender_id, from_customer, body, sent_at'
        expected = [
            f'REVOKE ALL ON {listed} FROM PUBLIC, sauna_app;',
            f'REVOKE ALL ({booking}, {summary}) ON public.{conversations} FROM PUBLIC, sauna_app;',
            f'REVOKE ALL ({record}) ON public.{messages} FROM PUBLIC, sauna_app;',
            f'GRANT SELECT ON {listed} TO sauna_app;',
            f'GRANT INSERT ({booking}), UPDATE ({summary}) ON public.{conversations} TO sauna_app;',
            f'GRANT INSERT ({record}) ON public.{messages} TO sauna_app;',
        ]
        for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', restricted)]:
            with self.subTest(name=name):
                lines = [line.strip() for line in script.splitlines() if any('public.' + table in line for table in tables)]
                self.assertEqual(lines, expected)
        self.assertEqual([line.strip() for line in fixture.splitlines() if 'public.' + messages in line],
                         [f'GRANT DELETE ON {listed} TO sauna_app;'])

    def test_workspace_link_history_is_append_only_and_verification_is_separate(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        restricted, fixture = integration.START.split('if [[ "$audit" == fixture ]]; then')
        names = ('workspace_link_intents', 'workspace_link_consumptions',
                 'workspace_link_authorizations', 'workspace_link_handoffs')
        self.assertEqual(migrations.WORKSPACE_LINK_TABLES, names)
        base = 'intent_id, user_id, session_hash, rp_id, origin, '
        when = 'created_at, expires_at'
        columns = ((base + 'challenge, ' + when, base + when),
                   (f'intent_id, user_id, {when}, consumed_at', 'intent_id'),
                   ('intent_id, user_id, consumed_at, expires_at, credential_id, authorized_at',
                    'intent_id, user_id, expires_at, credential_id, authorized_at'),
                   ('intent_id, user_id, authorized_at, expires_at, handed_off_at', 'intent_id'))
        expected = []
        for table, (all_columns, read) in zip(names, columns, strict=True):
            expected.extend([f'REVOKE ALL ON public.{table} FROM PUBLIC, sauna_app;',
                             f'REVOKE ALL ({all_columns}) ON public.{table} FROM PUBLIC, sauna_app;',
                             f'GRANT SELECT ({read}) ON public.{table} TO sauna_app;'])
            if table != 'workspace_link_authorizations':
                expected.append(f'GRANT INSERT ({all_columns}) ON public.{table} TO sauna_app;')
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', restricted)]:
            with self.subTest(name=name):
                self.assertEqual([line.strip() for line in script.splitlines() if 'public.workspace_link_' in line], expected)
        self.assertNotIn('workspace_link_', fixture)

    def test_only_the_key_of_a_completion_observation_can_be_written_or_read(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        expected = [
            'REVOKE ALL ON public.checkout_completion_observations FROM PUBLIC, sauna_app;',
            'REVOKE ALL (facility_id, reservation_id, observed_at) ON public.checkout_completion_observations '
            'FROM PUBLIC, sauna_app;',
            'GRANT SELECT (facility_id, reservation_id), INSERT (facility_id, reservation_id) '
            'ON public.checkout_completion_observations TO sauna_app;',
        ]
        restricted, fixture = integration.START.split('if [[ "$audit" == fixture ]]; then')
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', restricted)]:
            with self.subTest(name=name):
                self.assertEqual([line.strip() for line in script.splitlines() if 'checkout_completion_observations' in line],
                                 expected)
        self.assertEqual([line.strip() for line in fixture.splitlines() if 'checkout_completion_observations' in line],
                         ['GRANT DELETE ON public.checkout_completion_observations TO sauna_app;'])

    def test_cancellation_terms_preserve_reservation_identity_and_restrict_policy_writes(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        restricted, fixture = integration.START.split('if [[ "$audit" == fixture ]]; then')
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        forward = query.call_args.args[0]
        crud = next(line for line in forward.splitlines() if line.startswith('GRANT SELECT, INSERT, UPDATE, DELETE'))
        for table in ('facility_cancellation_policies', 'reservation_cancellation_terms'):
            self.assertIn(table, migrations.TABLES)
            self.assertNotIn('public.' + table, crud)
        expected = [
            'REVOKE UPDATE ON public.reservations FROM PUBLIC, sauna_app;',
            'REVOKE UPDATE (facility_id, id, created_at) ON public.reservations FROM PUBLIC, sauna_app;',
            'GRANT UPDATE (user_id, status, currency, total_minor) ON public.reservations TO sauna_app;',
            'REVOKE ALL ON public.facility_cancellation_policies, public.reservation_cancellation_terms FROM PUBLIC, sauna_app;',
            'GRANT SELECT ON public.facility_cancellation_policies, public.reservation_cancellation_terms TO sauna_app;',
            'GRANT INSERT (facility_id, reservation_id, user_id, policy_effective_at, customer_rule, closure_rule) ON public.reservation_cancellation_terms TO sauna_app;',
        ]
        for name, sql in [('forward', forward), ('replay', replay), ('integration', restricted)]:
            with self.subTest(name=name):
                statements = [line.strip() for line in sql.splitlines()
                              if line.strip().startswith(('REVOKE ', 'GRANT ')) and (
                                  '_cancellation_' in line or 'ON public.reservations ' in line)
                              and 'sauna_confirmation_test' not in line]
                self.assertEqual(statements, expected)
        self.assertEqual([line.strip() for line in fixture.splitlines()
                          if '_cancellation_' in line or 'ON public.reservations ' in line], [
            'GRANT INSERT, DELETE ON public.facility_cancellation_policies TO sauna_app;',
            'GRANT DELETE ON public.reservation_cancellation_terms TO sauna_app;',
            'GRANT UPDATE (created_at) ON public.reservations TO sauna_app;',
        ])

    def test_receipt_grants_allow_only_the_disposable_fixture_to_remove_rows(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        expected = [
            'REVOKE ALL ON public.checkout_event_receipts FROM PUBLIC, sauna_app;',
            'GRANT SELECT ON public.checkout_event_receipts TO sauna_app;',
            'GRANT INSERT (event_id, facility_id, reservation_id, session_id, event_type, paid, payment_id, recovered) '
            'ON public.checkout_event_receipts TO sauna_app;',
        ]
        restricted, fixture = integration.START.split('if [[ "$audit" == fixture ]]; then')
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', restricted)]:
            with self.subTest(name=name):
                receipt_acl = [line.strip() for line in script.splitlines() if 'checkout_event_receipts' in line]
                writer = ['GRANT INSERT (event_id, facility_id, reservation_id, session_id, event_type, paid, payment_id) '
                          'ON public.checkout_event_receipts TO sauna_confirmation_test;']
                self.assertEqual(receipt_acl, expected + (writer if name == 'replay' else []))
        self.assertEqual([line.strip() for line in fixture.splitlines() if 'checkout_event_receipts' in line],
                         ['GRANT DELETE ON public.checkout_event_receipts TO sauna_app;'])

    def test_only_the_fixture_can_delete_refund_evidence_and_the_db_supplies_its_timestamp(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        expected = [
            'REVOKE ALL ON public.checkout_refund_evidence FROM PUBLIC, sauna_app;',
            'REVOKE ALL (facility_id, reservation_id, kind, charge_digest, recorded_at) '
            'ON public.checkout_refund_evidence FROM PUBLIC, sauna_app;',
            'GRANT SELECT (facility_id, reservation_id, kind, charge_digest), '
            'INSERT (facility_id, reservation_id, kind, charge_digest) ON public.checkout_refund_evidence TO sauna_app;',
        ]
        restricted, fixture = integration.START.split('if [[ "$audit" == fixture ]]; then')
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', restricted)]:
            with self.subTest(name=name):
                self.assertEqual([line.strip() for line in script.splitlines() if 'checkout_refund_evidence' in line],
                                 expected)
        self.assertEqual([line.strip() for line in fixture.splitlines() if 'checkout_refund_evidence' in line],
                         ['GRANT DELETE ON public.checkout_refund_evidence TO sauna_app;'])

    def test_refund_bindings_only_allow_recording_late_payments(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        columns = 'refund_id, facility_id, reservation_id, payment_id, paid_at, expires_at, late_refund_id'
        expected = [
            'REVOKE ALL ON public.refund_bindings FROM PUBLIC, sauna_app;',
            f'REVOKE ALL ({columns}, request_id) ON public.refund_bindings FROM PUBLIC, sauna_app;',
            f'GRANT INSERT ({columns}) ON public.refund_bindings TO sauna_app;',
        ]
        self.assertIn('refund_bindings', migrations.CHECKOUT_TABLES)
        restricted, fixture = integration.START.split('if [[ "$audit" == fixture ]]; then')
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', restricted)]:
            with self.subTest(name=name):
                self.assertEqual([line.strip() for line in script.splitlines()
                                  if 'public.refund_bindings' in line and 'sauna_app' in line], expected)
        self.assertEqual([line.strip() for line in fixture.splitlines() if 'refund_bindings' in line],
                         ['GRANT SELECT (facility_id), DELETE ON public.refund_bindings TO sauna_app;'])

    def test_refund_history_is_write_only_outside_disposable_fixtures(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        expected = [
            'REVOKE ALL ON public.checkout_refund_history FROM PUBLIC, sauna_app;',
            'REVOKE ALL (facility_id, reservation_id, previous_state, state, recorded_at) '
            'ON public.checkout_refund_history FROM PUBLIC, sauna_app;',
            'GRANT INSERT (facility_id, reservation_id, previous_state, state) ON public.checkout_refund_history TO sauna_app;',
        ]
        restricted, fixture = integration.START.split('if [[ "$audit" == fixture ]]; then')
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', restricted)]:
            with self.subTest(name=name):
                self.assertEqual([line.strip() for line in script.splitlines() if 'checkout_refund_history' in line],
                                 expected)
        self.assertEqual([line.strip() for line in fixture.splitlines() if 'checkout_refund_history' in line],
                         ['GRANT SELECT, DELETE ON public.checkout_refund_history TO sauna_app;'])

    def test_cancellation_history_is_private_even_in_the_integration_fixture(self):
        tables = ('reservation_cancellations', 'cancellation_refund_starts',
                  'cancellation_refund_results', 'cancellation_inventory_releases', 'cancellation_request_roles',
                  'cancellation_claim_snapshots', 'cancellation_release_roles',
                  'cancellation_refund_roles', 'cancellation_refund_targets',
                  'cancellation_refund_dispatches', 'cancellation_refund_stops', 'cancellation_refund_resolutions',
                        'cancellation_release_decisions', 'cancellation_decided_releases', 'cancellation_refund_checks')
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        definitions = {cmd.stmt.relation.relname: cmd.stmt.tableElts for cmd in
                       migrations.parse_sql((migrations.ROOT / 'db/schema.sql').read_text())
                       if type(cmd.stmt).__name__ == 'CreateStmt'}
        for table in tables:
            columns = ', '.join(c.colname for c in definitions[table] if type(c).__name__ == 'ColumnDef')
            self.assertIn(table, migrations.TABLES)
            for name, sql in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', integration.START)]:
                with self.subTest(table=table, name=name):
                    statements = [line.strip() for line in sql.splitlines()
                                  if line.strip().startswith(('REVOKE ', 'GRANT ')) and table in line]
                    self.assertEqual(statements, [
                        f'REVOKE ALL ON public.{table} FROM PUBLIC, sauna_app;',
                        f'REVOKE ALL ({columns}) ON public.{table} FROM PUBLIC, sauna_app;',
                    ])

    def test_confirmation_history_is_never_granted_to_the_web_app(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        table = 'public.checkout_confirmation_history'
        self.assertIn('checkout_confirmation_history', migrations.CHECKOUT_TABLES)
        expected = [
            f'REVOKE ALL ON {table} FROM PUBLIC, sauna_app;',
            'REVOKE ALL (facility_id, reservation_id, kind, event_id, session_id, payment_id, paid, currency, '
            f'total_minor, created_at, expires_at, paid_at, reservation_status, recorded_at) ON {table} FROM PUBLIC, sauna_app;',
        ]
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', integration.START)]:
            with self.subTest(name=name):
                lines = [line.strip() for line in script.splitlines() if table in line and 'sauna_app' in line]
                self.assertEqual(lines, expected)

    def test_confirmation_bindings_are_private_in_all_app_environments(self):
        with patch.object(db, 'configure_role'), patch.object(db, 'query') as query:
            migrations.grant_app()
        self.assertIn('checkout_confirmation_roles', migrations.CHECKOUT_TABLES)
        replay = (migrations.ROOT / 'scripts/migration_replay.sh').read_text()
        for name, script in [('forward', query.call_args.args[0]), ('replay', replay), ('integration', integration.START)]:
            with self.subTest(name=name):
                lines = [line.strip() for line in script.splitlines() if 'checkout_confirmation_roles' in line]
                self.assertEqual(lines, [
                    'REVOKE ALL ON public.checkout_confirmation_roles FROM PUBLIC, sauna_app;',
                    'REVOKE ALL (role_oid, role_name, facility_id, enabled) ON public.checkout_confirmation_roles FROM PUBLIC, sauna_app;',
                ])

    def test_password_file_shell_keeps_pgpassfile_name(self):
        with patch.object(db, 'owned'), patch.object(db, 'command', return_value='1') as command:
            db.query('SELECT 1', database='sauna_atlas_replay', role='app')
            args, stdin = command.call_args.args
            shell = args[-1]
            self.assertIn('export PGPASSFILE="$pgpass"', shell)
            self.assertIn('/run/sauna-secrets/postgres-app-password', shell)
            self.assertIn('--dbname=sauna_atlas_replay', shell)
            self.assertIn('--username=sauna_app', shell)
            self.assertEqual(stdin, 'SELECT 1')

    @unittest.skipUnless(migrations.ATLAS.is_file(), 'Workspace Atlas binary required for checksum tamper integration')
    def test_real_checksum_rehash_does_not_bypass_trusted_git(self):
        with tempfile.TemporaryDirectory(prefix='sauna-migration-guard-') as temporary:
            root = Path(temporary)
            directory = root / 'db/migrations'
            shutil.copytree(migrations.MIGRATIONS, directory)
            for args in [['init', '--quiet'], ['add', 'db/migrations'],
                         ['-c', 'user.name=Local Test', '-c', 'user.email=local@example.invalid', 'commit', '--quiet', '-m', 'Synthetic migration baseline']]:
                subprocess.run(['git', *args], cwd=root, check=True, capture_output=True)
            path = sorted(directory.glob('*.sql'))[0]
            path.write_text(path.read_text() + '\n-- simulated historical rewrite\n')
            for action in ['hash', 'validate']:
                subprocess.run([str(migrations.ATLAS), 'migrate', action, '--dir', directory.as_uri()], check=True, capture_output=True)
            with patch.object(migrations, 'ROOT', root):
                with self.assertRaisesRegex(RuntimeError, 'modified or removed'):
                    migrations.guard(directory=directory)


if __name__ == '__main__':
    unittest.main()
