import contextlib
import io
import json
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import local_linux_api_db as probe


class LinuxProbeTests(unittest.TestCase):
    database = 'sauna_employment_worker_test'
    challenge_id = '10000000-0000-0000-0000-000000000001'
    response = 'HTTP/1.1 200 OK\r\n\r\n' + json.dumps({'challengeID': challenge_id})
    valid = f'18|127.0.0.1|{database}|t|1|1'

    def exercise(self, collector, result, *, exit_code=0):
        fixture = probe.fixture
        commands = []
        process = Mock()
        process.wait.return_value = exit_code
        process.poll.side_effect = [None, exit_code]

        def command(args, **_):
            commands.append(args)
            if args[:3] == ['container', 'network', 'inspect']:
                return json.dumps([{'configuration': {'mode': 'hostOnly'}, 'status': {'ipv4Subnet': '192.168.64.0/24'}}])
            if 'sauna-db' in args:
                source = next(x for x in args if 'target=/input,' in x).split('source=')[1].split(',')[0]
                self.assertIn(f'restricted) database={self.database}; [[ -z $run_id ]] ;;', (Path(source) / 'start.sh').read_text())
                for name in fixture.migration_ci.ASSERTION_INPUTS:
                    self.assertEqual(list(Path(source).rglob(Path(name).name)), [])
            if 'sauna-sql' in args:
                self.assertEqual([arg for arg in popen.call_args.args[0] if arg.startswith('PGDATABASE=')],
                                 ['PGDATABASE=' + self.database])
                self.assertEqual(args[-2], self.database)
                return result
            return ''

        with contextlib.ExitStack() as stack:
            def substitute(obj, attr, **kwargs):
                return stack.enter_context(patch.object(obj, attr, **kwargs))

            substitute(probe.platform, 'system', return_value='Darwin')
            substitute(probe.platform, 'machine', return_value='arm64')
            substitute(probe, 'validate_api_image')
            snapshot = {name: b'synthetic' for name in fixture.migration_ci.ASSERTION_INPUTS}
            snapshot.update({'db/schema.sql': b'', 'db/postgresql-prerequisites.json': b''})
            substitute(fixture.migration_ci, 'validated_inputs', return_value=snapshot)
            substitute(fixture, 'validate_schema')
            substitute(fixture.prerequisites, 'validate_manifest')
            substitute(fixture, 'approved_password', return_value=object())
            substitute(fixture, 'stage_password', side_effect=lambda _, destination: destination.touch(mode=0o600))
            substitute(fixture, 'command', side_effect=command)
            cleanup = substitute(fixture, 'cleanup')
            substitute(probe.subprocess, 'run', return_value=Mock(returncode=0))
            popen = substitute(probe.subprocess, 'Popen', return_value=process)
            http = substitute(probe, 'http_request', side_effect=['HTTP/1.1 200 OK', self.response])
            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            try:
                probe.verify('sauna-api:probe', 'collector' if collector else None, '192.168.64.2' if collector else None)
            finally:
                start = next(args for args in commands if 'sauna-db' in args)
                name = start[start.index('--name') + 1]
                label = start[start.index('--label') + 1]
                self.assertTrue(label.startswith(fixture.LABEL + '='))
                cleanup.assert_called_once_with(name, label.split('=', 1)[1])
            self.assertEqual(http.call_args.args[1:], ('POST', '/auth/passkeys/registration/options'))
            self.assertIn('kill -TERM', commands[-1][-1])
            process.wait.assert_called_once_with(timeout=15)
            return start, popen.call_args.args[0], next(args for args in commands if 'sauna-sql' in args)

    def test_api_and_sql_use_the_restricted_database_with_and_without_a_collector(self):
        for collector in (False, True):
            with self.subTest(collector=collector):
                start, api, check = self.exercise(collector, self.valid)
                self.assertEqual(start[-3:], ['sauna-db', '127.0.0.1', 'restricted'])
                self.assertEqual(start[start.index('--network') + 1], 'collector' if collector else 'none')
                self.assertNotIn('--publish', start)
                self.assertEqual([v for v in api if v.startswith('SAUNA_LOCAL_OTLP_HOST=')],
                                 ['SAUNA_LOCAL_OTLP_HOST=192.168.64.2'] if collector else [])
                self.assertIn('BIND_HOST=127.0.0.1', api)
                self.assertIn('PGHOST=127.0.0.1', api)
                self.assertIn('-U sauna_admin -d "$1"', check[-4])
                self.assertIn('-c "$2"', check[-4])
                self.assertIn(f"FROM public.webauthn_challenges WHERE id = '{self.challenge_id}'", check[-1])
                self.assertIn(f"FROM public.passkey_registration_intents WHERE challenge_id = '{self.challenge_id}'", check[-1])
                self.assertIn("NOT has_column_privilege('sauna_app', 'public.workspace_link_intents', 'challenge', 'SELECT')", check[-1])
                self.assertIn("NOT has_any_column_privilege('sauna_app', 'public.workspace_link_authorizations', 'INSERT')", check[-1])
                for name in ('intents', 'consumptions', 'authorizations', 'handoffs'):
                    self.assertIn(f"'public.workspace_link_{name}'", check[-1])
                self.assertIn("has_table_privilege('sauna_app', rel, 'DELETE,TRUNCATE')", check[-1])
                self.assertIn("has_any_column_privilege('sauna_app', rel, 'UPDATE')", check[-1])
                self.assertNotIn('PGPASSWORD', ' '.join(check))

    def test_missing_malformed_or_unsuccessful_registration_never_dispatches_sql(self):
        for response in ['HTTP/1.1 200 OK\r\n\r\n{}', self.response.replace('200 OK', '503 Unavailable'),
                         self.response.replace(self.challenge_id, 'not-a-uuid')]:
            with patch.object(probe.fixture, 'command') as command:
                with self.assertRaises(RuntimeError):
                    probe.verify_database('probe', response)
                command.assert_not_called()

    def test_health_cannot_substitute_for_both_rows_or_the_correct_database_and_grants(self):
        for result in [self.valid[:-1] + '0', self.valid.replace('|1|1', '|0|1'),
                       self.valid.replace('127.0.0.1', '0.0.0.0'), self.valid.replace('18|', '17|'),
                       self.valid.replace(self.database, 'sauna_atlas_replay'), self.valid.replace('|t|', '|f|')]:
            with self.subTest(result=result), self.assertRaisesRegex(RuntimeError, 'PostgreSQL 18'):
                self.exercise(False, result)

    def test_sigterm_failure_is_reported_after_a_successful_probe(self):
        with self.assertRaisesRegex(RuntimeError, 'SIGTERM'):
            self.exercise(True, self.valid, exit_code=1)

    def test_network_boundary_is_checked_before_staging(self):
        for mode, address in [('nat', '192.168.64.2'), ('hostOnly', '192.168.65.2')]:
            info = json.dumps([{'configuration': {'mode': mode}, 'status': {'ipv4Subnet': '192.168.64.0/24'}}])
            with self.subTest(mode=mode), contextlib.ExitStack() as stack:
                stack.enter_context(patch.object(probe.platform, 'system', return_value='Darwin'))
                stack.enter_context(patch.object(probe.platform, 'machine', return_value='arm64'))
                stack.enter_context(patch.object(probe, 'validate_api_image'))
                command = stack.enter_context(patch.object(probe.fixture, 'command', return_value=info))
                access = stack.enter_context(patch.object(probe.fixture, 'approved_password'))
                with self.assertRaisesRegex(RuntimeError, 'Collector'):
                    probe.verify('sauna-api:probe', 'collector', address)
                command.assert_called_once_with(['container', 'network', 'inspect', 'collector'])
                access.assert_not_called()
