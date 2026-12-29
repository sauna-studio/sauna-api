from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import hashlib
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import confirmation_database as worker
import cancellation_database
import local_integration_db as integration
import worker_database


class ConfirmationIntegrationTests(unittest.TestCase):
    def setUp(self):
        self.output = self.enterContext(redirect_stdout(StringIO()))
        self.errors = self.enterContext(redirect_stderr(StringIO()))
        self.enterContext(patch.object(integration.platform, 'system', return_value='Darwin'))
        self.port = self.enterContext(patch.object(integration, 'ensure_port_free'))
        self.app = self.enterContext(patch.object(integration, 'approved_password',
                                                  side_effect=AssertionError('Unexpected app credential access')))
        manifest = (integration.ROOT / 'db/postgresql-prerequisites.json').read_bytes()
        self.snapshot = {'db/schema.sql': b'CREATE TABLE sample(id uuid);', 'db/postgresql-prerequisites.json': manifest,
                         'db/migrations/unrelated.sql': b'not for worker'}
        self.snapshot.update({name: b'synthetic' for name in integration.migration_ci.CONFIRMATION_INPUTS})
        self.snapshot.update({name: b'synthetic' for name in integration.migration_ci.CANCELLATION_INPUTS})
        self.enterContext(patch.object(integration.migration_ci, 'validated_inputs', return_value=self.snapshot))
        self.cleanup = self.enterContext(patch.object(integration, 'cleanup'))
        self.command = self.enterContext(patch.object(integration, 'command'))
        self.process = self.enterContext(patch.object(subprocess, 'run'))
        self.enterContext(patch.dict(os.environ, {'PGHOST': 'unused', 'PGPASSWORD_FILE': 'unused', 'SAUNA_X': 'unused',
                                                 'DATABASE_URL': 'unused', 'PATH': '/usr/bin:/bin',
                                                 'SAUNA_CONFIRMATION_TEST_RUN': 'ignore',
                                                 'SAUNA_CANCELLATION_TEST_RUN': 'ignore'},
                                     clear=True))

    def test_worker_mode_cannot_run_unrelated_suites(self):
        for flag in [['--filter', 'other'], ['--observe'], ['--restrict-employment-audit']]:
            with patch.object(integration.sys, 'argv', ['integration', '--confirmation-worker', *flag]):
                with self.assertRaises(SystemExit) as result:
                    integration.main()
                self.assertEqual(result.exception.code, 2)
        for args in [{'test_filter': ''}, {'observe': True}, {'restrict_employment_audit': True}]:
            with self.assertRaises(RuntimeError):
                integration.run_tests(confirmation_worker=True, **args)
        self.port.assert_not_called()
        self.process.assert_not_called()

    def test_cancellation_mode_rejects_mixed_invocations_before_setup(self):
        for flag in [['--filter', ''], ['--observe'], ['--restrict-employment-audit'], ['--confirmation-worker']]:
            with patch.object(integration.sys, 'argv', ['integration', '--cancellation-worker', *flag]):
                with self.assertRaises(SystemExit) as result:
                    integration.main()
                self.assertEqual(result.exception.code, 2)
        for args in [{'test_filter': ''}, {'observe': True}, {'restrict_employment_audit': True},
                     {'confirmation_worker': True}]:
            with self.assertRaises(RuntimeError):
                integration.run_tests(cancellation_worker=True, **args)
        self.port.assert_not_called()
        self.process.assert_not_called()

    def test_cancellation_inputs_are_checked_before_any_credential(self):
        with patch.object(worker_database, 'create_password') as create:
            for path, invalid in [('db/schema.sql', b'SELECT 1'), ('db/postgresql-prerequisites.json', b'{}')]:
                with patch.dict(self.snapshot, {path: invalid}), self.assertRaises(RuntimeError):
                    integration.run_tests(cancellation_worker=True)
            for key in cancellation_database.INPUTS:
                with patch.dict(self.snapshot), self.assertRaises(KeyError):
                    del self.snapshot[key]
                    integration.run_tests(cancellation_worker=True)
            create.assert_not_called()
        self.app.assert_not_called()
        self.command.assert_not_called()

    def test_bad_inputs_never_generate_a_password(self):
        with patch.object(worker, 'create_password') as create:
            for path, invalid in [('db/schema.sql', b'SELECT 1'), ('db/postgresql-prerequisites.json', b'{}')]:
                with patch.dict(self.snapshot, {path: invalid}), self.assertRaises(RuntimeError):
                    integration.run_tests(confirmation_worker=True)
            self.snapshot.pop('scripts/confirmation_replay.sh')
            with self.assertRaises(KeyError):
                integration.run_tests(confirmation_worker=True)
            create.assert_not_called()
        self.command.assert_not_called()

    def test_private_file_is_fresh_and_existing_files_are_never_replaced(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            path = worker.create_password(directory)
            before = path.stat()
            self.assertEqual((before.st_size, stat.S_IMODE(before.st_mode)), (48, 0o600))
            with self.assertRaises(FileExistsError):
                worker.create_password(directory)
            self.assertEqual(before.st_ino, path.stat().st_ino)

    def test_zero_matches_skips_stale_or_duplicate_receipts_and_process_failure_are_rejected(self):
        for status, stdout in [(0, b''), (0, b'Skipped\n'), (0, b'confirmation-worker-verified old\n'),
                               (0, b'confirmation-worker-verified current\n' * 2),
                               (1, b'confirmation-worker-verified current\n')]:
            self.process.return_value = subprocess.CompletedProcess([], status, stdout, b'private diagnostic')
            with self.assertRaises(RuntimeError):
                worker.run_swift([], integration.ROOT, Path('synthetic'), 'current')
            with self.assertRaises(RuntimeError):
                cancellation_database.run_swift([], integration.ROOT, Path('first'), Path('second'),
                                                Path('third'), Path('fourth'), Path('fifth'), Path('sixth'), 'current')
        self.assertEqual(self.output.getvalue() + self.errors.getvalue(), '')

    def test_only_isolated_credentials_reach_worker_and_failure_cleans_up(self):
        for success in [True, False]:
            self.cleanup.reset_mock()
            events = []
            directory = None
            owner = None

            def boot(args, timeout):
                nonlocal directory, owner
                if args[:2] == ['container', 'run']:
                    owner = args[-1]
                    self.assertEqual(args[-5:-1], [worker.BOOTSTRAP, 'integration-db', '0.0.0.0', 'worker'])
                    self.assertIn(integration.LABEL + '=' + owner, args)
                    self.assertEqual(args[args.index('--publish') + 1], '127.0.0.1:55433:5432')
                    mounts = [args[i + 1] for i, value in enumerate(args) if value == '--mount']
                    self.assertEqual(len(mounts), 2)
                    directory = Path(mounts[0].split('source=')[1].split(',')[0]).parent
                    self.assertEqual(mounts, [f'type=bind,source={directory}/public,target=/input,readonly',
                                              f'type=bind,source={directory}/credential,target=/approved,readonly'])
                    self.assertFalse((directory / 'public/db/migrations').exists())
                    self.assertFalse((directory / 'public/db/cancellation').exists())
                    self.assertFalse((directory / 'public/scripts/fixtures/cancellation_requests.sql').exists())
                    self.assertEqual(sorted(p.name for p in (directory / 'credential').iterdir()), ['worker-password'])
                    self.assertEqual(stat.S_IMODE(directory.stat().st_mode), 0o700)
                    self.assertEqual(stat.S_IMODE((directory / 'credential/worker-password').stat().st_mode), 0o600)
                    self.assertNotIn('app-password', ' '.join(args))
                    events.append('boot')
                    return ''
                self.assertFalse((directory / 'credential/worker-password').exists())
                events.append('clock')
                return 'clock stepped\n'

            def execute(args, **kwargs):
                if args[0] == 'container':
                    return subprocess.CompletedProcess([], 0)
                events.append('swift')
                self.assertTrue(kwargs['capture_output'])
                self.assertEqual(kwargs['env'], {'PATH': '/usr/bin:/bin',
                                                 'SAUNA_CONFIRMATION_TEST_PASSWORD_FILE': str(directory / 'worker-password'),
                                                 'SAUNA_CONFIRMATION_TEST_RUN': owner})
                self.assertEqual(args, ['xcrun', 'swift', 'test', '--force-resolved-versions',
                                        '--filter', 'ConfirmationWorkerDatabaseTests'])
                if not success:
                    raise subprocess.TimeoutExpired(args, 1, b'private diagnostic')
                return subprocess.CompletedProcess([], 0, f'confirmation-worker-verified {owner}\n'.encode(), b'')

            self.command.side_effect = boot
            self.process.side_effect = execute
            if success:
                self.assertEqual(integration.run_tests(confirmation_worker=True), 0)
            else:
                with self.assertRaises(subprocess.TimeoutExpired):
                    integration.run_tests(confirmation_worker=True)
            self.assertEqual(events, ['boot', 'clock', 'swift'])
            self.cleanup.assert_called_once_with('sauna-integration-db-' + owner, owner)
            self.assertFalse(directory.exists())
        self.assertNotIn('private diagnostic', self.output.getvalue() + self.errors.getvalue())

    def test_cancellation_worker_separates_the_session_inputs_and_role_passwords(self):
        for success in [True, False]:
            self.cleanup.reset_mock()
            directory = owner = None
            events = []
            names = ['cancellation-password', 'customer-password', 'delivery-password', 'dispatch-password',
                     'release-password', 'session-digests']

            def boot(args, **_):
                nonlocal directory, owner
                if args[1] != 'run':
                    self.assertFalse(any((directory / 'credential').iterdir()))
                    events.append('clock')
                    return 'clock stepped\n'
                owner = args[-1]
                self.assertEqual(args[-5:-1], [cancellation_database.BOOTSTRAP, 'integration-db', '0.0.0.0', 'cancellation'])
                self.assertIn(integration.LABEL + '=' + owner, args)
                self.assertEqual(args[args.index('--publish') + 1], '127.0.0.1:55433:5432')
                mounts = [args[i + 1] for i, arg in enumerate(args) if arg == '--mount']
                directory = Path(mounts[0].split('source=')[1].split(',')[0]).parent
                self.assertEqual(mounts, [f'type=bind,source={directory}/public,target=/input,readonly',
                                          f'type=bind,source={directory}/credential,target=/approved,readonly'])
                self.assertEqual(stat.S_IMODE(directory.stat().st_mode), 0o700)
                files = {str(p.relative_to(directory / 'public')) for p in (directory / 'public').rglob('*') if p.is_file()}
                self.assertEqual(files, {
                    'db/confirmation/002_allocations.sql', 'db/cancellation/001_access.sql',
                    'db/cancellation/001_grants.sql', 'db/cancellation/002_allocations.sql',
                    'db/cancellation/002_accept.sql', 'scripts/fixtures/cancellation_requests.sql',
                    'scripts/fixtures/reservation_history.sql',
                    'db/cancellation/003_release_grants.sql', 'db/cancellation/003_release.sql',
                    'db/cancellation/004_dispatch_grants.sql',
                    'db/cancellation/004_dispatch.sql', 'db/cancellation/005_receipt.sql',
                    'db/cancellation/006_reservations.sql', 'db/cancellation/007_facility.sql',
                    'db/cancellation/008_facility_refunds.sql',
                    'start.sh', 'schema.sql', 'prerequisites-bootstrap.sql', 'prerequisites-verify.sql',
                })
                private = directory / 'credential'
                self.assertEqual(sorted(p.name for p in private.iterdir()), names)
                for path in [*(private / name for name in names), directory / 'customer-sessions']:
                    self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
                    self.assertEqual(path.stat().st_nlink, 1)
                self.assertEqual(len({(private / name).read_bytes() for name in names[:5]}), 5)
                sessions = (directory / 'customer-sessions').read_bytes()
                self.assertEqual(len(sessions), 2 * 30 * 32)
                tokens = [sessions[i:i + 32] for i in range(0, len(sessions), 32)]
                self.assertEqual(len(set(tokens)), 2 * 30)
                records = (private / 'session-digests').read_bytes()
                matches = records == b''.join(
                    f'02000002-0000-4000-8000-{i % 30 + 1:012d}\thttp://localhost:{5173 + i // 30}\t'
                    f'{hashlib.sha256(token).hexdigest()}\n'.encode('ascii') for i, token in enumerate(tokens))
                self.assertTrue(matches)
                self.assertFalse(any(token in records for token in tokens))
                events.append('boot')
                return ''

            def execute(args, **kwargs):
                if args[0] == 'container':
                    return subprocess.CompletedProcess([], 0)
                events.append('swift')
                self.assertTrue(kwargs['capture_output'])
                self.assertEqual(kwargs['env'], {'PATH': '/usr/bin:/bin', 'SAUNA_CANCELLATION_TEST_RUN': owner,
                    'SAUNA_CANCELLATION_TEST_CUSTOMER_FILE': str(directory / 'customer-password'),
                    'SAUNA_CANCELLATION_TEST_WORKER_FILE': str(directory / 'cancellation-password'),
                    'SAUNA_CANCELLATION_TEST_DISPATCH_FILE': str(directory / 'dispatch-password'),
                    'SAUNA_CANCELLATION_TEST_RELEASE_FILE': str(directory / 'release-password'),
                    'SAUNA_CANCELLATION_TEST_DELIVERY_FILE': str(directory / 'delivery-password'),
                    'SAUNA_CANCELLATION_TEST_SESSIONS_FILE': str(directory / 'customer-sessions')})
                self.assertEqual(args, ['xcrun', 'swift', 'test', '--force-resolved-versions', '--scratch-path', 'build',
                                        '--filter', 'CancellationWorkerDatabaseTests'])
                data = f'cancellation-worker-verified {owner}\n'.encode('ascii')
                return subprocess.CompletedProcess([], 0, data if success else data * 2, b'private diagnostic')

            self.command.side_effect = boot
            self.process.side_effect = execute
            if success:
                self.assertEqual(integration.run_tests('build', cancellation_worker=True), 0)
            else:
                with self.assertRaises(RuntimeError):
                    integration.run_tests('build', cancellation_worker=True)
            self.assertEqual(events, ['boot', 'clock', 'swift'])
            self.cleanup.assert_called_once_with('sauna-integration-db-' + owner, owner)
            self.assertFalse(directory.exists())
        self.app.assert_not_called()
        self.assertNotIn('private diagnostic', self.output.getvalue() + self.errors.getvalue())
