# sqlc query generation

## Inputs and output

`db/schema.sql` remains the schema source for Atlas. The five authentication queries live in `db/queries/auth.sql`. `sqlc.yaml` selects PostgreSQL and disables database-backed analysis. `scripts/generate_auth_queries.py` runs pinned sqlc1.31.1 with its built-in JSON generator, then emits `Sources/SaunaAPIIdentity/Generated/AuthQueries.swift`.

The Swift output is committed. Normal Swift builds need neither sqlc nor a network request for generation. CI regenerates and checks the committed output. This differs from OpenAPI generation, whose Swift output remains uncommitted.

The generation command downloads the official sqlc archive into a temporary directory and verifies the platform-specific SHA256 recorded in the script. It stages only the public config, schema, and query files. No database connection, credential, external plugin, Go toolchain, or intermediate JSON file is needed in the repository. Generation requires access to GitHub's release download service.

## Regeneration

Use Python3.11 or newer to regenerate after changing SQL, schema, or the emitter:

```sh
python3 scripts/generate_auth_queries.py
python3 scripts/generate_auth_queries.py --check
python3 -m unittest discover -s scripts -p 'test_generate_auth_queries.py' -v
swift build --force-resolved-versions
```

Run the full Swift integration suite against a fresh owned PostgreSQL18 VM using `python scripts/local_integration_db.py`. The helper reuses only the approved local app password file, preserves existing DBs, and publishes loopback55433. Run its separate `--restrict-employment-audit` check as documented in LOCAL_VALIDATION.md.

Generated files are not edited by hand. The check fails for missing or stale output. The header binds the output to the config, schema, and query bytes. Unknown types, arrays, embedded rows, unsupported query commands, duplicate generated field names, and noncontiguous parameter positions stop generation.

## Execution boundary

The emitter maps bytea to Data, text to String, uuid to UUID, bigint/int8 to Int64, bool to Bool, and timestamptz to Date. Nullable fields become optionals. SQL names and caller values remain separate: PostgresBindings owns the values in sqlc's parameter order. Result types and their positional decoders come from the same sqlc metadata. They validate the row's column count and redact both descriptions.

Generated code does not own connections or transactions. The existing authQuery, account locks, authenticationConnection, transaction lease, cancellation, rollback and error mapping remain the execution path. The five SQL statements retain the previous lock, origin, session-expiry and credential-revocation predicates. No migration or authorization factory is generated.

## Limits

The generator supports only the commands and types used by these authentication queries. Add mappings and behavioral tests when a new query needs another type. Do not map unknown types to String.

sqlc's built-in analysis is not PostgreSQL's complete semantic checker. The evaluation rejected an unknown SELECT column but accepted an unknown column inside COUNT. CI regeneration and Swift compilation do not replace execution on PostgreSQL18, concurrency tests, or security review. Query cardinality and authentication policy remain application responsibilities.

The selected tool is upstream [sqlc1.31.1](https://github.com/sqlc-dev/sqlc/releases/tag/v1.31.1), licensed under [MIT](https://github.com/sqlc-dev/sqlc/blob/v1.31.1/LICENSE). Its executable is downloaded for generation and is not redistributed in this repository. No source from the article's SQLite template or sqlc-gen-from-template is copied or required.

Decision: [ADR0026](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0026-sqlc-postgresnio-queries.md). Implementation: [Issue97](https://github.com/sauna-studio/sauna-api/issues/97).
