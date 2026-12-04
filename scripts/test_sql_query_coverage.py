"""Keep production SQL coverage explicit while sqlc lacks system-catalog analysis."""
import hashlib
from pathlib import Path
import re
import textwrap
import unittest

import generate_queries

ROOT = Path(__file__).resolve().parents[1]
STRINGS = re.compile(r'"""[\s\S]*?"""|"(?:\\.|[^"\\])*"')
# These three unchanged statements require real PostgreSQL system columns/catalogs.
# Do not add a new exception without an actual sqlc probe and a reviewed rationale.
RETAINED = {
    'Sources/SaunaAPIDatabase/WorkspaceEmploymentStore.swift': {
        'c5929b7fd01a5fa4aece572db79252c7dbb2e33670d9c6a0f8e6842aea8dd83c',
        'e7f1b3c1c435c089ed5fa09073f194991aff5b3fff13ca5d78fda9bd360f39ca',
    },
    'Sources/SaunaAPIDatabase/LocalDatabase.swift': {
        'dcca4e8ea58ee6b59062dcc765b05c7fd83224fdadaecc810e8de49acd79ff93',
    },
}


def command_start(body):
    # Swift ordinary strings may spell a SQL comment's newline as a literal escape.
    candidate = body.replace(r'\n', '\n').replace(r'\r', '\r').replace(r'\t', '\t').lstrip()
    while candidate:
        if candidate.startswith('--'):
            candidate = candidate.partition('\n')[2].lstrip()
        elif candidate.startswith('/*'):
            depth, position = 1, 2
            while position < len(candidate) and depth:
                if candidate[position:position + 2] == '/*':
                    depth += 1; position += 2
                elif candidate[position:position + 2] == '*/':
                    depth -= 1; position += 2
                else:
                    position += 1
            if depth:
                return ''
            candidate = candidate[position:].lstrip()
        elif candidate.startswith('('):
            candidate = candidate[1:].lstrip()
        else:
            return candidate
    return ''


def raw_sql_literals(source):
    for match in STRINGS.finditer(source):
        literal = match[0]
        body = literal[3:-3] if literal.startswith('"""') else literal[1:-1]
        body = textwrap.dedent(body).strip()
        if re.match(r'(SELECT|INSERT|UPDATE|DELETE|WITH|BEGIN|COMMIT|ROLLBACK|VALUES|TABLE|CREATE|ALTER|DROP|TRUNCATE|SET|RESET|SHOW|CALL|DO|EXECUTE|PREPARE)\b', command_start(body), re.IGNORECASE):
            yield body


class SQLQueryCoverageTests(unittest.TestCase):
    def test_only_three_documented_statements_remain_handwritten(self):
        actual = {}
        count = 0
        for path in (ROOT / 'Sources').rglob('*.swift'):
            if 'Generated' in path.parts:
                continue
            queries = list(raw_sql_literals(path.read_text()))
            count += len(queries)
            if queries:
                actual[str(path.relative_to(ROOT))] = {
                    hashlib.sha256(sql.encode()).hexdigest() for sql in queries}
        self.assertEqual(actual, RETAINED)
        self.assertEqual(count, 3)

    def test_every_query_file_and_generated_namespace_is_wired(self):
        expected_inputs = {ROOT / f'db/queries/{name}.sql'
                           for _, _, name, _ in generate_queries.GROUPS}
        self.assertEqual(set((ROOT / 'db/queries').glob('*.sql')), expected_inputs)
        expected_outputs = {ROOT / f'Sources/{target}/Generated/{namespace}.swift'
                            for namespace, target, _, _ in generate_queries.GROUPS}
        self.assertEqual(set((ROOT / 'Sources').glob('*/Generated/*Queries.swift')), expected_outputs)

    def test_lowercase_comment_prefixed_and_raw_swift_sql_is_detected(self):
        samples = [
            'let q = "select 1"',
            'let q = "-- comment\\nselect 1"',
            'let q = #"/* comment */ SELECT 1"#',
            'let q = "/* outer /* inner */ comment */ select 1"',
            'let q = #"""\n -- comment\n with q as (select 1) select * from q\n """#',
            'let q = "(select 1)"',
        ]
        for sample in samples:
            with self.subTest(sample=sample):
                self.assertEqual(len(list(raw_sql_literals(sample))), 1)
        self.assertEqual(list(raw_sql_literals('let text = "selection is safe"')), [])

    def test_coverage_scan_catches_multiline_interpolation_and_transaction_sql(self):
        sample = 'let q = """\n SELECT id WHERE id=\\(id)\n """\nlet control = "BEGIN"'
        self.assertEqual(len(list(raw_sql_literals(sample))), 2)


if __name__ == '__main__':
    unittest.main()
