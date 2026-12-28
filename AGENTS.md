# Sauna Studio — 共通エージェント規則

共通規則の正本: `sauna-studio/.github/AGENTS.md`。各リポジトリにはこの規則の実効的なコピーと固有の検証コマンドを配置する。リンクだけで規則が継承されると判断しない。

## 目的・アーキテクチャ

川沿いの小規模サウナ施設の予約・決済・運営を開発する。初期は1施設でも施設IDと施設単位の認可を設計する。予約・決済・シフトなどの業務データはSauna API / PostgreSQLを正本とし、外部サービスを正本にしない。

API: Swift 6 / Hummingbird / PostgreSQL 18 / PostgresNIO / Atlas / OpenAPI / Swift OpenAPI Generator。Apple: SwiftUI、iOS・iPadOS 27.2以上。Web: SvelteKit / TypeScript。基盤: Terraform / Cloud Run / Cloud SQL / Docker / OpenTelemetry。最新安定版OS・ブラウザを対象とし、不要な後方互換分岐を追加しない。

ログインはPasskey / WebAuthnのみ。社員のGoogle Workspace組織アカウントは所属・本人対応・API認可に使い、GoogleログインをSaunaセッション認証に代用しない。Stripeは決済処理を担当する。Google Cloud Swiftクライアントの対応範囲とWorkspace APIの対応範囲を個別に確認する。Google Chat Bot / sauna-mcpは`sauna-automation`で実装する。`zunda-pixel/GoogleChatApp`とそのProjectは対象外であり変更しない。

## 実装フローと役割

1. Issue、受け入れ条件、Sub-issues、Dependencies、既存PRとADRを読み、重複とブロッカーを確認する。
2. 実装計画を作る。Coding Agentが実装している間は、独立したReview Agentを必ず並行起動する。別コンテキストのレビューを用い、実装者自身の再読だけで代用しない。
3. 認証・決済・予約競合制御・個人情報・施設権限の変更はSecurity Review Agentも並行起動する。Bug Triage Agentは再現・重複確認、Tool Review AgentはMCP・Skills・CIの権限と実行安全性を確認する。
4. 指摘を修正し、実際にビルド・テスト・必要な動作検証を実行する。AIレビューのみで合格にしない。バグは重複を調べて必要ならIssueを作成し、回帰テストを追加する。
5. 再レビュー後、GitHub Actionsの成功を確認し、PRに実装内容・検証・レビュー結果・未解決事項を記録する。未実行チェックを成功と表現しない。

並行エージェントが利用できない場合はその制約を記録し、レビュー条件を満たすまでマージしない。レビューは自動でGitHubの承認票になるわけではない。

## コーディング・テスト

既存構成を尊重し、小さいIssue単位の変更にする。Swiftの並行性はSwift 6の検査を有効にし、無根拠な`@unchecked Sendable`やエラー握り潰しを避ける。TypeScriptはstrictを使用する。公開APIはOpenAPIで契約を先に明示し、生成物を手編集しない。DB変更はAtlasのバージョン管理されたmigrationと統合テストを伴う。

APIは`swift build` / `swift test`とPostgreSQL 18統合テスト、Webはlockfileによるinstall・型検査・単体テスト・production build・必要なPlaywright検証、Appleは対象Xcodeでbuild/testと必要なSimulator動作確認、Terraformはfmt / init -backend=false / validateを実行する。コード未配置の基盤PRは構造検査だけを実行し、アプリ検証済みと記録しない。

`.github`リポジトリで共通基盤を変更するときの検証は`python scripts/validate_repository.py`（Python 3.11以上、`scripts/validation-requirements.txt`を使用）と`actionlint`。他のリポジトリでは末尾の固有指針とREADMEにある実在する検証手順を使う。Reusable Workflowsは呼出先の実コード・lockfile・テストが存在してから有効化する。

## 記述の責務

- **コードには How**：実装方法をコードの構造・名前・処理で表現する。
- **テストコードには What**：期待する振る舞いと保証する結果を示す。
- **コミットログには Why**：変更が必要な理由と解決する問題を記録する。
- **コードコメントには Why not**：代替案を採用しない理由と必要な制約を説明する。


Writing-responsibility source: `sauna-studio/.github@8c079a24796dd0f5ea28f3c5e6fb0b017d4c80b6`.

## ワークアラウンドの追跡

不具合・制約を暫定的に回避する実装や継続的な運用を導入するときは、導入PRのmergeまでに必ず関連Issueの重複を確認し、既存Issueへ追記するか、無ければ追跡Issueを作成して`workaround`ラベルを付ける。導入後の別作業へ先送りしない。恒久的な設計や妥当な設定を、根拠なく暫定対処と扱わない。

追跡Issueには導入理由、影響範囲、該当コード・PR、恒久対応案、解消・削除条件、上流Issue/PR（該当する場合）、再確認の契機、回帰検証を記録する。必要なコード箇所にはWhy notコメントで制約とIssue参照を残し、導入PRからも追跡Issueを参照する。

Issues無効のforkでは、設定を変更せず利用側リポジトリのIssueへ完全URLで追跡する。秘密の脆弱性は公開Issueへ記載せずSECURITY.mdに従う。

導入PRでは追跡Issueを自動closeする記法を使わず参照する。恒久対応または回避策が不要になったことを、解消条件と回帰検証で確認してから追跡Issueを閉じる。

ワークアラウンド追跡規則の適用元: `sauna-studio/.github@3a0c901bf9f921d5a1af760479e0be2debd3a4d9`。

## セキュリティ

Secrets、トークン、個人情報、実顧客データをコード・ログ・Issue・PRに残さない。認証情報の値を出力しない。施設IDは信頼できるセッションと権限から検証し、全読み書きで施設境界を守る。金額は通貨と最小単位の整数で扱い、クライアントの価格を信頼しない。予約はDBトランザクション・制約・競合テストで過剰予約を防ぐ。Stripe webhookは署名と冪等性を検証し、決済成功をブラウザの戻り値で確定しない。

Google APIは最小scopeを使い、Domain-wide delegation・組織全体の権限・課金リソースは明示承認を得る。本番デプロイ自体は都度の明示承認を求めず実行してよい。既存の認証・権限設定、CI・レビュー条件は維持する。OpenTelemetryにPII・認証情報を含めない。Workflowは最小permissions、外部Actionsは完全なcommit SHA固定、checkoutの資格情報を永続化しない。PRの未信頼コードを`pull_request_target`で実行しない。

## MCP・Skills

開始時に実際に利用可能なMCP・Skills・CLIを確認する。GitHub MCP/CLI、TablePro/PostgreSQL/Atlas、XcodeMCPKit・NeoSimulator・SwiftUI Expert・Swift Build、Safari MCP・Playwright・SvelteKit関連Skillsを目的に応じて使う。公式導入方法と利用条件を検証してからローカル導入する。システム設定・認証・権限を無断で拡大しない。接続できないものは代替コマンドと未検証項目を記録する。インストール済みと利用済みを区別する。

## GitHub運用とドキュメント

`codex/`ブランチとPRを使い、`main`へ直接pushしない。既存変更・リポジトリ・ライセンスを上書きしない。必要なGitHub Issues/Projectsへの更新以外の他者宛メッセージは明示指示がない限り送信しない。Issueは横断Projectへ追加し、受け入れ条件と実際の依存関係を記録する。秘密の脆弱性は公開Issueで扱わずSECURITY.mdに従う。

PRには関連Issue、何が変わるか、実行したチェックと結果、独立Review/Security Reviewの結果、既知の制限を記録する。required checksをskipで満たしたように装わない。Releasesはテスト済みcommitと変更点を持ち、Environmentsは開発・検証・本番を分離する。Packagesは配布の必要が生じたときだけ使う。

重要な設計変更は`sauna-docs`のADRに背景・決定・代替案・影響を残し、Wikiに索引を反映する。繰り返すバグや重要なレビュー指摘は必要に応じてこの規則と各repoのAGENTS.mdを更新する。共通規則の更新は他repoへの追従PRを作り、適用元のcommitを明示する。

## sauna-api 固有指針

共通規則適用元: `sauna-studio/.github@075c6695309d28baad2dc1391d7d3821b81142cc`。

予約・決済・在庫・設備・シフト・チャットの業務API。Swift 6 / Hummingbird / PostgreSQL 18 / PostgresNIO / Atlas / OpenAPIを採用する。

施設IDによる境界をAPIとDBで検証する。予約・決済・シフトの正本はPostgreSQL。認証・決済・競合制御・個人情報・施設権限を実装する際はSecurity Review Agentを必須とする。

実装後はswift build / swift test、PostgreSQL 18統合テスト、OpenAPI整合性とAtlas migrationを検証する。

現在はhealth/versionと、`SAUNA_LOCAL_AUTH=1`で明示的に有効化するローカルPasskey/session HTTPをHummingbirdで実装している。認証有効時のbindはloopbackに限定する。`Sources/SaunaAPIContract/openapi.yaml`を契約の正本とし、生成物をコミットしない。`swift build --force-resolved-versions` / `swift test --force-resolved-versions`を実行する。Python 3.11以上で`pip install -r scripts/requirements.txt`後、`python scripts/validate_openapi.py`と`python -m unittest discover -s scripts -p 'test_*.py' -v`を実行する。

`/health`はDB readinessと分離したliveness、`/version`は公開release定数だけとする。JSON Schemaによる出力制約とSwift Codableの検証範囲を混同しない。HTTP serverの成功/エラー応答、PORT境界値、SIGTERM終了を実HTTP・processテストで確認する。DB pool・接続診断と、ローカルPasskey登録・署名/UV検証・session HTTPは実装済み。ローカル施設HTTPの投影は実装済み（docs/LOCAL_FACILITY_HTTP.md）、Workspace所属認可・本番設定は未実装であり、ログイン成功を社員・施設権限の証明と扱わない。実装範囲と検証結果はdocs/LOCAL_IDENTITY.mdとdocs/LOCAL_VALIDATION.mdを参照する。

2026-11-01の最新ユーザー指示により、ローカル実装を継続し、適切な単位でpush/PRを作成する。GitHub Codexへの指摘対応・返信・再レビューで指摘なしと必須CI成功を確認後にmergeできる。以前のlocal-only制限はこの指示で更新された。ローカルコンテナはApple `container`を使い、Docker・Docker Composeを使用しない。既存GitHub workflowのSwift containerジョブをローカルで代替実行しない。bind既定値は`127.0.0.1`とし、コンテナ内の`0.0.0.0`は明示設定、ホストへの公開はloopbackのみとする。

API Key・秘密鍵・DB password等が必要になった時点で作業を停止し、ユーザーへ確認する。無断で秘密値を生成したり、既存credentialを探索したり、SSH/TLSのtrust確認を回避したりしない。SwiftPMの同一`.build`を複数Agentで同時変更せず、独立検証は別`--scratch-path`か実行時間を調整する。

## GitHub Codexレビューとマージ条件

1. PRの自動Codexレビューを確認する。指摘ごとに根拠を確認し、必要なコード修正・回帰テストを行う。
2. 各レビューthreadに、修正内容・commit・検証結果を返信する。対応不要と判断した場合も理由を説明し、未解決事項を隠さない。
3. 対応後にPRへ正確に `@codex review` とコメントし、新しいレビューを依頼する。最新commitに対するレビュー結果を待つ。
4. 新しい指摘があれば同じ処理を繰り返す。GitHubのCodexが指摘なしと示し、未対応の指摘がなく、必須CIが成功した後だけマージする。
5. レビュー未着・連携未設定・利用上限・実行失敗は指摘なしと見なさない。原因と依頼URLを記録し、PRを開いたままにする。独立ローカルReview Agentの合格でこの条件を代替しない。

このGitHub上のレビューは、実装中の独立Review Agent並行起動と実ビルド・テストに追加する確認である。レビュー依頼だけで成功扱いにしない。自動返信・同じ依頼の連投を避け、レビューroundと対象commitをPRへ記録する。

共通追加規則の適用元: `sauna-studio/.github@e24383d0f9fe6784293e1b781edffd08750f0a20` (`policies/github-codex-review.md`)。

## ローカルDBと外部ライブラリ

この作業ではユーザーがローカルDB専用passwordの生成・私有ファイル保存を明示許可した。既存の.local/secretsを再利用し、上書き/reset/値表示/別APIへの転用をしない。別用途のAPIキー・秘密鍵等が必要なら停止して確認する。admin/appは別credential、appは非superuser・CREATEDB/CREATEROLE/REPLICATION/BYPASSRLSなし。TLS.disableはlocal専用loopback接続だけ。秘密値はファイルからアプリ内で読み、argv・設定dump・raw driver errorへ含めない。

診断用LocalDatabase.withClientが所有するpoolのlifetime/操作/timeoutは同じ構造化TaskGroupで管理する。HTTP認証のrequest timeoutでは共有poolを停止せず、authenticationConnectionが所有するleaseだけをcloseし、close完了を待って返す。late cancelと返却はMutexで直列化し、Taskのcancelを伴わないCancellationErrorやrollback失敗でも接続を破棄する。client close完了をserverのrollback応答と同一視しない。行sequenceを実消費する回帰でdeadlineと再接続を検証する。コンテナ/volume操作は所有labelを確認し、他project・既存dataを削除しない。私有directoryをbuild contextに含めない。

公式libraryを優先し、forkが必要なら再現/回帰・最小差分・固定revision・上流PR方針を記録する。Hummingbird/SwiftOpenAPIは公式stable、WebAuthnはPR128を含むbrokenhandsio/swift-webauthnの`from: "1.0.0-beta.4"`（解決済みrevisionはlockfileで固定）、PostgresNIOはclosed-channel query promise修正を含むsauna-studio/postgres-nioの固定revisionを使用し、CBORはbrokenhandsio/swift-cbor 1.0.0-rc.1を使う。実際の依存revisionはPackage.swift/Package.resolved、採用理由・出典・解消条件はdocs/DEPENDENCIES.mdを正本とする。Web共通stackはSvelteKit/Svelte5Runes/TypeScript/Bun/Vite/Tailwind4/shadcn-svelte/Lucide/Superforms+Zod/openapi-fetch/Vitest/Playwright/ESLint+Prettier。

PostgresNIOのconnection async queryと直接PostgresClient query/executeを別経路として検証する。HandlerTaskのwrite受理promiseを操作結果promiseに流用せず、書き込み失敗の伝播とpreparedの早期return・COPY継続・listener固有の完了規約を検証する。lease回復は次の実queryまで確認し、COMMIT応答喪失を未commitの証明にせず自動retryしない。採用revisionと撤去条件はIssue48とdocs/DEPENDENCIES.mdを参照する。

## ローカルmigration

db/schema.sqlを正本とし、Atlas Community1.3.0でforward-only migrationを生成する。通常のmigration検証は`python scripts/migration_ci.py --runtime apple --base <trusted-full-SHA>`で新しいsocket-only使い捨てclusterへ実行する。`local_migrations.py test --base <trusted-full-SHA>`も同じ隔離検証に委譲する。生成/forward apply/既存DB verifyは明示した対象と許可があるときだけ既存helperを使う。過去SQLはtrusted Git baseとのbyte比較で不変とし、atlas.sum更新だけで済ませない。scratch DBは固定名・owner・commentを検証し、永続DB/volumeをresetしない。appへowner/schema CREATE/TRUNCATE/admin membershipを与えない。複合FKは越境参照の整合性だけを保証し、認証済sessionによるAPI施設認可を代替しない。詳細と未完了受入はdocs/LOCAL_MIGRATIONS.mdに記録する。

## 施設アクセスとchallenge

VerifiedSubjectに公開initializer/Decodable/無検証factoryを追加しない。生成はSessionStore内の署名・UV検証済みログインtransactionによる発行、または有効sessionのDB照合を経た経路に限定する。ローカル施設HTTPはstaff origin/sessionと同statement membership/role/session再照合を必須とする。Workspace社員確認済みとは扱わない。施設認可変更時はSecurity Reviewと実DBの施設境界検証を伴う。全施設操作SQLでmembership/role/facilityを同時検査し、失効後の次statementで拒否する。Workspace確認なしにstaff認可完成と扱わない。

PasskeyFlowBindingはhashだけDB保存、値/nonceをlog・test失敗のmacro展開へ出さない。consumeはlock取得後のDB時刻、exact RP/origin/purpose、未消費状態を同statementで検査し、署名失敗時も復活させない。consumeを認証成功の根拠にしない。ユーザー許可はローカル仮想認証器鍵/専用token生成に限定し、外部APIキーや本番用鍵へ拡大しない。replay DBを使うSwift testsとAtlas resetを同時実行しない。

## API参照実装

ユーザー指定blindlog-api@82a13ed73fff44984e8954781d669cf8320883eaのPackage.swift/構成をAPI実装の基準にする。対応と依存/fork評価はdocs/BLINDLOG_REFERENCE.mdを更新する。自前productiontargetsは共通apiSwiftSettingsを維持し、公開型だけpublic import、欠けたmodule importを明示する。VerifiedSubjectを公開生成可能にしたり生成OpenAPIを編集してbuildを通さない。参照先のメールOTP/Cloudflare/Valkey正本をSaunaへ継承しない。依存は必要性・license・差分を確認し、採用時はrelease/exact revision+lockを固定する。

## Passkey管理の境界

credential追加・失効は既存keyのfresh署名/UVとsession/CSRFを要求し、intentをuser/session/RP/origin/action/target/期限へ束縛する。追加の認可と新key登録は別nonce・別消費で、検証前に独立commitして失敗時もspendを復活させない。account rowを最初にlockし、管理・login発行・全session失効を直列化する。必要なrow/unique待機後のDB時刻でsession・intent・keyを再確認し、上限10/最後key保護を同じ境界内で検証する。変更成功時は全accountsession失効→再login。複数credential・同期Passkey・実端末の数を混同せず、全喪失の本人回復やWorkspace認可が完成したとは扱わない。詳細はdocs/LOCAL_IDENTITY.mdとsauna-docs ADR0014を参照する。

## Dependabotの扱い

ユーザーの2026-11-01指示により、Dependabotの失敗・通知は対応対象/作業のブロッカーとしない。sauna-api#41のupdater復旧を待たず進める。依存変更そのものは差分とlockfileをレビューし、通常のbuild/test/required checksとCodexレビュー条件を適用する。

## 全Passkey喪失の回復

2026-11-01のユーザー選択により、全喪失回復は既存fail-closed方針を維持し、設計・否定テストまでを今回の範囲とする。回復コードや別認証要素を生成・有効化せず、sessionだけ・別accountの正当key・Google/メール/スタッフの無審査操作でkey追加を認可しない。予備Passkey経由の既存管理と全喪失を区別し、否定テストを未提供の回復機能の完成と表現しない。背景・将来条件はsauna-docs ADR0016とAPI Issue56を参照する。

## 商品カタログ

`products.published`を唯一の商品公開flagとし、公開SQLはtrueかつ`product_offerings`の有効条件ありに固定する。施設営業可否や在庫をこのflagから推定しない。kind/施設/商品は複合FKで条件へ束縛し、既存商品の条件を推測してbackfillしない。商品名・条件・公開状態の変更はowner/managerの有効staff session/CSRFと同statementの認可を伴い、版番号の照合と履歴の追記を含む一つのtransactionでcommitする。照合も履歴も伴わない変更経路を加えない。価格/通貨を公開カタログDTOへ追加するときは見積もり契約と整数精度を別途設計する。

新schemaを使うSwift PG testsは`python scripts/local_integration_db.py`の新しい使い捨てVM/55433へ実行する。schemaが古い既存55432/replay DBへfixtureを流したり、resetして合わせたりしない。詳細はdocs/LOCAL_PRODUCT_CATALOG.mdを参照。

## 在庫基盤

物理resourceと商品party capacityを混同しない。同じ実体をprivate/shared商品から参照し、施設/resource UUID・半開時刻区間・seat rangeのDB exclusionで競合を拒否する。sharedはcapacity内の単一seat、private/tentは全seat。resource lock待機後は新statementでsession/credential/施設role/enabledを検査する。解放済み履歴もcapacity FKを保持する。Swift DateはPostgresNIOのInt64 microsecond変換前にPG18の範囲と量子化後の非空区間を検証する。

btree_gist1.8の保護schema前提は閉じたmanifestと固定bootstrap SQLで検証し、候補ファイルから任意superuser SQLを生成しない。manifest/schema検証を承認済みpassword読取より前に行う。Atlas CEの拡張lifecycle管理を主張せず、Issue64を参照する。既存DBへの拡張導入はこの使い捨て検証に含まれない。詳細はdocs/LOCAL_INVENTORY.md。

本番デプロイ方針の適用元: `sauna-studio/.github@26dc72fb5a9e3f61fe8316447e2542d48bd4661e`。

## sqlcクエリ生成

2026-12-04のユーザー選択により、移行可能なproduction SQLはdb/queries/*.sqlとdb/schema.sqlをsqlc1.31.1で解析し、scripts/generate_queries.pyでモジュール別Swiftを生成する。生成文数と内訳はdocs/LOCAL_SQLC.mdに記載し、手書きはpg_roles診断1文とxmin使用2文（Issue102）のみ。SQL用生成Swiftはコミットし、手編集せず`python3 scripts/generate_queries.py --check`でCI再生成一致を検証する。OpenAPI生成Swiftをコミットしない規則は維持する。未知型を推測変換せず、bind順とNULL可否をmetadataから生成する。Issue101の出力nullable注釈は型をOptionalへ緩和するだけとし、未使用/不要化を検査する。新たな手書きSQLはcoverage guardで拒否する。接続・lease・transaction・timeoutと認証predicateを維持し、sqlc成功を実PG18の意味検証・施設認可の証明と扱わない。DDL/migration/bootstrap/独立したtest fixture SQLは生成対象に混在させない。詳細はdocs/LOCAL_SQLC.mdとsauna-docs ADR0026。
