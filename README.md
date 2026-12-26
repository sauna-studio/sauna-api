# sauna-api
Sauna Studio API — Swift / Hummingbird / PostgreSQL 18


## Scope

予約・決済・在庫・設備・シフト・チャットの業務API。Swift 6 / Hummingbird / PostgreSQL 18 / PostgresNIO / Atlas / OpenAPIを採用する。

## Architecture

施設IDによる境界をAPIとDBで検証する。予約・決済・シフトの正本はPostgreSQL。認証・決済・競合制御・個人情報・施設権限を実装する際はSecurity Review Agentを必須とする。

## Verification

Hummingbirdのhealth/versionに加え、ローカルPasskey登録・署名/UVログイン・session/credential管理、施設別の認可、公開商品カタログとstaffの利用条件設定、物理在庫基盤、[商品別の料金・営業日判定](docs/BOOKING_PRICING.md)、[公開商品の空き状況検索](docs/AVAILABILITY.md)、[顧客の複数商品カートと見積もり](docs/CART_QUOTES.md)、[期限付き仮押さえ](docs/INVENTORY_HOLDS.md)、[支払い待ち予約と決済前の取消](docs/PENDING_RESERVATIONS.md)、[期限切れ在庫の解放](docs/INVENTORY_EXPIRY.md)を実装しています。[決済開始・署名済み通知の重複排除・期限後の返金](docs/CHECKOUT_ATTEMPTS.md)は合成通知と模擬応答で検証しています。[確定予約の取消料の試算、本人の申請・受理結果の照会](docs/CANCELLATION_PRICING.md)と[決済後も含む予約履歴](docs/PENDING_RESERVATIONS.md#決済後も含む予約履歴を読む)は使い捨てDBと専用接続を渡した実HTTPで検証します。通常の実行ファイルでの受付や実際の送金は有効化していません。Workspace社員確認・本番設定・在庫管理画面・料金設定画面・決済・予約確定は後続Issueです。GitHubではブランチ/PR、必須CI、独立Review/Securityと最新HEADへのCodex再レビューを通して進めます。保証範囲は[ローカル認証](docs/LOCAL_IDENTITY.md)、[施設HTTP](docs/LOCAL_FACILITY_HTTP.md)、[商品カタログ](docs/LOCAL_PRODUCT_CATALOG.md)、[在庫基盤](docs/LOCAL_INVENTORY.md)を参照してください。

契約の正本は [openapi.yaml](Sources/SaunaAPIContract/openapi.yaml) です。`GET /health` はDB readinessではなくAPIのlivenessを表す固定値、`GET /version` は公開API版とアプリrelease版のみです。両方とも認証不要で、成功は`application/json`、利用不能は固定メッセージの`application/problem+json`を定義します。ソースrevision・hostname・環境・依存サービスの状態・例外詳細は返しません。契約のexamplesは実装の稼働状態や実releaseを示すものではありません。

Swift OpenAPI Generator 1.14.4がtypes/server interfaceをbuild時に生成し、Runtime 1.13.4とともにコンパイルします。生成物はコミットしません。`Package.resolved`で推移依存も固定します。DTOのCodable処理だけでJSON Schemaの全制約が実行時に検証されるとは限らないため、HTTP実装時も出力制約と情報非公開を検証してください。

Swift 6.4 / Python 3.11以上で実行:

```sh
python3 -m venv .venv
.venv/bin/pip install -r scripts/requirements.txt
.venv/bin/python scripts/generate_queries.py --check
.venv/bin/python scripts/validate_openapi.py
.venv/bin/python -m unittest discover -s scripts -p 'test_*.py' -v
swift build --force-resolved-versions
swift test --force-resolved-versions
```

macOS標準の`python3`が古い場合は3.11以上のPythonを明示指定してください。CIはRepository policy、OpenAPI仕様と全成功・エラーexample、内部情報を拒否する契約テスト、Linux Swift生成・build・DTOテストを実行します。実PostgreSQL18のSwift統合テストは`python scripts/local_integration_db.py`で新しい使い捨てVM/loopback55433に対して実行します。既存55432/replay DBには変更を加えません。通常接続には承認済みのアプリ用ファイルを再利用し、[署名検証](docs/LOCAL_IDENTITY.md#署名の検証と専用接続)には使い捨てVM専用の一時ファイルを用意します。APIの単独起動で署名用の接続が未設定の場合、ログイン完了、Passkeyの追加認可、失効は503を返します。通常の`swift test`でPGPASSWORD_FILE未指定時のskipをDB検証成功とは扱いません。Atlas/schemaの手順と保証範囲は[ローカルmigration](docs/LOCAL_MIGRATIONS.md)を参照してください。

移行可能なproduction SQLは[sqlc生成手順](docs/LOCAL_SQLC.md)に従い、schemaとクエリから型付き引数・結果行を生成します。生成対象の内訳は同手順に記載し、system catalog と xmin を解析できない3文を手書きで残します。SQL用Swift生成物はコミットし、CIで再生成一致を検証します。

## Local HTTP server

Hummingbird / OpenAPI Hummingbirdは`from:`で指定し、現在のlockfileは2.29.0 / 2.1.0です。`SaunaAPIServer`が生成APIProtocolを実装し、実行可能な`SaunaAPI`が設定の検証とサービスの起動・終了を担当します。

```sh
swift build --force-resolved-versions
.build/debug/SaunaAPI
# 別のターミナルで実行
curl --fail http://127.0.0.1:8080/health
curl --fail http://127.0.0.1:8080/version
```

`PORT`は未設定なら8080、設定する場合はASCII数字のみの1〜65535です。空文字・空白・符号・範囲外値は起動エラーとし、入力値はログに出しません。`BIND_HOST`は未設定なら`127.0.0.1`。明示できる値は`127.0.0.1`・`::1`・`0.0.0.0`だけです。コンテナ内から接続を受ける場合は`BIND_HOST=0.0.0.0`を明示し、ホストへの公開はloopbackに限定します。

`SIGTERM`と`SIGINT`をServiceLifecycleで処理し、graceful shutdown後に終了します。通常のサービス終了はexit 0です。`/version`の値はソースにある公開release定数だけを使用し、環境・git SHA・hostname・内部例外は返しません。`Server`ヘッダーも付けません。503固定ProblemのHTTPテストはテスト用の依存注入を使用し、公開の障害切替URLや環境変数は追加していません。

`swift test --force-resolved-versions`には、実socket経由の200/503、Accept不一致・404の情報非公開、設定の境界値、実子processのHTTP応答とSIGTERM終了を含めます。Hummingbirdのliveテストと子processのテストは一時的なローカルportを使用します。失敗時のprocess cleanupはテスト自身が起動した子processだけを対象とします。

ローカルコンテナはApple `container`を使用し、Docker・Docker Composeは使いません。API Key・秘密鍵・DBパスワード等が必要になる作業では停止し、ユーザーへ確認します。無断の秘密値生成・既存credential探索・接続時のtrust回避は行いません。

参照: [Swift OpenAPI Generator](https://github.com/apple/swift-openapi-generator)、[OpenAPI validator](https://openapi-spec-validator.readthedocs.io/en/latest/)、[blindlog-api](https://github.com/zunda-pixel/blindlog-api)。

[AGENTS.md](AGENTS.md) と [CONTRIBUTING.md](CONTRIBUTING.md) に従い、Issueの依存関係を満たしてから独立Review Agentを並行起動して実装します。共通規則適用元: [sauna-studio/.github@075c6695309d](https://github.com/sauna-studio/.github/tree/075c6695309d28baad2dc1391d7d3821b81142cc)。

## Apple container / PostgreSQL のローカル環境

[ローカル環境の手順](docs/LOCAL_DEVELOPMENT.md)と[検証記録](docs/LOCAL_VALIDATION.md)を参照してください。Docker Engine/Desktop/CLI/Composeは使用しません。APIは127.0.0.1:8080、永続開発DBは127.0.0.1:55432、使い捨てSwift統合テストはhelper実行中だけ127.0.0.1:55433へ公開します。DBの承認済みローカル専用パスワードはGit除外の.local/secrets内、0700/0600で保持し、値を表示しません。

施設アクセスとchallengeの保証範囲・検証手順は[ローカル認証基盤](docs/LOCAL_IDENTITY.md)を参照してください。

APIの参照実装はユーザー指定[blindlog-api固定commit](https://github.com/zunda-pixel/blindlog-api/tree/82a13ed73fff44984e8954781d669cf8320883ea)です。[構成・compiler設定・依存の対応表](docs/BLINDLOG_REFERENCE.md)に従います。
