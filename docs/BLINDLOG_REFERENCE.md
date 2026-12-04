# blindlog-api を API 実装の参照にする

参照commit: [82a13ed73fff44984e8954781d669cf8320883ea](https://github.com/zunda-pixel/blindlog-api/tree/82a13ed73fff44984e8954781d669cf8320883ea)。ユーザーが指定した[Package.swift](https://github.com/zunda-pixel/blindlog-api/blob/82a13ed73fff44984e8954781d669cf8320883ea/Package.swift)と、そのcommitのSources/Package.resolvedを基準にする。将来のmainの内容をこの参照結果と混同しない。

## 構成の対応

The mapping starts from catalogue baseline PR43; authentication behavior is implemented in stacked PR44 as detailed below.

| blindlog | Saunaでの方針 |
| --- | --- |
| App.swift → BuildApplication.swift | SaunaAPIは起動/固定エラーだけ、SaunaAPIServer.makeApplicationをcomposition rootとする |
| APIProtocol実装と依存注入、操作別extension | 生成契約をSaunaAPIContractに隔離し、ServiceAPIへ依存を注入。操作増加時は機能別handlerへ分離 |
| Model/Middleware/WebAuthnProtocol | DB/identityは独立target、認証統合時は実verifierとtest doubleのprotocolを分離 |
| Hummingbird/Swift OpenAPI Generator | 現在も採用済み。生成物を編集しない |
| Swift6.4/macOS27/厳格swiftSettings | 自前production6targetsへ同じ厳格設定を適用。tests/第三者targetsへは強制しない |

ExistentialAny、InternalImportsByDefault、MemberImportVisibility、InferIsolatedConformances、ImmutableWeakCaptures、NonisolatedNonsendingByDefault、非隔離default、strictMemorySafety、warnings-as-errorsを有効化した。公開signatureで必要な型だけpublic importとし、その他のimportを公開しない。生成OpenAPI targetにも同設定でbuildし、生成物は手編集しない。

MemberImportVisibilityで見つかった欠落は定義moduleの直接importで直す。起動処理は固定Hummingbird版のrunService既定値（SIGTERM/SIGINT）を使い、transitive importのUnixSignal静的memberへ依存しない。strictMemorySafetyはコンパイラの検査であり、第三者libraryも含む完全なmemory safetyの証明とは記録しない。

## Current sqlc adoption

2026-12-04のユーザー選択で、移行可能なproduction52文はsqlcとローカルSwift生成器へ移行する。system catalog/xmin非対応の3文はIssue102に記録する。SQL macro/renderer packageを削除し、既存PostgresNIOの実行・transaction境界を保持する。現在の手順は[LOCAL_SQLC.md](LOCAL_SQLC.md)、graphは[DEPENDENCIES.md](DEPENDENCIES.md#current-sqlc-query-generation)を参照する。以下のSQL package採用とcatalogueは過去の履歴である。

## Historical SQL adoption before sqlc

公式swift-compositions/swift-postgresqlの固定revision `837a5c0d43b495372c17de08d5f187f6819601b0`へ移行し、`PostgreSQL SQL`だけを使う。engine-privateになったPostgresQuery変換は、Saunaの既存async接続にblob/text/uuidをbindする小さい境界へ置き換えた。同期engine/新poolを導入しない。出典・license・保証範囲は[DEPENDENCIES.md](DEPENDENCIES.md#historical-sql-and-retained-error-response-boundaries)を参照する。以下の旧fork/互換lock記録は履歴である。

## 2026-11-17 manifest cleanup

最新ユーザー指示により、将来用の未使用9 package宣言に加え、package/target間の推移依存の重複を削除した。残すtarget/product参照は明示し、必要なSQL macro・OpenAPI生成・test productとPostgresNIO修正forkの指定を保持する。以下のcatalogue対応表は削除前の履歴として保持する。現在の宣言はPackage.swiftを参照する。

PostgreSQL adapterとISO9075のprotocol不整合により、SQL `76b61c7adfa3159dba5353a8f8b05110112d0050` / ISO9075 `a8e0f3223cd0046adbd8545e7a290f61c12f6048` の互換組合せを前回検証した。現在のユーザー更新lockはこの2pinが更新されており、今回のWebAuthn固定では維持している。branch指定とのSwiftPM制約・更新/解消条件は[DEPENDENCIES.md](DEPENDENCIES.md#historical-2026-11-17-manifest-cleanup-and-compatible-locks)と[Issue86](https://github.com/sauna-studio/sauna-api/issues/86)に記録する。固定blindlog参照や既存PostgresNIO修正forkを置き換える変更ではない。

## Historical catalogue adoption decisions

The fixed blindlog commit remains the historical architecture reference. Later explicit user instructions require declaring its dependency catalogue, including packages not yet used. The earlier assessment that WebAuthn and UUIDV7 were not added is superseded: both are declared and locked in Package.swift/Package.resolved. Declaration, linked runtime use, source review and license evidence are separate decisions.

[DEPENDENCIES.md](DEPENDENCIES.md#historical-locked-direct-dependency-evidence) records all 25 direct declarations at their actual locked revisions, including license/NOTICE files read from cached Git objects. The catalogue PR #43 preserves the existing runtime; stacked [authentication PR #44](https://github.com/sauna-studio/sauna-api/pull/44) selects additional products. An unused declaration does not enable its clients, exporters, login methods or external calls.

| Package or group | Historical catalogue decision |
| --- | --- |
| Hummingbird / OpenAPI Generator, Runtime and adapter / PostgresNIO / Crypto / Logging | Already selected by baseline API targets. Generator is a build plugin. |
| NIO / HTTPTypes / ServiceLifecycle | Already transitively used by the existing server/database; PR #44 also selects products explicitly. |
| WebAuthn / new CBOR / swift-postgresql / swift-sql / ISO9075 | Declared and locked here; PR #44 uses them for actual Passkey verification and typed SQL on the existing async borrowed PostgresNIO connection. No nested synchronous database lease is added. |
| ArgumentParser / Currency / HummingbirdAuth / PostgresKit / JWTKit / Cloudflare / HummingbirdPostgres / Valkey / SwiftOTel | Declared for future work by user instruction; no Sauna target in this catalogue selects their products. Currency contracts remain ISO strings plus integer minor units. JWT and Google login do not replace Passkey. |
| UUIDV7 | Declared at f9340a6f666e794a035d15df5be36bc091b60028, not selected by Sauna targets. No LICENSE/COPYING or README license grant was found at that revision; source headers state All rights reserved. License permission is unresolved, rather than falsely recorded as cleared or as an absent dependency. |

Business records and challenges remain authoritative in PostgreSQL; Google Cloud and Workspace retain their specified roles. The reference project's email OTP login, Valkey challenge store, Cloudflare deployment and secret configuration are not inherited.

## Forks and historical source evaluation

- WebAuthn declares `from: "1.0.0-beta.3"` after upstream removed the conflicting beta-2 tag ([Issue135](https://github.com/brokenhandsio/swift-webauthn/issues/135)); Package.resolved locks the release to merged [upstream PR #128](https://github.com/brokenhandsio/swift-webauthn/pull/128), merge commit `38b75016ed3550c7b08b70af05538a807f507285`, replacing the temporary compatibility fork. No public initializer is added to manufacture a verified result. Apache-2.0 and upstream NOTICE remain applicable.
- [swift-cbor 0.3.0](https://github.com/brokenhandsio/swift-cbor/tree/0.3.0), product CBOR, matches the merged WebAuthn minimum. Sauna retains bounded framing and explicit duplicate-key and depth checks with the MIT parser. Old SwiftCBOR is absent from the lock.
- swift-postgresql uses the requested `fix-postgresql-closure-lifetime` at `e5dca9dca136f5dd646bc98e2f3cdf1090430e26` with PostgresNIO trait. Source review identified the synchronous borrowed-closure lifetime change. Sauna uses its query rendering bridge on the existing async connection rather than copying unsafe lifetime code. LICENSE.md is Apache-2.0.
- Historical verification used swift-sql on requested main at `76b61c7adfa3159dba5353a8f8b05110112d0050`; its table macros/builders feed parameterized queries in PR #44. LICENSE.md is MIT. Historical ISO9075 verification used `a8e0f3223cd0046adbd8545e7a290f61c12f6048`; its Apache-2.0 license includes a Runtime Library Exception.
- PostgresNIO is locked to reviewed fork `1b9c2a873ee6c5dfa33bdb0370f3537c361e801f` ([fork PR4](https://github.com/sauna-studio/postgres-nio/pull/4)), extending the initial connection async-query fix to Future and pooled task writes with distinct acceptance/result lifetimes. Fork history uses `sauna-1.33.2`; upstream main remains intact. Current runtime verification and limits are in docs/DEPENDENCIES.md and docs/LOCAL_VALIDATION.md. LICENSE is MIT and NOTICE.txt is present.

## Historical reference pins

These describe blindlog at the supplied commit, not current Sauna adoption: WebAuthn add-init `1781923545d83304905473944f95262bb5225c56`, swift-postgresql `e5dca9dca136f5dd646bc98e2f3cdf1090430e26`, swift-sql `a09763bdc3b81683e5bca5f913875c6304dc2f9b`, and UUIDV7 `f9340a6f666e794a035d15df5be36bc091b60028`. Old add-init compatibility PR #1 was closed without merging after the PR #128 instruction. Its public-initializer experiment is not the current authentication boundary.

[WEBAUTHN_EVALUATION.md](WEBAUTHN_EVALUATION.md) is an earlier isolated evaluation. Current evidence is the locked source/license table and the specific fork, catalogue and authentication PR checks; an earlier probe does not verify a different revision.

## Historical 2026-12-04 dependency refresh before sqlc

The dependency update in API Issue97 keeps the reference's compiler policy and existing targets. It updates release minima and the lock, including WebAuthn beta.4 and CBOR1.0.0-rc.1. PostgresNIO stays on the reviewed fork because upstream PR698 remains unmerged. At this intermediate stage, official SQL repository endpoints returned404 and their cached revisions were retained. The subsequent sqlc selection removes these packages. See [dependency update evidence](DEPENDENCIES.md#historical-2026-12-04-dependency-update-before-sqlc) for release, license, and reproducibility limits. No reference OTP, Cloudflare, or Valkey behavior is adopted.

## 2026-12-04 sqlc selection

The user's sqlc selection replaces the reference-derived SQL macro/renderer layer for five authentication queries. The reference's compiler policy, existing PostgresNIO execution lease, locks, cancellation and fixed errors remain. swift-sql, swift-postgresql and their transitive packages are removed because their official sources became unavailable. sqlc's built-in JSON analysis feeds a local Swift emitter with no external template plugin. See [SQL generation](LOCAL_SQLC.md) and ADR0026 for the deliberate reference deviation.
