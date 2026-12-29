import json
import os
import subprocess
import sys

import yaml
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import cancellation_database
import migration_ci as ci


class IsolatedMigrationSafetyTests(unittest.TestCase):
    def fixture(self, root):
        for name, content in {
            'db/schema.sql': 'CREATE TABLE fixture(id int);',
            'db/postgresql-prerequisites.json': json.dumps(ci.prerequisites.EXPECTED),
            'db/migrations/atlas.sum': 'h1:synthetic',
            'db/migrations/20261101000000_fixture.sql': 'CREATE TABLE fixture(id int);',
            'db/tests/001_fixture.sql': 'BEGIN; ROLLBACK;',
            'scripts/migration_replay.sh': '#!/bin/bash\nexit 0\n',
            'db/confirmation/001_candidates.sql': 'SELECT 1;',
            'db/confirmation/001_reader_grants.sql': 'SELECT 2;',
            'db/confirmation/002_allocations.sql': 'SELECT 4;',
            'db/confirmation/002_apply.sql': 'SELECT 5;',
            'db/confirmation/002_outcome.sql': 'SELECT 6;',
            'db/confirmation/002_writer_grants.sql': 'SELECT 7;',
            'scripts/confirmation_replay.sh': '#!/bin/bash\nexit 0\n',
            'scripts/fixtures/confirmation_candidates.sql': 'SELECT 3;',
            'scripts/fixtures/confirmation_effects.sql': 'SELECT 8;',
            'scripts/fixtures/cancellation_history.sql': 'SELECT 9;',
            'scripts/fixtures/refund_upgrade.sql': 'SELECT 18;',
            'db/upgrade/transfer_refund_bindings.sql': 'SELECT 19;',
            'scripts/refund_upgrade_replay.sh': '#!/bin/bash\nexit 0\n',
            'db/assertion/001_grants.sql': 'SELECT 24;',
            'db/assertion/002_verification.sql': 'SELECT 25;',
            'db/assertion/003_verify.sql': 'SELECT 26;',
            'scripts/assertion_replay.sh': '#!/bin/bash\nexit 0\n',
            'scripts/workspace_link_replay.sh': '#!/bin/bash\nexit 0\n',
            'db/cancellation/001_grants.sql': 'SELECT 10;',
            'db/cancellation/001_access.sql': 'SELECT 11;',
            'db/cancellation/002_accept.sql': 'SELECT 12;',
            'db/cancellation/002_allocations.sql': 'SELECT 14;',
            'db/cancellation/003_release.sql': 'SELECT 16;',
            'db/cancellation/003_release_grants.sql': 'SELECT 17;',
            'db/cancellation/004_dispatch.sql': 'SELECT 20;',
            'db/cancellation/004_dispatch_grants.sql': 'SELECT 21;',
            'db/cancellation/publish_mvp_policy.sql': 'SELECT 22;',
            'db/cancellation/005_receipt.sql': 'SELECT 23;',
            'db/cancellation/006_reservations.sql': 'SELECT 24;',
            'db/cancellation/007_facility.sql': 'SELECT 27;',
            'db/cancellation/008_facility_refunds.sql': 'SELECT 28;',
            'scripts/receipt_replay.sh': '#!/bin/bash\nexit 0\n',
            'scripts/refunded_release_replay.sh': '#!/bin/bash\nexit 0\n',
            'scripts/facility_cancellation_replay.sh': '#!/bin/bash\nexit 0\n',
            'scripts/reservation_history_replay.sh': '#!/bin/bash\nexit 0\n',
            'scripts/fixtures/reservation_history.sql': 'SELECT 24;',
            'scripts/policy_replay.sh': '#!/bin/bash\nexit 0\n',
            'scripts/dispatch_replay.sh': '#!/bin/bash\nexit 0\n',
            'scripts/release_replay.sh': '#!/bin/bash\nexit 0\n',
            'scripts/cancellation_replay.sh': '#!/bin/bash\nexit 0\n',
            'scripts/fixtures/cancellation_requests.sql': 'SELECT 13;',
            'scripts/fixtures/cancellation_allocations.sql': 'SELECT 15;',
        }.items():
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content)

    def test_invalid_or_zero_base_is_rejected_before_git(self):
        with patch.object(ci, 'command') as command:
            for value in ['HEAD', 'main', '0' * 40, 'a' * 39, 'A' * 40, 'a' * 40 + ';exit 0']:
                with self.subTest(value=value), self.assertRaises(RuntimeError):
                    ci.trusted_base(value)
            command.assert_not_called()

    def test_base_must_be_ancestor_and_contain_migration_history(self):
        value = 'a' * 40
        with patch.object(ci, 'command', side_effect=['', RuntimeError('not ancestor')]):
            with self.assertRaisesRegex(RuntimeError, 'not ancestor'):
                ci.trusted_base(value)
        with patch.object(ci, 'command', side_effect=['', '', 'db/migrations/atlas.sum\n']):
            with self.assertRaisesRegex(RuntimeError, 'no historical'):
                ci.trusted_base(value)

    def test_candidate_guard_can_run_as_a_future_trusted_base(self):
        base = ci.command(['git', 'rev-parse', 'HEAD']).strip()
        with tempfile.TemporaryDirectory() as temporary:
            trusted = Path(temporary)
            # A later CI run extracts only these files from the trusted commit.
            # Run the current source in that same isolated Python environment.
            for name in ('local_migrations.py', 'local_postgres.py'):
                (trusted / name).write_bytes((ci.ROOT / 'scripts' / name).read_bytes())
            result = ci.guard_with_base(base, trusted, ci.ROOT / 'db/migrations')
            self.assertEqual(result.returncode, 0, result.stderr or result.stdout)
            self.assertGreater(int(result.stdout.strip()), 0)

    def test_atlas_sum_symlink_is_rejected_before_any_atlas_execution_or_write(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.fixture(root)
            sentinel = root / 'outside-sentinel'
            sentinel.write_bytes(b'KEEP THIS EXACT VALUE')
            checksum = root / 'db/migrations/atlas.sum'
            checksum.unlink()
            checksum.symlink_to(sentinel)
            with patch.object(ci, 'ROOT', root), patch.object(ci, 'command', return_value=''), patch.object(ci, 'download_atlas') as download, patch.object(ci, 'verify_guard') as guard, patch('sys.argv', ['migration_ci.py', '--base', 'a' * 40]):
                with self.assertRaisesRegex(RuntimeError, 'symlink'):
                    ci.main()
                download.assert_not_called()
                guard.assert_not_called()
            self.assertEqual(sentinel.read_bytes(), b'KEEP THIS EXACT VALUE')

    def test_symlinked_sql_parent_and_untracked_inputs_are_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.fixture(root)
            real = root / 'real-tests'
            (root / 'db/tests').rename(real)
            (root / 'db/tests').symlink_to(real, target_is_directory=True)
            with patch.object(ci, 'ROOT', root), patch.object(ci, 'command', return_value=''):
                with self.assertRaisesRegex(RuntimeError, 'symlink'):
                    ci.validated_inputs()
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.fixture(root)
            with patch.object(ci, 'ROOT', root), patch.object(ci, 'command', side_effect=RuntimeError('untracked')):
                with self.assertRaisesRegex(RuntimeError, 'untracked'):
                    ci.validated_inputs()

    def test_confirmation_definitions_and_replay_fixtures_must_be_regular_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.fixture(root)
            directories = ['db/confirmation', 'db/cancellation', 'db/upgrade', 'scripts/fixtures']
            inputs = [p for d in directories for p in (root / d).glob('*.sql')]
            inputs.extend(root / name for name in ci.ASSERTION_INPUTS)
            for path in sorted(inputs):
                with self.subTest(path=path):
                    contents = path.read_bytes()
                    path.unlink()
                    path.symlink_to(root / 'db/schema.sql')
                    with patch.object(ci, 'ROOT', root), patch.object(ci, 'command', return_value=''):
                        with self.assertRaisesRegex(RuntimeError, 'symlink'):
                            ci.validated_inputs()
                    path.unlink()
                    path.write_bytes(contents)

    def test_each_assertion_input_must_be_tracked(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.fixture(root)
            for name in ci.ASSERTION_INPUTS:
                def check_tracked(args):
                    if args == ['git', 'ls-files', '--error-unmatch', '--', name]:
                        raise RuntimeError('untracked input')
                    return ''

                with self.subTest(path=name), patch.object(ci, 'ROOT', root), patch.object(
                    ci, 'command', side_effect=check_tracked
                ), self.assertRaisesRegex(RuntimeError, 'untracked input'):
                    ci.validated_inputs()

    def test_snapshot_excludes_git_local_secrets_and_unrelated_entries(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.fixture(root)
            for name in ['.git/config', '.local/secrets/never-read', 'db/migrations/unrelated.txt',
                         'db/confirmation/unreviewed.sql', 'db/cancellation/unreviewed.sql',
                         'scripts/fixtures/unreviewed.sql', 'db/assertion/unreviewed.sql']:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('NOT AN INPUT')
            with patch.object(ci, 'ROOT', root), patch.object(ci, 'command', return_value=''):
                snapshot = ci.validated_inputs()
            self.assertEqual(len(snapshot), 48)
            self.assertTrue(set(ci.ASSERTION_INPUTS).isdisjoint(ci.CONFIRMATION_INPUTS + ci.CANCELLATION_INPUTS))
            self.assertTrue(set(ci.ASSERTION_INPUTS).isdisjoint(cancellation_database.INPUTS))
            for name in ci.ASSERTION_INPUTS:
                (root / name).write_text('CHANGED AFTER SNAPSHOT')
            self.assertNotIn('scripts/fixtures/cancellation_history.sql', ci.CONFIRMATION_INPUTS)
            self.assertTrue(set(ci.CANCELLATION_INPUTS).isdisjoint(ci.CONFIRMATION_INPUTS))
            staged = root / 'stage'
            ci.stage_inputs(staged, snapshot)
            for name in ci.ASSERTION_INPUTS:
                self.assertEqual((staged / name).read_bytes(), snapshot[name])
            self.assertEqual(sorted(str(p.relative_to(staged)) for p in staged.rglob('*') if p.is_file()), [
                'audit-retention-apply.sql', 'audit-retention-marker.sql', 'audit-retention-preview.sql',
                'db/assertion/001_grants.sql', 'db/assertion/002_verification.sql', 'db/assertion/003_verify.sql',
                'db/cancellation/001_access.sql', 'db/cancellation/001_grants.sql', 'db/cancellation/002_accept.sql',
                'db/cancellation/002_allocations.sql',
                'db/cancellation/003_release.sql', 'db/cancellation/003_release_grants.sql',
                'db/cancellation/004_dispatch.sql', 'db/cancellation/004_dispatch_grants.sql',
                'db/cancellation/005_receipt.sql', 'db/cancellation/006_reservations.sql',
                'db/cancellation/007_facility.sql', 'db/cancellation/008_facility_refunds.sql',
                'db/cancellation/publish_mvp_policy.sql',
                'db/confirmation/001_candidates.sql', 'db/confirmation/001_reader_grants.sql',
                'db/confirmation/002_allocations.sql', 'db/confirmation/002_apply.sql',
                'db/confirmation/002_outcome.sql', 'db/confirmation/002_writer_grants.sql',
                'db/migrations/20261101000000_fixture.sql', 'db/migrations/atlas.sum', 'db/postgresql-prerequisites.json',
                'db/schema.sql', 'db/tests/001_fixture.sql', 'db/upgrade/refund_binding_state.sql',
                'db/upgrade/transfer_refund_bindings.sql',
                'prerequisites-bootstrap.sql', 'prerequisites-verify.sql',
                'replay.sh', 'scripts/assertion_replay.sh', 'scripts/cancellation_replay.sh',
                'scripts/confirmation_replay.sh', 'scripts/dispatch_replay.sh',
                'scripts/facility_cancellation_replay.sh',
                'scripts/fixtures/cancellation_allocations.sql', 'scripts/fixtures/cancellation_history.sql',
                'scripts/fixtures/cancellation_requests.sql',
                'scripts/fixtures/confirmation_candidates.sql', 'scripts/fixtures/confirmation_effects.sql',
                'scripts/fixtures/refund_upgrade.sql', 'scripts/fixtures/reservation_history.sql',
                'scripts/policy_replay.sh',
                'scripts/receipt_replay.sh', 'scripts/refund_upgrade_replay.sh',
                'scripts/refunded_release_replay.sh', 'scripts/release_replay.sh',
                'scripts/reservation_history_replay.sh', 'scripts/workspace_link_replay.sh'])
            # Later source edits cannot change already validated snapshot bytes.
            (root / 'db/schema.sql').write_text('CHANGED AFTER SNAPSHOT')
            self.assertEqual((staged / 'db/schema.sql').read_text(), 'CREATE TABLE fixture(id int);')

    def test_job_workspace_trust_is_exact_process_scoped_and_inherited_by_guard_children(self):
        workflow = yaml.safe_load((ci.ROOT / '.github/workflows/ci.yml').read_text())
        steps = workflow['jobs']['migrations']['steps']
        configured = [step for step in steps if 'GIT_CONFIG_COUNT' in step.get('env', {})]
        self.assertEqual(len(configured), 1)
        policy = configured[0]['env']
        self.assertEqual(policy['GIT_CONFIG_COUNT'], '1')
        self.assertEqual(policy['GIT_CONFIG_KEY_0'], 'safe.directory')
        self.assertEqual(policy['GIT_CONFIG_VALUE_0'], '${{ github.workspace }}')
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            home = root / 'home'
            home.mkdir()
            config = home / '.gitconfig'
            original_config = b'[user]\n    name = Synthetic Git Test\n'
            config.write_bytes(original_config)
            environment = {'PATH': os.environ['PATH'], 'HOME': str(home),
                           'XDG_CONFIG_HOME': str(home / '.config'), 'GIT_CONFIG_NOSYSTEM': '1'}
            repositories = [root / 'workspace', root / 'unrelated']
            for repository in repositories:
                subprocess.run(['git', 'init', '--quiet', str(repository)], env=environment, check=True, capture_output=True)
            local_config = (repositories[0] / '.git/config').read_bytes()
            # This upstream Git test fixture exercises the real ownership check
            # without changing host file ownership or needing a privileged user.
            environment['GIT_TEST_ASSUME_DIFFERENT_OWNER'] = '1'
            def inspect(repository, env):
                return subprocess.run(['git', '-C', str(repository), 'rev-parse', '--show-toplevel'], env=env, capture_output=True, text=True)
            self.assertEqual(inspect(repositories[0], environment).returncode, 128)
            scoped = dict(environment, GIT_CONFIG_COUNT=policy['GIT_CONFIG_COUNT'],
                          GIT_CONFIG_KEY_0=policy['GIT_CONFIG_KEY_0'], GIT_CONFIG_VALUE_0=str(repositories[0]))
            allowed = inspect(repositories[0], scoped)
            self.assertEqual(allowed.returncode, 0)
            self.assertEqual(allowed.stdout.strip(), str(repositories[0]))
            scopes = subprocess.run(['git', 'config', '--show-scope', '--get-all', 'safe.directory'], env=scoped, capture_output=True, text=True, check=True)
            self.assertEqual(scopes.stdout.strip(), 'command\t' + str(repositories[0]))
            child = subprocess.run([sys.executable, '-I', '-c',
                'import subprocess,sys; subprocess.run(["git","-C",sys.argv[1],"rev-parse","--show-toplevel"],check=True)', str(repositories[0])],
                env=scoped, capture_output=True, text=True)
            self.assertEqual(child.returncode, 0)
            self.assertEqual(inspect(repositories[1], scoped).returncode, 128)
            self.assertEqual(inspect(repositories[0], environment).returncode, 128)
            self.assertEqual(config.read_bytes(), original_config)
            self.assertEqual((repositories[0] / '.git/config').read_bytes(), local_config)

    def test_cleanup_refuses_foreign_label_and_never_deletes_other_containers(self):
        owner = 'owner'
        name = 'sauna-migration-ci-' + owner
        candidate = {'configuration': {'id': name, 'labels': {ci.LABEL: 'someone-else'}}}
        with patch.object(ci, 'command', side_effect=[name + '\n', json.dumps([candidate])]) as command:
            with self.assertRaisesRegex(RuntimeError, 'foreign'):
                ci.cleanup_apple(name, owner)
            self.assertEqual(command.call_count, 2)
        with patch.object(ci, 'command', return_value='sauna-postgres-local\n') as command:
            ci.cleanup_apple(name, owner)
            self.assertEqual(command.call_count, 1)

    def test_cleanup_accepts_auto_removal_only_after_confirming_absence(self):
        name = 'sauna-migration-ci-owner'
        owned = json.dumps([{'configuration': {'id': name, 'labels': {ci.LABEL: 'owner'}}}])
        for operation, prefix in [('inspect', []), ('delete', [owned])]:
            with self.subTest(operation=operation):
                results = [name, *prefix, RuntimeError('command failed'), name + '-other\n']
                with patch.object(ci, 'command', side_effect=results) as command:
                    ci.cleanup_apple(name, 'owner')
                self.assertEqual(command.call_args_list[-2].args[0][1], operation)
                self.assertEqual(command.call_args.args[0], ['container', 'list', '--all', '--quiet'])
                self.assertEqual(command.call_count, len(results))

    def test_cleanup_propagates_failures_when_absence_is_not_confirmed(self):
        name = 'sauna-migration-ci-owner'
        owned = json.dumps([{'configuration': {'id': name, 'labels': {ci.LABEL: 'owner'}}}])
        for operation, prefix in [('inspect', []), ('delete', [owned])]:
            for listing, expected in [(name, operation), (RuntimeError('list'), 'list')]:
                with self.subTest(operation=operation, expected=expected):
                    results = [name, *prefix, RuntimeError(operation), listing]
                    with patch.object(ci, 'command', side_effect=results) as command:
                        with self.assertRaisesRegex(RuntimeError, expected):
                            ci.cleanup_apple(name, 'owner')
                    self.assertEqual(command.call_count, len(results))

    def test_cleanup_does_not_treat_invalid_inspection_as_auto_removal(self):
        name = 'sauna-migration-ci-owner'
        for invalid, error in [('invalid JSON', ValueError), (subprocess.TimeoutExpired('inspect', 20), subprocess.TimeoutExpired)]:
            with self.subTest(error=error), patch.object(ci, 'command', side_effect=[name, invalid, '']) as command:
                with self.assertRaises(error):
                    ci.cleanup_apple(name, 'owner')
                self.assertEqual(command.call_count, 2)

    def test_cleanup_deletes_only_exact_owned_resource_after_readback(self):
        owner = 'owner'
        name = 'sauna-migration-ci-' + owner
        candidate = {'configuration': {'id': name, 'labels': {ci.LABEL: owner}}}
        with patch.object(ci, 'command', side_effect=[name + '\n', json.dumps([candidate]), '']) as command:
            ci.cleanup_apple(name, owner)
            self.assertEqual(command.call_args.args[0], ['container', 'delete', '--force', name])


if __name__ == '__main__':
    unittest.main()
