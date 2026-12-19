from contextlib import nullcontext, redirect_stderr, redirect_stdout
import errno
from io import StringIO
import json
from pathlib import Path
import socket
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

import local_integration_db as integration


class IntegrationDatabaseSafetyTests(unittest.TestCase):
    def test_psql_metacommands_and_executable_schema_fail_before_credential_access(self):
        for content in [b'\\! touch /tmp/synthetic-marker', b'\\copy public.users TO PROGRAM \'true\'',
                        b'CREATE FUNCTION danger() RETURNS void LANGUAGE plpgsql AS $$ BEGIN END $$;',
                        b'DO $$ BEGIN END $$;', b'ALTER TABLE public.users DROP COLUMN id;', b'']:
            with self.subTest(content=content), \
                 patch.object(integration.platform, 'system', return_value='Darwin'), \
                 patch.object(integration, 'ensure_port_free'), \
                 patch.object(integration.migration_ci, 'validated_inputs', return_value={'db/schema.sql': content}), \
                 patch.object(integration, 'approved_password') as credential, \
                 patch.object(integration, 'stage_password') as stage:
                with self.assertRaises(RuntimeError), redirect_stderr(StringIO()) as errors:
                    integration.run_tests()
                self.assertEqual(errors.getvalue(), 'Local integration failed (fixture, input validation)\n')
                credential.assert_not_called()
                stage.assert_not_called()

    def test_valid_schema_ddl_is_accepted(self):
        integration.validate_schema(b'CREATE TABLE sample(id uuid PRIMARY KEY); CREATE INDEX sample_id ON sample(id); ALTER TABLE sample ADD CONSTRAINT sample_check CHECK(id IS NOT NULL);')

    def test_occupied_port_never_reads_credentials_or_starts_a_vm(self):
        with socket.socket() as listener:
            listener.bind(('127.0.0.1', 0))
            listener.listen()
            with patch.object(integration, 'PORT', listener.getsockname()[1]), \
                 patch.object(integration.time, 'monotonic', side_effect=[0, 1, 35]), \
                 patch.object(integration.time, 'sleep') as sleep, \
                 patch.object(integration.platform, 'system', return_value='Darwin'), \
                 patch.object(integration, 'approved_password') as credential, \
                 patch.object(integration, 'command') as command:
                with self.assertRaisesRegex(RuntimeError, 'port check timed out'), redirect_stderr(StringIO()) as errors:
                    integration.run_tests()
                self.assertEqual(errors.getvalue(), 'Local integration failed (fixture, port check)\n')
                sleep.assert_called_once_with(0.1)
                credential.assert_not_called()
                command.assert_not_called()
                listener.setblocking(False)
                with self.assertRaises(BlockingIOError):
                    listener.accept()

    def test_port_released_after_teardown_can_be_used_without_forcing_reuse(self):
        with socket.socket() as listener:
            listener.bind(('127.0.0.1', 0))
            listener.listen()
            with patch.object(integration, 'PORT', listener.getsockname()[1]), \
                 patch.object(integration.time, 'sleep', side_effect=lambda _: listener.close()) as sleep:
                integration.ensure_port_free()
                sleep.assert_called_once_with(0.1)

    def test_slow_release_retries_plain_loopback_bind_and_reports_the_wait_once(self):
        now = 100.0

        def advance(delay):
            nonlocal now
            self.assertGreater(delay, 0)
            self.assertLessEqual(delay, 0.5)
            now += delay

        def bind(address):
            self.assertEqual(address, ('127.0.0.1', integration.PORT))
            if now < 130.4:
                raise OSError(errno.EADDRINUSE, 'synthetic bind detail')

        with patch.object(integration.socket, 'socket') as factory, \
             patch.object(integration.time, 'monotonic', side_effect=lambda: now), \
             patch.object(integration.time, 'sleep', side_effect=advance), \
             redirect_stderr(StringIO()) as errors:
            probe = factory.return_value.__enter__.return_value
            probe.bind.side_effect = bind
            integration.ensure_port_free()
            self.assertGreaterEqual(now, 130.4)
            self.assertLess(now, 131)
            self.assertEqual(factory.call_count, factory.return_value.__exit__.call_count)
            self.assertTrue(all(c.args == (socket.AF_INET, socket.SOCK_STREAM) for c in factory.call_args_list))
            self.assertEqual({c[0] for c in probe.method_calls}, {'bind'})
            self.assertEqual(errors.getvalue().count('EADDRINUSE'), 1)
            self.assertNotIn('synthetic bind detail', errors.getvalue())

    def test_no_retry_after_reaching_the_deadline_even_if_the_port_was_released(self):
        for wake_time in (35, 37):
            with self.subTest(wake_time=wake_time), \
                 patch.object(integration.socket, 'socket') as factory, \
                 patch.object(integration.time, 'monotonic', side_effect=[0, 34.95, wake_time]), \
                 patch.object(integration.time, 'sleep') as sleep, \
                 patch.object(integration.platform, 'system', return_value='Darwin'), \
                 patch.object(integration, 'approved_password') as credential, \
                 patch.object(integration, 'command') as command, \
                 redirect_stderr(StringIO()) as errors:
                bind = factory.return_value.__enter__.return_value.bind
                bind.side_effect = [OSError(errno.EADDRINUSE, 'in use'), None]
                with self.assertRaisesRegex(RuntimeError, 'port check timed out'):
                    integration.run_tests(restrict_employment_audit=True)
                bind.assert_called_once()
                sleep.assert_called_once()
                self.assertAlmostEqual(sleep.call_args.args[0], 0.05)
                self.assertIn('restricted, port check', errors.getvalue())
                credential.assert_not_called()
                command.assert_not_called()

    def test_a_different_bind_error_during_the_wait_stops_retries(self):
        with patch.object(integration.socket, 'socket') as factory, patch.object(integration.time, 'sleep') as sleep:
            bind = factory.return_value.__enter__.return_value.bind
            bind.side_effect = [OSError(errno.EADDRINUSE, 'in use'), PermissionError(errno.EACCES, 'denied')]
            with self.assertRaises(PermissionError):
                integration.ensure_port_free()
            sleep.assert_called_once_with(0.1)
            self.assertEqual(bind.call_count, 2)

    def test_bind_finishing_at_the_deadline_cannot_authorize_startup(self):
        now = 0.0

        def finish_late(_):
            nonlocal now
            now = 35

        with patch.object(integration.socket, 'socket') as factory, \
             patch.object(integration.time, 'monotonic', side_effect=lambda: now), \
             patch.object(integration.platform, 'system', return_value='Darwin'), \
             patch.object(integration.migration_ci, 'validated_inputs') as inputs, \
             patch.object(integration, 'approved_password') as credential, \
             patch.object(integration, 'command') as command, \
             redirect_stderr(StringIO()) as errors:
            factory.return_value.__enter__.return_value.bind.side_effect = finish_late
            with self.assertRaisesRegex(RuntimeError, 'port check timed out'):
                integration.run_tests()
            self.assertIn('fixture, port check', errors.getvalue())
            inputs.assert_not_called()
            credential.assert_not_called()
            command.assert_not_called()

    def test_other_bind_failures_are_never_retried(self):
        with patch.object(integration.socket, 'socket') as sock, patch.object(integration.time, 'sleep') as sleep:
            sock.return_value.__enter__.return_value.bind.side_effect = PermissionError(errno.EACCES, 'denied')
            with self.assertRaises(PermissionError):
                integration.ensure_port_free()
            sleep.assert_not_called()

    def test_approved_file_and_parent_permissions_are_required(self):
        with tempfile.TemporaryDirectory() as temporary:
            repository = Path(temporary)
            (repository / '.git').mkdir()
            private = repository / '.local'
            private.mkdir(mode=0o700)
            secrets = private / 'secrets'
            secrets.mkdir(mode=0o700)
            value = secrets / 'postgres-app-password'
            value.write_text('A' * 48 + '\n')
            value.chmod(0o600)
            with patch.object(integration, 'command', return_value=str(repository / '.git')):
                self.assertEqual(integration.approved_password(), value.resolve())
                value.chmod(0o644)
                with self.assertRaises(RuntimeError):
                    integration.approved_password()
                value.chmod(0o600)
                secrets.chmod(0o755)
                with self.assertRaises(RuntimeError):
                    integration.approved_password()

    def test_symlinked_secret_never_enters_staging(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            target = root / 'target'
            target.write_text('A' * 48)
            target.chmod(0o600)
            link = root / 'link'
            link.symlink_to(target)
            destination = root / 'copy'
            with self.assertRaises(OSError):
                integration.stage_password(link, destination)
            self.assertFalse(destination.exists())
            self.assertEqual(target.read_text(), 'A' * 48)

    def test_staged_copy_is_private_and_original_is_not_changed(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / 'source'
            source.write_bytes(b'A' * 48 + b'\n')
            source.chmod(0o600)
            destination = root / 'copy'
            integration.stage_password(source, destination)
            self.assertEqual(destination.read_bytes(), source.read_bytes())
            self.assertEqual(destination.stat().st_mode & 0o777, 0o600)
            destination.unlink()
            self.assertEqual(source.read_bytes(), b'A' * 48 + b'\n')

    def test_cleanup_never_deletes_an_unrelated_vm(self):
        name = 'sauna-integration-db-test'
        response = [{'configuration': {'id': name, 'labels': {integration.LABEL: 'other-owner'}}}]
        with patch.object(integration, 'command', side_effect=[name + '\n', json.dumps(response)]) as command:
            with self.assertRaisesRegex(RuntimeError, 'foreign'):
                integration.cleanup(name, 'owned')
            self.assertEqual(command.call_count, 2)
            self.assertTrue(all('delete' not in call.args[0] for call in command.call_args_list))

    def test_missing_vm_cleanup_does_not_inspect_other_metadata(self):
        with patch.object(integration, 'command', return_value='another-vm\n') as command:
            integration.cleanup('sauna-integration-db-owned', 'owned')
            self.assertEqual(command.call_count, 1)

    def test_failed_inspect_or_delete_requires_fresh_confirmation_of_absence(self):
        name = 'sauna-integration-db-owned'
        owned = json.dumps([{'configuration': {'id': name, 'labels': {integration.LABEL: 'owned'}}}])
        for operation, prefix in [('inspect', []), ('delete', [owned])]:
            for listing, failure in [(name + '-other\n', None), (name, operation), (RuntimeError('list'), 'list')]:
                results = [name, *prefix, RuntimeError(operation), listing]
                with self.subTest(operation=operation, failure=failure), \
                     patch.object(integration, 'command', side_effect=results) as command:
                    with self.assertRaisesRegex(RuntimeError, failure) if failure else nullcontext():
                        integration.cleanup(name, 'owned')
                    self.assertEqual(command.call_count, len(results))
                    self.assertEqual(command.call_args_list[-2].args[0][1], operation)
                    self.assertEqual(command.call_args.args[0], ['container', 'list', '--all', '--quiet'])

    def test_invalid_inspection_or_timeout_cannot_be_treated_as_auto_removal(self):
        for invalid, error in [('invalid JSON', ValueError),
                               ('[{"configuration":{"id":"vm","labels":null}}]', RuntimeError),
                               ('[{"configuration":{"id":"other","labels":{}}}]', RuntimeError),
                               ('{"configuration":null}', RuntimeError),
                               (subprocess.TimeoutExpired('inspect', 30), subprocess.TimeoutExpired)]:
            with self.subTest(error=error), patch.object(integration, 'command', side_effect=['vm', invalid, '']) as command:
                with self.assertRaises(error):
                    integration.cleanup('vm', 'owned')
                self.assertEqual(command.call_count, 2)


class IntegrationDiagnosticsTests(unittest.TestCase):
    def setUp(self):
        self.stdout = self.enterContext(redirect_stdout(StringIO()))
        self.stderr = self.enterContext(redirect_stderr(StringIO()))
        self.command = self.enterContext(patch.object(integration, 'command'))
        self.process = self.enterContext(patch.object(integration.subprocess, 'run',
                                                     return_value=subprocess.CompletedProcess([], 0)))

    def mock_vm(self):
        self.command.return_value = 'clock stepped\n'
        self.enterContext(patch.object(integration.os, 'environ', {}))
        self.enterContext(patch.object(integration.platform, 'system', return_value='Darwin'))
        self.enterContext(patch.object(integration, 'ensure_port_free'))
        snapshot = {name: b'SELECT true;' for name in integration.migration_ci.ASSERTION_SQL}
        snapshot['db/schema.sql'] = b'CREATE TABLE sample(id uuid);'
        self.enterContext(patch.object(integration.migration_ci, 'validated_inputs', return_value=snapshot))
        self.enterContext(patch.object(integration.prerequisites, 'validate_manifest'))
        self.enterContext(patch.object(integration, 'approved_password', return_value=Path('synthetic')))
        self.enterContext(patch.object(integration, 'stage_password', side_effect=lambda _, dest: dest.touch(mode=0o600)))
        return self.enterContext(patch.object(integration, 'cleanup'))

    def test_startup_and_readiness_failures_are_distinct_and_cleanup_still_runs(self):
        cleanup = self.mock_vm()
        for stage, target in [('VM startup', self.command), ('database readiness', self.process)]:
            with self.subTest(stage=stage):
                target.side_effect = RuntimeError('synthetic detail')
                with self.assertRaises(RuntimeError):
                    integration.run_tests()
                target.side_effect = None
                cleanup.assert_called_once()
                cleanup.reset_mock()
        self.assertEqual(self.stderr.getvalue().splitlines(), ['Local integration failed (fixture, VM startup)',
                                                              'Local integration failed (fixture, database readiness)'])
        self.assertEqual(self.stdout.getvalue(), '')

    def test_clock_change_precedes_swift_and_follows_staged_credential_removal(self):
        cleanup = self.mock_vm()
        copies = []
        events = []

        def stage(_, destination):
            destination.touch(mode=0o600)
            copies.append(destination)

        def execute(args, timeout=30):
            if args[:2] == ['container', 'run']:
                self.assertEqual([p.name for p in copies], ['app-password', 'assertion-password'])
                self.assertTrue(all(p.is_file() for p in copies))
                public = copies[0].parent.parent / 'public'
                self.assertFalse(any('password' in entry.name for entry in public.iterdir()))
                self.assertFalse((public / 'assertion_replay.sh').exists())
                for name in integration.migration_ci.ASSERTION_SQL:
                    self.assertEqual((public / Path(name).name).read_bytes(), b'SELECT true;')
                events.append('boot')
                self.assertIn('--name', args)
                self.vm_name = args[args.index('--name') + 1]
                return ''
            self.assertFalse(any(p.exists() for p in copies))
            self.assertEqual(args[:-1], ['container', 'exec', '--user', 'postgres', self.vm_name,
                                        '/usr/bin/env', '-i', '/usr/bin/perl', '-e'])
            self.assertGreater(timeout, 30)
            events.append('clock')
            return 'clock stepped\n'

        self.command.side_effect = execute
        cleanup.side_effect = lambda *_: events.append('cleanup')
        def swift(_, env, name, mode, observe):
            self.assertEqual(name, self.vm_name)
            self.assertEqual(mode, 'fixture')
            self.assertEqual(name, 'sauna-integration-db-' + env['SAUNA_ASSERTION_RUN_ID'])
            self.assertEqual(Path(env['SAUNA_ASSERTION_PASSWORD_FILE']), copies[1].parent.parent / 'assertion-password')
            self.assertNotIn('PGPASSWORD', env)
            self.assertNotIn('SAUNA_LOCAL_AUTH', env)
            events.append('swift')
            return 0

        with patch.object(integration, 'stage_password', side_effect=stage), \
             patch.dict(integration.os.environ, {'SAUNA_ASSERTION_PASSWORD_FILE': 'other',
                         'PGPASSWORD': 'unused', 'SAUNA_LOCAL_AUTH': '1'}), \
             patch.object(integration, 'run_swift', side_effect=swift):
            self.assertEqual(integration.run_tests(), 0)
        self.assertEqual(events, ['boot', 'clock', 'swift', 'cleanup'])

    def test_missing_clock_change_stops_before_swift_and_cleans_up_without_diagnostics(self):
        cleanup = self.mock_vm()
        failures = ['', 'clock stepped\nsynthetic detail', RuntimeError('synthetic detail'),
                    subprocess.TimeoutExpired('synthetic detail', 50)]
        for failure in failures:
            with self.subTest(failure=failure), redirect_stderr(StringIO()) as errors, redirect_stdout(StringIO()) as notices, \
                 patch.object(integration, 'run_swift') as run:
                self.command.side_effect = ['', failure]
                with self.assertRaises((RuntimeError, subprocess.TimeoutExpired)):
                    integration.run_tests(restrict_employment_audit=True)
                run.assert_not_called()
                cleanup.assert_called_once()
                cleanup.reset_mock()
                self.assertEqual(errors.getvalue(), 'Local integration failed (restricted, guest clock change)\n')
                self.assertEqual(notices.getvalue(), 'Waiting for the disposable VM clock to change before starting Swift tests\n')

    def test_restricted_cli_preserves_swift_failure_and_does_not_observe_by_default(self):
        self.mock_vm()
        integration.os.environ.update(SAUNA_ASSERTION_RUN_ID='other', SAUNA_ASSERTION_PASSWORD_FILE='other')
        self.process.side_effect = [subprocess.CompletedProcess([], 0), subprocess.CompletedProcess([], 7)]
        with patch.object(integration.sys, 'argv', ['integration', '--restrict-employment-audit']), \
             patch.object(integration.signal, 'signal'), patch.object(integration, 'sample_database') as sample:
            self.assertEqual(integration.main(), 7)
            sample.assert_not_called()
        self.assertEqual(self.command.call_args_list[0].args[0][-1], 'restricted')
        self.assertEqual(self.process.call_args.kwargs['env']['PGDATABASE'], 'sauna_employment_worker_test')
        self.assertNotIn('SAUNA_ASSERTION_PASSWORD_FILE', self.process.call_args.kwargs['env'])
        self.assertNotIn('SAUNA_ASSERTION_RUN_ID', self.process.call_args.kwargs['env'])
        self.assertEqual(self.process.call_args.args[0][-2:],
                         ['--filter', 'executableStartsSyntheticEmploymentWorkerAndExitsWithSIGTERM'])
        self.assertEqual(self.stderr.getvalue(), 'Local integration failed (restricted, Swift tests)\n')

    def test_swift_timeout_stops_and_joins_observation_before_cleanup(self):
        events = []
        cleanup = self.mock_vm()
        cleanup.side_effect = lambda *_: events.append('cleanup')
        self.process.side_effect = [subprocess.CompletedProcess([], 0), subprocess.TimeoutExpired('synthetic detail', 1200)]

        def observe(name, database, stop):
            if stop.wait(2):
                events.append('stopped')

        with patch.object(integration, 'sample_database', side_effect=observe), self.assertRaises(subprocess.TimeoutExpired):
            integration.run_tests(observe=True)
        self.assertEqual(events, ['stopped', 'cleanup'])
        self.assertEqual(self.stderr.getvalue(), 'Local integration failed (fixture, Swift tests)\n')
        self.assertNotIn('synthetic detail', self.stdout.getvalue())

    def test_interrupted_monitor_startup_signals_stop_before_cleanup(self):
        cleanup = self.mock_vm()
        with patch.object(integration, 'ThreadPoolExecutor') as pool, patch.object(integration, 'threading') as threads:
            stop = threads.Event.return_value
            pool.return_value.__enter__.return_value.submit.side_effect = KeyboardInterrupt()
            cleanup.side_effect = lambda *_: stop.set.assert_called_once()
            with self.assertRaises(KeyboardInterrupt):
                integration.run_tests(observe=True)
            cleanup.assert_called_once()
        self.assertEqual(self.stderr.getvalue(), 'Local integration failed (fixture, observation)\n')

    def test_both_swift_and_cleanup_failures_are_reported_without_raw_diagnostics(self):
        self.mock_vm().side_effect = RuntimeError('synthetic detail')
        self.process.side_effect = [subprocess.CompletedProcess([], 0), subprocess.CompletedProcess([], 7)]
        with self.assertRaises(RuntimeError):
            integration.run_tests()
        self.assertEqual(self.stderr.getvalue().splitlines(), ['Local integration failed (fixture, Swift tests)',
                                                              'Local integration failed (fixture, VM cleanup)'])
        self.assertNotIn('synthetic detail', self.stdout.getvalue())

    def test_only_aggregate_counts_are_printed(self):
        self.command.side_effect = ['123456|4|1|100\n', '122000|3|2|100\n', '123000|0|0|100\n']
        stop = Mock()
        stop.wait.side_effect = [False, False, True]
        integration.sample_database('vm', 'database', stop)
        self.assertEqual(self.stdout.getvalue(), 'PostgreSQL samples=3 backwards=1 max_backwards_ms=2 peak_connections=4 '
                                                 'peak_lock_waiters=2 max_connections=100\n')
        self.assertEqual(self.stderr.getvalue(), '')

    def test_bad_observations_fail_closed_without_revealing_output_or_overriding_swift_failure(self):
        for sample, status in [('123456|2|0|100\nsynthetic detail', 0), ('123456|2|3|100', 0), ('123456|100|1|100', 7)]:
            with self.subTest(status=status), redirect_stderr(StringIO()) as errors:
                self.command.return_value = sample
                self.process.return_value = subprocess.CompletedProcess([], status)
                self.assertEqual(integration.run_swift([], {'PGDATABASE': 'database'}, 'vm', 'fixture', True), status or 1)
                expected = ['Local integration failed (fixture, observation)']
                if status:
                    expected.append('Local integration failed (fixture, Swift tests)')
                self.assertCountEqual(errors.getvalue().splitlines(), expected)
                self.assertEqual(self.stdout.getvalue(), '')

    def test_observation_timeout_keeps_only_completed_aggregates_and_fails_the_run(self):
        self.command.side_effect = ['123456|4|1|100\n', subprocess.TimeoutExpired('synthetic detail', 6)]
        with patch.object(integration, 'threading') as threading:
            threading.Event.return_value.wait.return_value = False
            self.assertEqual(integration.run_swift([], {'PGDATABASE': 'database'}, 'vm', 'restricted', True), 1)
        self.assertEqual(self.stdout.getvalue(), 'PostgreSQL samples=1 backwards=0 max_backwards_ms=0 peak_connections=4 '
                                                 'peak_lock_waiters=1 max_connections=100\n')
        self.assertEqual(self.stderr.getvalue(), 'Local integration failed (restricted, observation)\n')
