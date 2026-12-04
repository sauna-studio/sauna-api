"""The emitter must keep SQL types, positions and redaction intact."""
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import generate_queries as generator


def column(name, kind='text', nullable=False):
    return {'name': name, 'type': {'name': kind, 'schema': 'pg_catalog'},
            'not_null': not nullable, 'is_array': False}


def request():
    return {'sqlc_version': 'v' + generator.VERSION, 'queries': [{
        'name': 'ReadSession', 'cmd': ':one',
        'text': 'SELECT user_id, expires_at FROM public.auth_sessions WHERE token_hash = $1 AND origin = $2',
        'params': [{'number': 2, 'column': column('origin')},
                   {'number': 1, 'column': column('token_hash', 'bytea')}],
        'columns': [column('user_id', 'uuid'), column('expires_at', 'timestamptz')],
    }]}


class AuthQueryGenerationTests(unittest.TestCase):
    def test_parameter_numbers_define_binding_order_and_swift_types(self):
        output = generator.render(request(), 'fixture')
        self.assertIn('readSession(tokenHash: Data, origin: String)', output)
        self.assertLess(output.index('bindings.append(tokenHash)'), output.index('bindings.append(origin)'))
        self.assertIn('try bindings.append(tokenHash)', output)
        self.assertNotIn('try bindings.append(origin)', output)

    def test_projection_reordering_moves_each_named_field_decoder(self):
        value = request()
        value['queries'][0]['columns'].reverse()
        output = generator.render(value, 'fixture')
        self.assertIn('self.expiresAt = try cells[0].decode(Date.self)', output)
        self.assertIn('self.userID = try cells[1].decode(UUID.self)', output)

    def test_nullability_and_bigint_count_are_preserved(self):
        value = request()
        value['queries'][0]['columns'] = [column('credential_count', 'bigint'), column('revoked_at', 'timestamptz', nullable=True)]
        output = generator.render(value, 'fixture')
        self.assertIn('let credentialCount: Int64', output)
        self.assertIn('let revokedAt: Date?', output)
        self.assertIn('decode(Date?.self)', output)

    def test_unknown_type_arrays_and_non_catalog_types_stop_generation(self):
        for change in [{'type': {'name': 'money', 'schema': 'pg_catalog'}},
                       {'type': {'name': 'uuid', 'schema': 'public'}},
                       {'is_array': True}, {'is_sqlc_slice': True}]:
            with self.subTest(change=change):
                value = request()
                value['queries'][0]['columns'][0].update(change)
                with self.assertRaises((ValueError, KeyError)):
                    generator.render(value, 'fixture')

    def test_ambiguous_names_parameter_gaps_and_commands_are_rejected(self):
        values = []
        duplicate = request()
        duplicate['queries'][0]['columns'] = [column('user_id'), column('userID')]
        values.append(duplicate)
        missing = request()
        missing['queries'][0]['params'][0]['number'] = 3
        values.append(missing)
        command = request()
        command['queries'][0]['cmd'] = ':copyfrom'
        values.append(command)
        for value in values:
            with self.assertRaises(ValueError):
                generator.render(value, 'fixture')

    def test_row_descriptions_are_redacted_and_shape_is_checked(self):
        output = generator.render(request(), 'fixture')
        self.assertIn('guard cells.count == 2', output)
        self.assertIn('ReadSessionRow(<redacted>)', output)
        self.assertIn('var debugDescription: String { description }', output)

    def test_swift_literals_cannot_interpolate_sql_text(self):
        value = request()
        value['queries'][0]['text'] = 'SELECT \\#(notSwift) -- """#'
        output = generator.render(value, 'fixture')
        self.assertIn('unsafeSQL: ##"""', output)
        self.assertIn(value['queries'][0]['text'], output)

    def test_check_rejects_stale_or_missing_generated_artifact(self):
        with tempfile.TemporaryDirectory() as temporary:
            target = Path(temporary) / 'AuthQueries.swift'
            with patch.object(generator, 'generate', return_value={target: 'fresh'}), patch('sys.argv', ['generate_queries.py', '--check']):
                with self.assertRaises(SystemExit):
                    generator.main()
                target.write_text('stale')
                with self.assertRaises(SystemExit):
                    generator.main()
                target.write_text('fresh')
                generator.main()

    def test_swift_reserved_literal_names_are_escaped(self):
        value = request()
        value['queries'][0]['columns'] = [column('nil'), column('true'), column('false')]
        output = generator.render(value, 'fixture')
        self.assertIn('let `nil`: String', output)
        self.assertIn('let `true`: String', output)
        self.assertIn('let `false`: String', output)

    def test_nullable_annotation_handles_sqlc_comment_whitespace_and_only_outputs(self):
        value = request()
        value['queries'][0]['comments'] = [' sqlc-swift-nullable: user_id']
        output = generator.render(value, 'fixture')
        self.assertIn('let userID: UUID?', output)
        self.assertIn('tokenHash: Data, origin: String', output)
        self.assertIn('decode(UUID?.self)', output)

    def test_nullable_annotation_rejects_unknown_duplicate_and_obsolete_fields(self):
        for names in ['missing', 'user_id,user_id', 'expires_at']:
            value = request()
            value['queries'][0]['comments'] = [' sqlc-swift-nullable: ' + names]
            value['queries'][0]['columns'][1]['not_null'] = False
            with self.subTest(names=names), self.assertRaises(ValueError):
                generator.render(value, 'fixture')

    def test_identical_shapes_share_type_but_nullability_and_order_do_not(self):
        value = request()
        import copy
        first = value['queries'][0]
        second = copy.deepcopy(first);second['name'] = 'SameShape'
        third = copy.deepcopy(first);third['name'] = 'NullableShape';third['columns'][0]['not_null'] = False
        fourth = copy.deepcopy(first);fourth['name'] = 'ReorderedShape';fourth['columns'].reverse()
        value['queries'] += [second, third, fourth]
        output = generator.render(value, 'fixture')
        self.assertIn('typealias SameShapeRow = ReadSessionRow', output)
        self.assertIn('struct NullableShapeRow:', output)
        self.assertIn('struct ReorderedShapeRow:', output)

    def test_zero_binding_transaction_and_pg_catalog_types(self):
        value = request();q = value['queries'][0]
        q.update(name='BeginTransaction', text='BEGIN', cmd=':exec', params=[], columns=[])
        output = generator.render(value, 'fixture')
        self.assertIn('let bindings = PostgresBindings(capacity: 0)', output)
        self.assertNotIn('Row:', output)
        self.assertEqual(generator.swift_type(column('n', 'pg_catalog.int8')), 'Int64')
        self.assertEqual(generator.swift_type(column('n', 'int4')), 'Int')
        self.assertEqual(generator.swift_type(column('n', 'float8')), 'Double')

    def test_version_and_empty_metadata_are_rejected(self):
        value = request()
        value['sqlc_version'] = 'v0.0.0'
        with self.assertRaises(ValueError):
            generator.render(value, 'fixture')
        value = request()
        value['queries'] = []
        with self.assertRaises(ValueError):
            generator.render(value, 'fixture')


if __name__ == '__main__':
    unittest.main()
