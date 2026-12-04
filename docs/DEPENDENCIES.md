# API dependency catalogue

2026-11-17の最新ユーザー指示により、Saunaのtargetが直接使うproductとbuild pluginに必要なpackage宣言だけを残す。将来用catalogueの宣言維持方針は更新された。保持するtarget/product参照は明示し、推移依存で到達するmoduleのpackage宣言やtarget edgeは重複して追加しない。実際のgraphはPackage.swift / Package.resolvedを正本とする。

## Current sqlc query generation

2026-12-04のユーザー選択により、最初の認証5クエリに続き、移行可能なproduction52文をsqlc1.31.1の組込みJSON解析とリポジトリ内Python生成器へ移行する。system catalog/xmin非対応3文はIssue102で追跡し、nullable推論の明示指定はworkaround Issue101で追跡する。swift-sql、swift-postgresqlとその推移依存を削除し、graphは37pinとなる。旧136pinから残すpackageのrevision/versionは変更しない。取得不能なswift-compositions、swift-atoms、swift-molecules、swift-isoへの参照やbranch pinは残さない。

生成するのはPostgresQueryの型付き引数・bindと結果行デコーダーであり、接続・transaction・timeoutは既存PostgresNIOのままとする。sqlcの公式Swift generatorや外部template pluginには依存しない。公式MIT releaseの実行ファイルはgeneration時にSHA256検証して一時保存し、Swift runtime依存へ追加しない。[生成手順と保証範囲](LOCAL_SQLC.md)と[ADR0026](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0026-sqlc-postgresnio-queries.md)を参照する。

以下のSQL関連記述と136pinの検証は、この移行前の履歴である。最新graphはPackage.swift/Package.resolvedを正本とする。

## Historical 2026-12-04 dependency update before sqlc

[Issue97](https://github.com/sauna-studio/sauna-api/issues/97) tracks the current update and inaccessible upstream repositories. The lock has136 pins. It changes19 existing pin states and adds one package. A swift-system URL normalization preserves its version and revision.

The direct release requirements are OpenAPI Generator1.14.4, Runtime1.13.4, Hummingbird2.29.0, SwiftOTel1.6.1, and WebAuthn1.0.0-beta.4. The OpenAPI Hummingbird adapter remains2.1.0. WebAuthn beta.4 includes [GHSA-6hhq-f689-wcc5](https://github.com/brokenhandsio/swift-webauthn/security/advisories/GHSA-6hhq-f689-wcc5) and requires CBOR1.0.0-rc.1. Sauna retains bounded CBOR decoding, duplicate-key rejection, and its ES256 validation before upstream verification.

PostgresNIO uses fork revision `5fd1e07d95529f39a785634600259f4013ee8dd2`. Its difference from the previous `1b9c2a8` revision changes only AGENTS.md. [Upstream PR698](https://github.com/vapor/postgres-nio/pull/698) remains unmerged, so the fork's query, COPY, and listener fixes remain necessary. Issue48 continues to track removal.

SwiftOTel1.6.1 adds `swift-otel-semantic-conventions` at revision `b364ec4f8fc03dc45c09d32015d8ffd9776c6ea4`. Its [LICENSE.txt](https://github.com/swift-otel/swift-otel-semantic-conventions/blob/b364ec4f8fc03dc45c09d32015d8ffd9776c6ea4/LICENSE.txt) is Apache-2.0. Its [NOTICE.txt](https://github.com/swift-otel/swift-otel-semantic-conventions/blob/b364ec4f8fc03dc45c09d32015d8ffd9776c6ea4/NOTICE.txt) records source attributions. Span defaults now include the source filename, function, line, and instrumentation module. Resource defaults include the SDK name, language, and version. These are static code metadata. The collector remains explicitly enabled by local configuration. Logs, metrics, and request propagation remain disabled by Sauna's existing setup.

OpenAPIKit stays on the latest compatible6.x release because OpenAPI Generator1.14.4 requires6.x. Adopting7.x requires an upstream generator update. This is an upstream compatibility constraint.

The21 Python validation packages match the latest PyPI versions checked on2026-12-04. Changed packages are PyYAML6.0.4, pydantic2.14.4, pydantic_core2.50.5, pydantic-settings2.16.4, and pglast8.9. The migration workflow's separate pglast pin also uses8.9.

Ordinary `swift package update` fails because swift-compositions/swift-sql returns404. The official swift-postgresql endpoint and many swift-atoms, swift-molecules, and swift-iso transitive repositories also return404. Available cached repository remotes were refreshed before a local `swift package --skip-update update`. Inaccessible repositories retain cached revisions. This local resolution cannot establish that their branches are current or that a clean CI checkout can fetch them. No mirror, replacement fork, authentication change, or vendored source is introduced. See LOCAL_VALIDATION.md for executed checks.

## Historical SQL and retained error-response boundaries

Package/target間の推移依存の重複を避け、残す参照は`.target(name:)` / `.product(name:package:)`を明示する。SQL Macros/Foundation Integration、Contract runtime、HummingbirdTesting、OpenAPI pluginとPostgresNIO修正forkは必要なproduct/宣言として維持する。

SQL描画は公式[swift-compositions/swift-postgresql@837a5c0](https://github.com/swift-compositions/swift-postgresql/tree/837a5c0d43b495372c17de08d5f187f6819601b0)の`PostgreSQL SQL` productを使用する。旧zunda-pixel branchを置き換え、PostgresNIO traitと同期engineをリンクしない。上流は新しいISO9075 Reader/Database要件とclosure lifetime対処を含むが、Saunaが使うのは描画だけでありengine実行を検証済みとは扱わない。採用sourceはApache-2.0、[LICENSE.md](https://github.com/swift-compositions/swift-postgresql/blob/837a5c0d43b495372c17de08d5f187f6819601b0/LICENSE.md)、別NOTICEなし。

上流のPostgresQuery変換initializerはpackage-privateになったため、AuthTypedQueries内で認証クエリが使うblob/text/uuidだけをPostgresBindingsへ渡す。SQL文字列と値は分離し、その他の型と描画失敗は固定AuthenticationError.unavailableで拒否する。既存の非同期transaction lease、失効predicate、FOR UPDATE、DB時刻は維持する。新しい値型を使うクエリには、その型のbind実装と回帰が必要である。

OpenAPI Runtime1.13.4の406 ProblemDetailsが入力を反映するため、PublicErrorMiddlewareでthrowされたエラーは400...599のstatus codeだけを標準Statusへ変換し、body/headerを返さない。未知エラーは空500、キャンセルは伝播する。正常returnされたtyped503・認証problem・cookieは保持する。これは依存の旧版固定ではなく、Saunaの公開応答policyである。

追加のlock再生成でswift-sqlを`18b0dcc3bff13d25bbe0e6d36defe59192d341c3`へ更新した。上流のSQL Test Supportが新しいtest library群へ移行したため23pin増え、graphは135pinとなる。追加packageは各固定revisionのApache-2.0ライセンスを確認済み。Saunaが選ぶSQL / SQL Macros / SQL Foundation Integrationのproduction targetへ依存edgeは追加されず、認証SQLのbind・transaction境界も変更しない。他の既存pinは維持する。

WebAuthnは`from: "1.0.0-beta.4"`とし、lockはPR128とGHSA-6hhq-f689-wcc5修正を含む`cc30f39fa2c5e9dafcabc957c5a5ed6dcecf40bd`を使う。PostgresNIO修正forkも維持する。SQL旧版lock/Runtime旧版への一時復元は以下の履歴であり、現在のgraphはPackage.swift/Package.resolvedを参照する。[Issue86](https://github.com/sauna-studio/sauna-api/issues/86)で移行と検証結果を追跡する。

## Historical 2026-11-17 manifest cleanup and compatible locks

未使用のArgumentParser、Currency、HummingbirdAuth、PostgresKit、JWTKit、Cloudflare、HummingbirdPostgres、Valkey、UUIDV7の9宣言を削除した。NIO、HTTPTypes、ServiceLifecycle、Crypto、Tracing、ISO9075などは直接importするため維持する。未使用機能を有効化する変更ではない。

[Issue86](https://github.com/sauna-studio/sauna-api/issues/86)でSQL依存の互換性を追跡する。swift-postgresql `e5dca9dca136f5dd646bc98e2f3cdf1090430e26` の旧Reader/Database witnessはISO9075 `86e897d6939562fc13a02ed443e3bf110e311821`のgeneric Thrown/Failure要件を満たさない。当時はISO9075 `a8e0f3223cd0046adbd8545e7a290f61c12f6048`、SQL `76b61c7adfa3159dba5353a8f8b05110112d0050` の互換組合せへ戻して検証した。現在のユーザー更新lockではこの2pinが更新されており、今回のWebAuthn固定では変更していない。manifestのrevision指定とtargeted revision resolveは下位packageのmain指定と競合するため採用しない。依存更新時は既存の互換stateを保持し、graph整理後もこの2 stateが一致することを確認する。無制約の全branch更新を合格済みと扱わない。

当時WebAuthnはtag順序制約のためmanifestを`exact: "1.0.0-beta.3"`へ固定し、`38b75016ed3550c7b08b70af05538a807f507285`を保持する。[上流Issue135](https://github.com/brokenhandsio/swift-webauthn/issues/135)で`1.0.0-beta-2`タグ削除を依頼した。Issue135の対応で競合タグは削除済みで、現在は`from:`へ戻している。通常resolveとbuild/testで旧beta-2とSwiftCBORへ戻っていないことを確認する。検証は `swift build --force-resolved-versions` / `swift test --force-resolved-versions` と使い捨てPostgreSQL18で実行する。

恒久対応はclosure lifetime修正を維持したPostgreSQL adapterの新protocol対応を採用し、SQL/ISO9075を一緒に更新して通常resolve、frozen build/test、TypedSQLAdapterTestsと実DB統合を通すこと。依存更新と上流対応を再確認の契機とし、保持制約が不要になった時点でIssue86を解消する。

## Historical catalogue adoption (before 2026-11-17 cleanup)

Baseline PR #43 selects Hummingbird, OpenAPI Generator (build plugin), Runtime/adapter, PostgresNIO, Crypto and Logging. NIO/HTTPTypes/ServiceLifecycle are also transitively linked through that foundation. The dependency catalogue declares additional packages without selecting all their products. Stacked authentication PR #44 explicitly uses WebAuthn, new CBOR, the swift-postgresql PostgresNIO trait/rendering bridge, swift-sql/ISO and NIO/HTTPTypes/ServiceLifecycle. No old SwiftCBOR parser remains in the locked graph.

blindlog参照のCurrency型も将来の通貨型利用に備えて宣言するが、現行のISO通貨文字列/minor整数契約は変更しない。

ArgumentParser、HummingbirdAuth、PostgresKit、JWTKit、Cloudflare、HummingbirdPostgres、Valkey、UUIDV7もユーザー指示で先に宣言する。宣言だけでclient・exporter・認証・外部送信を有効化しない。JWTやGoogleログインをPasskeyの代替認証として追加しない。API key・外部秘密鍵が必要になる処理は実装開始時にユーザーへ確認する。

## Local HTTP tracing

PR #70 selects SwiftOTel 1.6.0 with the `OTLPHTTP` trait and makes the existing Swift Distributed Tracing 1.7.3 pin direct. SwiftOTel provides the exporter and service lifecycle. The `Tracing` product lets the API create spans with generated operation IDs and HTTP response codes. The gRPC exporter and its three gRPC pins are omitted. Export starts only when `SAUNA_LOCAL_OTLP_HOST` is set for the trusted local Collector described in [Local development](LOCAL_DEVELOPMENT.md).

When the local exporter is removed or replaced, remove its bootstrap and the unused `OTel` product. Drop the direct `Tracing` declaration only after the last direct import is removed. Regenerate the lock and verify the supported trace path or its intentional removal.

## 積み重ねた依存PR

The selected WebAuthn source is now merged [upstream PR #128](https://github.com/brokenhandsio/swift-webauthn/pull/128), merge commit `38b75016ed3550c7b08b70af05538a807f507285`. Package.swift declares the official release with `from: "1.0.0-beta.3"`, replacing the temporary consumer fork. Package.resolved locks that release to the same merge commit; the manifest allows compatible versions below 2.0.0. Upstream incorporates Crypto 5 support, standard-library Base64/hex helpers and safe byte conversions; no consumer compatibility patch or public verified-result initializer is carried forward. [Issue49](https://github.com/sauna-studio/sauna-api/issues/49) continues to track the separate excludeCredentials adapter and remaining migration verification.

Upstream removed the conflicting `1.0.0-beta-2` tag in [Issue135](https://github.com/brokenhandsio/swift-webauthn/issues/135). The temporary exact pin is removed; use ordinary `swift package resolve` and retain Package.resolved. WebAuthn remains `1.0.0-beta.3` at `38b75016`, with brokenhandsio/swift-cbor and no old SwiftCBOR. Avoid unrelated pin changes during regeneration.

The directly used CBOR product is pinned to brokenhandsio/swift-cbor **0.3.0**, matching the merged WebAuthn minimum. The existing bounded framing, maximumDepth16, duplicate-key rejection, signature/UV/RP/origin checks and typed consumer verification results are retained. Old SwiftCBOR is absent from the graph. Historical fork checks below describe their original revisions and do not validate this migration.

[PostgresNIO fork PR1](https://github.com/sauna-studio/postgres-nio/pull/1)の初期async query修正を、[fork PR4](https://github.com/sauna-studio/postgres-nio/pull/4)でFuture query/send/prepare/execute/close、async prepared/COPY、legacy listener、直接PostgresClient書き込みへ拡張する。採用revisionは`1b9c2a873ee6c5dfa33bdb0370f3537c361e801f`。write受理と操作結果を別のpromiseとして管理し、既存Future facadeのerror変換とlistenerの完了規約を維持する。専用read-only embedded CIとローカル実DB検証を区別し、上流追従mainとdeploy/secret依存workflowは変更しない。[Issue48](https://github.com/sauna-studio/sauna-api/issues/48)は上流採用・fork解消まで継続する。

swift-postgresqlはユーザー指定`fix-postgresql-closure-lifetime`とPostgresNIO trait、swift-sqlは指定`main`を利用し、いずれもlockfileのrevisionを確認する。fork間で同じpackage identityを重複導入せず、最終graphをresolve/build/testで検証する。外部依存のPRと最新HEADのCodex/CIが完了するまでmainへ取り込まない。

## 検証

Use `swift package resolve` and `swift test --force-resolved-versions` when changing actual dependencies. The current graph has 37 resolved pins. Historical test counts below apply to their recorded revisions. Validate current changes against the latest head.

For documentation-only corrections, validate locked-source/license evidence, links, repository policy and diff. Dependency changes also require the current graph's application build/tests. Database integration tests require the approved private password file; an unconfigured skip is not a successful database check.

新しい外部ライブラリは公式を優先し、必要なfork修正は再現・最小差分・独立レビューを伴う。ライブラリの全機能を検証済みとは扱わず、既存の権限・Secrets・本番deployを追加しない。

## Historical catalogue validation snapshot (before Issue48 expansion)

WebAuthn PR128 compatibility revision `0d1a4e6408f0a611a98b408ab6a465e40303ac7c` requires Swift6.4 and uses native Swift literal replacement/padding. CBOR0.2.0 is pinned to `52432a1118bcbabb9a973330c3af85d8ddf3f015`; PostgresNIO fork revision `5722f49dad5eb951522afafa57320ad3f9ea69d2` is retained on merged sauna-1.33.2 history. That historical lock had 130 pins and contained no old SwiftCBOR.

The catalogue baseline passed38 real-PostgreSQL host tests. The downstream authentication implementation passed67 real-PostgreSQL tests on the consolidated revision; independent Review reran67 on the same runtime sources before the compiler-policy-only consolidation. The fork passed65 strict native and exact-snapshot Apple-container/Linux tests. These results do not replace latest-HEAD GitHub CI and Codex review.

SwiftPM6.4 currently warns that transitive upstream PostgresNIO URLs and the directly pinned fork share one identity. Package.resolved selects exactly one reviewed fork revision; no second PostgresNIO is linked. This is a known package-resolution warning, separate from intentional unused catalogue declarations. A future SwiftPM update may require public URL mirrors or upstream adoption of PR698; current own-source warning-as-error policy remains enabled.


## Historical locked direct dependency evidence

The following table is the historical technical source/license inventory of the 26 direct declarations before the 2026-11-17 cleanup, not a claim that all transitive packages or every feature is used or verified. Evidence was read from each cached Git object at the exact Package.resolved revision (`git ls-tree` and `git show revision:path`), including full license text, appended exceptions and present NOTICE files. Source/target declarations were checked separately; version labels and the old blindlog reference do not substitute for locked source evidence.

A = selected by catalogue baseline PR43 (including its build plugin). B = already transitively used by that foundation and explicitly selected in PR44. C = declared/locked in PR43, with runtime or macro products selected by stacked authentication PR44. D = declared by the user instruction for future work, with no product selected by a Sauna target in either implementation. E = selected by PR70 for opt-in local HTTP tracing. Declaration alone does not activate external clients, exporters or authentication mechanisms.

| Direct package | Exact locked source | Actual adoption scope | Observed license and evidence |
| --- | --- | --- | --- |
| swift-cbor | [`6ee2fa73aa6470fd1b6364757b88fdb2602ca4f5`](https://github.com/brokenhandsio/swift-cbor/tree/6ee2fa73aa6470fd1b6364757b88fdb2602ca4f5) | C: PR44 CBOR verification | MIT; [LICENSE](https://github.com/brokenhandsio/swift-cbor/blob/6ee2fa73aa6470fd1b6364757b88fdb2602ca4f5/LICENSE) |
| swift-nio | [`6db9d9abd92ad7399b8a564cafbb87d3507245fa`](https://github.com/apple/swift-nio/tree/6db9d9abd92ad7399b8a564cafbb87d3507245fa) | B: transitive server/database; explicit PR44 | Apache-2.0; [LICENSE.txt](https://github.com/apple/swift-nio/blob/6db9d9abd92ad7399b8a564cafbb87d3507245fa/LICENSE.txt); [NOTICE.txt](https://github.com/apple/swift-nio/blob/6db9d9abd92ad7399b8a564cafbb87d3507245fa/NOTICE.txt) |
| swift-http-types | [`bff4b6903cdc99dda49649dd52f46c11cfd3ed50`](https://github.com/apple/swift-http-types/tree/bff4b6903cdc99dda49649dd52f46c11cfd3ed50) | B: transitive HTTP; explicit PR44 | Apache-2.0; [LICENSE.txt](https://github.com/apple/swift-http-types/blob/bff4b6903cdc99dda49649dd52f46c11cfd3ed50/LICENSE.txt); [NOTICE.txt](https://github.com/apple/swift-http-types/blob/bff4b6903cdc99dda49649dd52f46c11cfd3ed50/NOTICE.txt) |
| swift-service-lifecycle | [`a18ee16b8039866fd919bdb4e8e906882d4ecc75`](https://github.com/swift-server/swift-service-lifecycle/tree/a18ee16b8039866fd919bdb4e8e906882d4ecc75) | B: transitive lifecycle; explicit PR44 | Apache-2.0; [LICENSE.txt](https://github.com/swift-server/swift-service-lifecycle/blob/a18ee16b8039866fd919bdb4e8e906882d4ecc75/LICENSE.txt); [NOTICE.txt](https://github.com/swift-server/swift-service-lifecycle/blob/a18ee16b8039866fd919bdb4e8e906882d4ecc75/NOTICE.txt) |
| swift-argument-parser | [`6a52f3251125d74daf04fcbd5e6f08a75d074382`](https://github.com/apple/swift-argument-parser/tree/6a52f3251125d74daf04fcbd5e6f08a75d074382) | D: declared, no selected Sauna product | Apache-2.0 + Runtime Library Exception; [LICENSE.txt](https://github.com/apple/swift-argument-parser/blob/6a52f3251125d74daf04fcbd5e6f08a75d074382/LICENSE.txt) |
| swift-currency | [`476562c17ec5ed2d96794f13a24df86eb7bf96b5`](https://github.com/zunda-pixel/swift-currency/tree/476562c17ec5ed2d96794f13a24df86eb7bf96b5) | D: declared; current currency contract unchanged | Apache-2.0; [LICENSE](https://github.com/zunda-pixel/swift-currency/blob/476562c17ec5ed2d96794f13a24df86eb7bf96b5/LICENSE) |
| hummingbird-auth | [`b94ab03d76ce9d7c7162fbf8898d76877f623392`](https://github.com/hummingbird-project/hummingbird-auth/tree/b94ab03d76ce9d7c7162fbf8898d76877f623392) | D: declared; no alternate login enabled | Apache-2.0; [LICENSE.txt](https://github.com/hummingbird-project/hummingbird-auth/blob/b94ab03d76ce9d7c7162fbf8898d76877f623392/LICENSE.txt) |
| postgres-kit | [`139b0c4712d97eaec09d97afd592d394cdb9dbde`](https://github.com/vapor/postgres-kit/tree/139b0c4712d97eaec09d97afd592d394cdb9dbde) | D: declared; existing PostgresNIO pool retained | MIT; [LICENSE](https://github.com/vapor/postgres-kit/blob/139b0c4712d97eaec09d97afd592d394cdb9dbde/LICENSE) |
| jwt-kit | [`8bda2e7fe7d0e48f98b9d33d5e0b360fe9a5368d`](https://github.com/vapor/jwt-kit/tree/8bda2e7fe7d0e48f98b9d33d5e0b360fe9a5368d) | D: declared; no JWT session authentication | MIT; [LICENSE](https://github.com/vapor/jwt-kit/blob/8bda2e7fe7d0e48f98b9d33d5e0b360fe9a5368d/LICENSE) |
| cloudflare-swift | [`ed1ec02c70cdf301159d7a770b91d4c70763f81b`](https://github.com/zunda-pixel/cloudflare-swift/tree/ed1ec02c70cdf301159d7a770b91d4c70763f81b) | D: declared; no Cloudflare client/deployment | Apache-2.0; [LICENSE](https://github.com/zunda-pixel/cloudflare-swift/blob/ed1ec02c70cdf301159d7a770b91d4c70763f81b/LICENSE) |
| hummingbird-postgres | [`c1674a4eaef71440df8a05538d937eb0e6609227`](https://github.com/hummingbird-project/hummingbird-postgres/tree/c1674a4eaef71440df8a05538d937eb0e6609227) | D: declared; no integration selected | Apache-2.0; [LICENSE](https://github.com/hummingbird-project/hummingbird-postgres/blob/c1674a4eaef71440df8a05538d937eb0e6609227/LICENSE), [LICENSE.txt](https://github.com/hummingbird-project/hummingbird-postgres/blob/c1674a4eaef71440df8a05538d937eb0e6609227/LICENSE.txt) |
| valkey-swift | [`541f50f8cb89fe8e15dbb50331be45f60a1d2f98`](https://github.com/valkey-io/valkey-swift/tree/541f50f8cb89fe8e15dbb50331be45f60a1d2f98) | D: declared; no Valkey client/store | Apache-2.0; [LICENSE.txt](https://github.com/valkey-io/valkey-swift/blob/541f50f8cb89fe8e15dbb50331be45f60a1d2f98/LICENSE.txt); [Notice.txt](https://github.com/valkey-io/valkey-swift/blob/541f50f8cb89fe8e15dbb50331be45f60a1d2f98/Notice.txt) |
| swift-otel | [`f6771f8c6b1c3c08d386638fc5c3015b452136d9`](https://github.com/swift-otel/swift-otel/tree/f6771f8c6b1c3c08d386638fc5c3015b452136d9) | E: `OTel` with `OTLPHTTP`; export requires local opt-in | Apache-2.0; [LICENSE.txt](https://github.com/swift-otel/swift-otel/blob/f6771f8c6b1c3c08d386638fc5c3015b452136d9/LICENSE.txt); [NOTICE.txt](https://github.com/swift-otel/swift-otel/blob/f6771f8c6b1c3c08d386638fc5c3015b452136d9/NOTICE.txt) |
| swift-distributed-tracing | [`789663680a3a4767e698be46bc154a3bc5c64fef`](https://github.com/apple/swift-distributed-tracing/tree/789663680a3a4767e698be46bc154a3bc5c64fef) | E: `Tracing` span API used by server middleware | Apache-2.0; [LICENSE.txt](https://github.com/apple/swift-distributed-tracing/blob/789663680a3a4767e698be46bc154a3bc5c64fef/LICENSE.txt) |
| swift-webauthn | [`38b75016ed3550c7b08b70af05538a807f507285`](https://github.com/brokenhandsio/swift-webauthn/tree/38b75016ed3550c7b08b70af05538a807f507285) | C: PR44 signed Passkey verification | Apache-2.0; [LICENSE](https://github.com/brokenhandsio/swift-webauthn/blob/38b75016ed3550c7b08b70af05538a807f507285/LICENSE); [NOTICE.txt](https://github.com/brokenhandsio/swift-webauthn/blob/38b75016ed3550c7b08b70af05538a807f507285/NOTICE.txt) |
| uuidv7 | [`f9340a6f666e794a035d15df5be36bc091b60028`](https://github.com/zunda-pixel/UUIDV7/tree/f9340a6f666e794a035d15df5be36bc091b60028) | D: declared, no selected product; license unresolved | No license grant found; rights-reserved source headers; [source headers](https://github.com/zunda-pixel/UUIDV7/blob/f9340a6f666e794a035d15df5be36bc091b60028/Sources/UUIDV7/UUIDV7.swift) |
| swift-postgresql | [`e5dca9dca136f5dd646bc98e2f3cdf1090430e26`](https://github.com/zunda-pixel/swift-postgresql/tree/e5dca9dca136f5dd646bc98e2f3cdf1090430e26) | C: PR44 rendering bridge on async connection | Apache-2.0; [LICENSE.md](https://github.com/zunda-pixel/swift-postgresql/blob/e5dca9dca136f5dd646bc98e2f3cdf1090430e26/LICENSE.md) |
| swift-sql | [`76b61c7adfa3159dba5353a8f8b05110112d0050`](https://github.com/swift-compositions/swift-sql/tree/76b61c7adfa3159dba5353a8f8b05110112d0050) | C: PR44 typed builders/macros | MIT; [LICENSE.md](https://github.com/swift-compositions/swift-sql/blob/76b61c7adfa3159dba5353a8f8b05110112d0050/LICENSE.md) |
| swift-iso-9075 | [`a8e0f3223cd0046adbd8545e7a290f61c12f6048`](https://github.com/swift-iso/swift-iso-9075/tree/a8e0f3223cd0046adbd8545e7a290f61c12f6048) | C: PR44 typed SQL representation | Apache-2.0 + Runtime Library Exception; [LICENSE.md](https://github.com/swift-iso/swift-iso-9075/blob/a8e0f3223cd0046adbd8545e7a290f61c12f6048/LICENSE.md) |
| swift-crypto | [`c2cbadd7263439d8015189668f96ff5b5be565ce`](https://github.com/apple/swift-crypto/tree/c2cbadd7263439d8015189668f96ff5b5be565ce) | A: challenge hashing; PR44 verification/session hashing | Apache-2.0; [LICENSE.txt](https://github.com/apple/swift-crypto/blob/c2cbadd7263439d8015189668f96ff5b5be565ce/LICENSE.txt); [NOTICE.txt](https://github.com/apple/swift-crypto/blob/c2cbadd7263439d8015189668f96ff5b5be565ce/NOTICE.txt) |
| swift-openapi-generator | [`75962579db43e88440bbad021c74570f0955d1fd`](https://github.com/apple/swift-openapi-generator/tree/75962579db43e88440bbad021c74570f0955d1fd) | A: build plugin, not runtime service | Apache-2.0; [LICENSE.txt](https://github.com/apple/swift-openapi-generator/blob/75962579db43e88440bbad021c74570f0955d1fd/LICENSE.txt); [NOTICE.txt](https://github.com/apple/swift-openapi-generator/blob/75962579db43e88440bbad021c74570f0955d1fd/NOTICE.txt) |
| swift-openapi-runtime | [`6927ad435adf4d00fe55fc61b9a07a04673c79c8`](https://github.com/apple/swift-openapi-runtime/tree/6927ad435adf4d00fe55fc61b9a07a04673c79c8) | A: generated API runtime | Apache-2.0; [LICENSE.txt](https://github.com/apple/swift-openapi-runtime/blob/6927ad435adf4d00fe55fc61b9a07a04673c79c8/LICENSE.txt); [NOTICE.txt](https://github.com/apple/swift-openapi-runtime/blob/6927ad435adf4d00fe55fc61b9a07a04673c79c8/NOTICE.txt) |
| hummingbird | [`341e11f65d8e24cf87e9aae427c040f0084ada4e`](https://github.com/hummingbird-project/hummingbird/tree/341e11f65d8e24cf87e9aae427c040f0084ada4e) | A: HTTP server | Apache-2.0; [LICENSE.txt](https://github.com/hummingbird-project/hummingbird/blob/341e11f65d8e24cf87e9aae427c040f0084ada4e/LICENSE.txt); [NOTICE.txt](https://github.com/hummingbird-project/hummingbird/blob/341e11f65d8e24cf87e9aae427c040f0084ada4e/NOTICE.txt) |
| swift-openapi-hummingbird | [`3a7da5097f1e610c5984e422fd2ec5a26f325c02`](https://github.com/hummingbird-project/swift-openapi-hummingbird/tree/3a7da5097f1e610c5984e422fd2ec5a26f325c02) | A: OpenAPI server adapter | Apache-2.0; [LICENSE.txt](https://github.com/hummingbird-project/swift-openapi-hummingbird/blob/3a7da5097f1e610c5984e422fd2ec5a26f325c02/LICENSE.txt) |
| postgres-nio | [`1b9c2a873ee6c5dfa33bdb0370f3537c361e801f`](https://github.com/sauna-studio/postgres-nio/tree/1b9c2a873ee6c5dfa33bdb0370f3537c361e801f) | A: actual async database access | MIT; [LICENSE](https://github.com/sauna-studio/postgres-nio/blob/1b9c2a873ee6c5dfa33bdb0370f3537c361e801f/LICENSE); [NOTICE.txt](https://github.com/sauna-studio/postgres-nio/blob/1b9c2a873ee6c5dfa33bdb0370f3537c361e801f/NOTICE.txt) |
| swift-log | [`c9c6bb9d275ec0d95c3ad16391f3f045dc623104`](https://github.com/apple/swift-log/tree/c9c6bb9d275ec0d95c3ad16391f3f045dc623104) | A: logging interface | Apache-2.0; [LICENSE.txt](https://github.com/apple/swift-log/blob/c9c6bb9d275ec0d95c3ad16391f3f045dc623104/LICENSE.txt); [NOTICE.txt](https://github.com/apple/swift-log/blob/c9c6bb9d275ec0d95c3ad16391f3f045dc623104/NOTICE.txt) |

UUIDV7 is present in the manifest and lock, so calling it not added is incorrect. At f9340a6f666e794a035d15df5be36bc091b60028 the complete tracked tree has no LICENSE/COPYING file and no README license grant; its source headers state Copyright nthState Ltd. / All rights reserved. Its license permission remains unresolved and it is not linked by Sauna targets. No license is guessed from GitHub visibility, fork ownership or the package name.

ArgumentParser and ISO9075 have the Runtime Library Exception appended to their Apache license text; that exception is explicitly recorded rather than reducing them to an unqualified generic Apache label. NOTICE presence is linked where supplied, including Valkey's case-sensitive Notice.txt and HummingbirdPostgres's two Apache license files. This direct inventory does not claim completed transitive-license review or enable currently unused functionality.

## Cold-start process smoke validation

[Bug #45](https://github.com/sauna-studio/sauna-api/issues/45), a sub-issue of #34, records failures at both the old approximately three-second readiness window and a later fifteen-second deadline. At 8b55dd1, push run 41234575247 passed, but same-head PR run 41234579732 timed out after 15.013s. Safe metadata reported a listening selected port, the expected executable, ten child threads and transport timeout. That evidence redirected investigation from startup delay to the HTTP probe.

The exact [Swift 6.4.2 HTTPURLProtocol implementation](https://github.com/swiftlang/swift-corelibs-foundation/blob/swift-6.4.2-RELEASE/Sources/FoundationNetworking/URLSession/HTTP/HTTPURLProtocol.swift#L411) converts request seconds to Int before multiplying by 1000. The harness's fractional 0.3s therefore becomes zero milliseconds. [MultiHandle's timeout source](https://github.com/swiftlang/swift-corelibs-foundation/blob/swift-6.4.2-RELEASE/Sources/FoundationNetworking/URLSession/libcurl/MultiHandle.swift#L465) clamps this to approximately one millisecond, creating a race even when the server is already listening. Increasing the overall startup deadline does not correct that conversion.

The shared smoke-probe session now configures whole-second request and resource limits of one second on every platform. The monotonic nominal fifteen-second startup budget is unchanged; it can overshoot by one in-flight configured probe. Production API/configuration, random port selection and database contents are unchanged. Normal child stdout/stderr remain discarded, early exit reports only its exit status, and cancellation and timeout remain distinct; cleanup affects only the child created by the test.

A real Hummingbird test server delays its HTTP response by fifty milliseconds. The regression retrieves the public response through the same session factory as process readiness, so the old approximately one-millisecond timer fails on Linux even though a working listener is already available. Existing health/version, graceful SIGTERM, readiness after 3.3s, bounded failure, early exit and cancellation regressions remain. Closed transport categories, bounded HTTP status and optional listener/count/executable-identity metadata exclude raw errors, URLs, port values, response bodies and environment data. Listener presence alone does not establish ownership. Earlier failed jobs are retained rather than blindly rerun or disabled.

## Issue48 expanded write-failure coverage

The earlier connection async-query fix did not cover direct pooled `PostgresClient` writes. The expanded revision handles those result promises too; asynchronous syntax alone is not evidence that a caller reaches the connection implementation. Fire-and-forget cancellation writes remain separate. Tests exercise driver Future paths around explicit transactions, not a complete Fluent/PostgresKit application.

Independent fork verification passed 366 embedded definitions without skips and four real-PG regressions without skips. The full upstream PG target passed 128 definitions:119 executed,9 upstream-default skips,0 failures. Old source reproduced Future SELECT/COMMIT and pooled query/prepared hangs using owned bounded watchdogs after actual await/rejection markers. Only new owned PG18 VMs were used. Consumer API verification is recorded separately in LOCAL_VALIDATION.md; inherited upstream workflow nonexecutions are not called successful tests.

The new failure completion does not retry statements or prove the outcome of a COMMIT whose response was lost. Sauna authentication/lease deadlines, facility boundaries and database schema remain unchanged. Upstream PR698 is still open and currently covers the earlier async-query change; this fork's expanded fix is not claimed as accepted upstream. Issue48's release and identity-removal conditions remain unmet.
