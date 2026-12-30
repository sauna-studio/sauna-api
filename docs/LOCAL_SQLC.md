# sqlc query generation

## Coverage

Production SQL is inventoried in Sources. There are 205 generated statements and three documented parser exceptions. Count the generated statements with `rg '^-- name:' db/queries/*.sql`.

| Namespace | Target | Statements | Source |
| --- | --- | ---: | --- |
| AuthQueries | SaunaAPIIdentity | 55 | db/queries/auth.sql |
| FacilityQueries | SaunaAPIDatabase | 24 | db/queries/facility.sql |
| CatalogQueries | SaunaAPIDatabase | 29 | db/queries/catalog.sql |
| InventoryQueries | SaunaAPIDatabase | 97 | db/queries/inventory.sql |

AuthQueries includes BEGIN, COMMIT and ROLLBACK. The existing connection layer still owns their ordering, cancellation and cleanup. Generating these fixed statements does not generate a new transaction manager.

The three handwritten statements remain unchanged in SQL and bind semantics: LocalDatabase.verify reads pg_roles; WorkspaceEmploymentStore.claimNextDue and finish use xmin. Actual sqlc1.31.1 offline probes fail with `relation "pg_roles" does not exist` and `column "xmin" does not exist`. No fake catalog or xmin column is added to db/schema.sql. [Issue102](https://github.com/sauna-studio/sauna-api/issues/102) tracks migration once supported. The coverage test pins these three exceptions and rejects new handwritten production statements.

Schema, forward-only migrations, bootstrap/admin scripts and independent test-fixture SQL stay outside the application-query generator. They define or verify the database rather than implement production store queries.

## Inputs and output

`db/schema.sql` remains the schema source for Atlas. `sqlc.yaml` selects the four query files and disables database-backed analysis. `scripts/generate_queries.py` runs pinned sqlc1.31.1 with its built-in JSON generator, then emits committed Swift into each target's Generated directory. Normal Swift builds need neither sqlc nor network access for generation. CI regenerates and checks all outputs. OpenAPI Swift output remains uncommitted.

The command downloads the official sqlc archive into a temporary directory and verifies its platform-specific SHA256. It stages only the public config, schema and query files. No credentials, external plugin, Go toolchain or committed intermediate JSON are required. Generation needs GitHub release download access.

## Regeneration

Use Python3.11 or newer after changing SQL, schema or the emitter:

```sh
python3 scripts/generate_queries.py
python3 scripts/generate_queries.py --check
python3 -m unittest discover -s scripts -p 'test_generate_queries.py' -v
python3 -m unittest discover -s scripts -p 'test_sql_query_coverage.py' -v
swift build --force-resolved-versions
```

Run the full Swift suite against a fresh owned PostgreSQL 18 VM with `python scripts/local_integration_db.py`. The helper reuses the approved local app password file and creates a separate temporary file for the assertion login. It preserves existing databases and publishes only on loopback port 55433. Its separate `--restrict-employment-audit` run verifies restricted-worker privileges. A skipped integration test provides no evidence of database behavior.

`CheckPasskeyConnection` checks the current login and transaction settings on each path. `LockVerificationAccount`, `CredentialForAuthentication`, and `AssertionCredential` call the [dedicated verification functions](LOCAL_MIGRATIONS.md#署名検証用の接続と公開鍵の権限) installed after schema creation. The queries declare the projected types explicitly. The application login cannot read the public key column or invoke those functions.

Use [the dedicated confirmation run](LOCAL_MIGRATIONS.md#入金照合ワーカーの接続試験) for `ConfirmationCandidates`, `ConfirmationApply`, and `ConfirmationOutcome`. It uses a separate disposable login. The role setup installs these functions after schema creation, so the queries declare all output types explicitly. PostgreSQL converts each timestamp to integer Unix microseconds before the generated Swift code decodes it as `Int64`. Both result queries bind the same fourteen values. Each caller passes its own generated row type to the shared decoder.

Use `python3 scripts/local_integration_db.py --cancellation-worker` for the customer reservation history, the customer receipt, six refund statements and seven inventory release statements. The executable first runs separate checks of the database, run ID, login and column privileges for the history and the release login. The history query annotates its seven item columns as nullable because pages leave them empty. The dispatch functions are installed separately from the schema. Their explicit casts need nullable annotations for the charge digest before dispatch, the refund ID or timestamp before reconciliation, and the result when a write has no matching target. The [dispatch tests](../Tests/SaunaAPIServerTests/CancellationRefundDatabaseTests.swift) exercise these cases with a dedicated login. The [release tests](../Tests/SaunaAPIServerTests/CancellationReleaseDatabaseTests.swift) use a different login. Both completion paths and both historical lookups return resolution and release times in integer microseconds.

Generated files are not edited by hand. Missing or stale outputs fail the check. Their headers bind the output to config, schema and query bytes. Unsupported types, arrays, embedded rows, ambiguous field names and parameter-position gaps stop generation.

## Types and execution

The emitter maps bytea to Data, text to String, uuid to UUID, bigint/int8 to Int64, integer/int4 to native Int, float8 to Double, bool to Bool and timestamptz to Date. PostgreSQL integer values fit the supported64-bit Swift targets. Nullable parameters and columns remain optionals. Values go into PostgresBindings in sqlc's actual parameter-number order, including repeated named parameters. No caller value is inserted into SQL text.

Result fields and decoders share sqlc metadata. Identical ordered field names and types, including Optional, share a generated row type through aliases. Catalog/inventory helpers receive each query's concrete generated Row.Type. Changing one projection's names, order or types therefore requires fixing its helper call rather than silently using a stale tuple decoder. Rows check column count and redact descriptions.

The existing authQuery, account locks, lease, rollback and timeout paths execute the queries. Lock-then-clock CTEs, independently committed nonce consumption, session/member predicates, catalog filter placement and inventory post-lock reauthorization remain intact. No migration, verified-subject factory or authorization policy is generated.

## Nullable inference limits

sqlc1.31.1 incorrectly marks nested LEFT JOIN catalog and facility sentinel columns and unbounded int4range lower/upper results as NOT NULL. These queries contain `sqlc-swift-nullable:` projection annotations. The emitter only relaxes named output columns to Optional. It rejects unknown or duplicate fields and fails if sqlc already reports the field nullable, forcing an obsolete annotation to be removed. Parameter types and SQL execution are not weakened.

[Issue101](https://github.com/sauna-studio/sauna-api/issues/101) tracks this workaround, its upstream recheck trigger and removal conditions. Regressions cover actual empty staff catalogs, whole-resource allocation/read/release, shared seats and emitter mutation cases. Do not replace NULL with a default or rewrite authorization semantics to accommodate inference.

sqlc's built-in analysis is not PostgreSQL's complete semantic checker. Evaluation rejected an unknown SELECT column but accepted an unknown column inside COUNT. Regeneration does not replace real PG18, concurrency or security tests.

Tool: [sqlc1.31.1](https://github.com/sqlc-dev/sqlc/releases/tag/v1.31.1), [MIT](https://github.com/sqlc-dev/sqlc/blob/v1.31.1/LICENSE). The downloaded executable is not redistributed. Decision: [ADR0026](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0026-sqlc-postgresnio-queries.md). Initial adoption: [Issue97](https://github.com/sauna-studio/sauna-api/issues/97). This expansion: [Issue100](https://github.com/sauna-studio/sauna-api/issues/100).
