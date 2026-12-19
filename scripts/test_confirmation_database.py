from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import confirmation_database as worker
import local_integration_db as integration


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
        self.enterContext(patch.object(integration.migration_ci, 'validated_inputs', return_value=self.snapshot))
        self.cleanup = self.enterContext(patch.object(integration, 'cleanup'))
        self.command = self.enterContext(patch.object(integration, 'command'))
        self.process = self.enterContext(patch.object(subprocess, 'run'))
        self.enterContext(patch.dict(os.environ, {'PGHOST': 'unused', 'PGPASSWORD_FILE': 'unused', 'SAUNA_X': 'unused',
                                                 'DATABASE_URL': 'unused', 'PATH': '/usr/bin:/bin'},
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
