# ローカル実行

Swift6.4.2 / Python3.11以上 / Apple container1.5.0を使用する。Docker Engine/Desktop/CLI/Composeは使わない。公開OCI imageはdigest固定。Containerfile.localのSwift imageはローカル用であり、本番最適化済みimageとは扱わない。

## API

```sh
container system start
python3 scripts/local_container.py build
python3 scripts/local_container.py start
python3 scripts/local_container.py smoke
python3 scripts/local_container.py status
# 必要時だけ、自分のlabelのcontainerを停止/削除 (volumeは対象外)
python3 scripts/local_container.py stop
python3 scripts/local_container.py remove
```

APIは127.0.0.1:8080に限定。別portはstart/smoke双方へ --port 18080 等を指定する。runtimeはnonroot10001、read-only rootfs、tmpfs、cap-drop ALL。既存の同名containerは勝手に置換しない。build contextはContainerfile/Package/lock/Sources/Testsだけを一時directoryへcopyし、.local/.env/.git/host credentialを渡さない。

## PostgreSQL18

このセッションではユーザーがlocal-only DB password生成を承認済み。別目的の鍵・API credential生成は含まない。値をチャットに送らず、既存ファイルを表示/上書きしない。

```sh
# 初回のみ。生成前にgitignoreとprivate permissionsを検査する
python3 scripts/local_postgres.py setup
python3 scripts/local_postgres.py start
python3 scripts/local_postgres.py configure-role
python3 scripts/local_postgres.py status
swift build --force-resolved-versions
PGPASSWORD_FILE="$PWD/.local/secrets/postgres-app-password" swift run --skip-build SaunaDBCheck
```

DBは127.0.0.1:55432、database sauna_local、app role sauna_app。admin/app credentialを別ファイルに分離し、directory0700/file0600、Git除外する。Postgres18のvolumeは/var/lib/postgresql、容量2G。host/localともSCRAM。再起動時はowned container/volumeを保持し、roleの権限を検証し、passwordはresetしない。停止はlocal_postgres.py stop、再開はstart→configure-role→診断の順に実行する。volume/secretの自動削除は実装しない。

DB pool/診断はlocal-loopback専用。remote接続・Cloud SQL TLS・認証/HTTP業務認可はまだ実装していない。schema/Atlasは[ローカルmigration](LOCAL_MIGRATIONS.md)を参照する。/healthはlivenessでありDB障害状態を返さない。

Linux APIとPostgreSQL 18の実接続は、検証用の同一Apple container VM内で確認できます。事前にこのリポジトリの `Containerfile.local` からAPIイメージをローカルでビルドし、Pythonの依存関係と承認済みのローカルDBパスワードを用意します。

```sh
.venv/bin/python scripts/local_linux_api_db.py --api-image sauna-api:local
```

[#146](https://github.com/sauna-studio/sauna-api/issues/146) の検証では一時 VM 内に制限権限の DB `sauna_employment_worker_test` を作り、API から VM のループバックで接続します。社員再確認のワーカーは起動しません。登録オプションが HTTP 200 を返した後、DB 所有者がローカルソケットから同じ DB のチャレンジと初回登録情報を照合します。両方が返信の ID に対応する1件ずつであること、アプリにチャレンジ・認証情報の削除権限や監査行の参照・削除権限がないこと、SIGTERM で API が正常終了することを確認します。既存 DB は使いません。

HTTPトレースは `SAUNA_LOCAL_OTLP_HOST` を指定した場合のみ、OTLP/HTTPの `4318/v1/traces` に送信します。APIは生成済みのOpenAPI operation IDとHTTPステータスを記録します。検証でCollectorを併用する場合は、専用の `container network create --internal` ネットワークに信頼できるCollectorを配置し、上の検証コマンドに `--network <名前> --collector-ip <CollectorのIPv4>` を追加します。このローカル経路は平文HTTPです。

Collectorの検証設定例を一時ディレクトリの `otel.yaml` に保存します。

```yaml
receivers:
  otlp:
    protocols:
      http:
        endpoint: 0.0.0.0:4318
exporters:
  debug:
    verbosity: detailed
service:
  pipelines:
    traces:
      receivers: [otlp]
      exporters: [debug]
```

```sh
collector_name="sauna-otel-test-$(uuidgen | tr '[:upper:]' '[:lower:]')"
collector_label="studio.sauna.local-collector"
container network create --internal --label "$collector_label=$collector_name" "$collector_name"
container run -d --name "$collector_name" --network "$collector_name" --no-dns \
  --label "$collector_label=$collector_name" --read-only --cap-drop ALL \
  --mount "type=bind,source=$OTEL_CONFIG_DIR,target=/probe,readonly" \
  ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib@sha256:e40d61f10c9a617cca1ffd1be4d7e2b3a4b0f0001798ff07e58cabe82e618cea \
  --config=/probe/otel.yaml
container ls
# COLLECTOR_IP に上で表示された Collector の IPv4 を設定する。
.venv/bin/python scripts/local_linux_api_db.py --api-image sauna-api:local \
  --network "$collector_name" --collector-ip "$COLLECTOR_IP"
# 合成データ専用の Collector の出力だけをローカルで検査する。
container inspect "$collector_name" | jq -e --arg name "$collector_name" --arg key "$collector_label" \
  'length == 1 and .[0].configuration.id == $name and .[0].configuration.labels[$key] == $name' >/dev/null &&
  container logs "$collector_name" 2>&1 | grep -E 'service.name: Str\(sauna-api\)|Name +: (getHealth|beginPasskeyRegistration)$|http.response.status_code: Int\(200\)'
# 所有ラベルと名前が一致する場合だけ片付ける。
container inspect "$collector_name" | jq -e --arg name "$collector_name" --arg key "$collector_label" \
  'length == 1 and .[0].configuration.id == $name and .[0].configuration.labels[$key] == $name' >/dev/null &&
  container delete --force "$collector_name"
container network inspect "$collector_name" | jq -e --arg name "$collector_name" --arg key "$collector_label" \
  'length == 1 and .[0].configuration.name == $name and .[0].configuration.labels[$key] == $name' >/dev/null &&
  container network delete "$collector_name"
```

`OTEL_CONFIG_DIR` には `otel.yaml` のある一時ディレクトリの絶対パスを指定します。秘密情報を含まないこのディレクトリと設定ファイルには、CollectorのUID 10001がアクセスできるよう、それぞれ0755と0644を設定します。上の例では [Collector Contrib 0.165.0](https://github.com/open-telemetry/opentelemetry-collector-releases/releases/tag/v0.165.0) と `jq` を使います。実際の受信は、Collector で `service.name=sauna-api`、`getHealth` と `beginPasskeyRegistration` の各スパンと HTTP 200 を確認して判断します。接続試験の成功だけで配送成功とは判断しません。DB と outbox のトレースやメトリクスはこの検証に含めません。

## 検証

```sh
swift build --force-resolved-versions
env -u PGPASSWORD_FILE swift test --force-resolved-versions
.venv/bin/python scripts/local_integration_db.py
.venv/bin/python scripts/local_integration_db.py --restrict-employment-audit
.venv/bin/python scripts/validate_openapi.py
.venv/bin/python -m unittest discover -s scripts -p 'test_*.py'
```

DB を使う Swift 試験では、上記の2回の `local_integration_db.py` がそれぞれ専用ポート 55433 で新しい VM を起動します。データの後始末に必要な権限は[通常の試験用 VM](LOCAL_MIGRATIONS.md) に限って追加します。既存の 55432 には試験データを入れません。Containerfile の Linux テスト工程には DB パスワードを渡さず、Linux API の実行時の接続は上記の同一 VM で別途検証します。

## 予約履歴の専用接続

[#241](https://github.com/sauna-studio/sauna-api/issues/241) では、[決済後も含む予約履歴](PENDING_RESERVATIONS.md#決済後も含む予約履歴を読む)を実行ファイルから返すために、施設1件の専用接続を設定できます。3項目をすべて指定し、`SAUNA_LOCAL_AUTH=1` と併用します。

| 環境変数 | 内容 |
| --- | --- |
| `SAUNA_HISTORY_PASSWORD_FILE` | 専用ログインのファイルの絶対パス。`sauna-integration-db-` で始まる0700のディレクトリ直下の `cancellation-password`（0600） |
| `SAUNA_HISTORY_FACILITY_ID` | ログインに登録された施設の UUID |
| `SAUNA_HISTORY_RUN_ID` | 使い捨て DB の実行 ID（小文字の UUID） |

接続先は `127.0.0.1:55433` の `sauna_cancellation_worker_test` に限ります。この DB と認証情報は `local_integration_db.py --cancellation-worker` が毎回作り、終了時に破棄します。`sauna_local`、ほかの使い捨て DB、リモートは指定できません。これらには関数とロールを設置していないためです。既存 DB への導入は、別途承認を得て行います。

HTTP を始める前に、両方の接続の DB、実行 ID、ロール、権限と、専用ログインが指定の施設を読めることを確認します。一部だけの指定、一致しない値、期限切れ処理や署名検証用の接続との併用では起動しません。

この DB は履歴の確認に必要な権限だけを通常接続に与えています。仮押さえの取消を実行できないため、`cancel_hold` も案内しません。署名検証用の接続がなく Passkey ではログインできないので、準備時に作る合成セッションで確認します。

専用ログインは取消の受付にも使うロールで、DB では受付の関数も実行できます。実行ファイルは、次の設定がない限り履歴だけを有効にし、取消の試算・申請・照会には503を返します。履歴だけを許すロールの分離は、既存 DB への導入時に検討します。

### 取消の受付を試す

[#268](https://github.com/sauna-studio/sauna-api/issues/268) の `SAUNA_LOCAL_CANCELLATION=1` を上の3項目に加えると、同じ接続で、本人の取消と施設都合の取消の試算・申請・照会を受け付けます。指定した施設以外の取消は受け付けません。利用者には404、その施設に所属するスタッフには503を返します。ほかの値や、履歴の設定がない場合、専用ログインが受付の関数を実行できない場合は起動しません。

受け付けた取消は記録されるだけです。返金の[定期実行](LOCAL_MIGRATIONS.md#返金の定期実行)は、Stripe への接続がないため動きません。返金がある取消は、予約履歴に取消済み、返金の手続き中と表示され続け、枠も空きません。

### 取消した予約の枠を解放する

[#270](https://github.com/sauna-studio/sauna-api/issues/270) の `SAUNA_RELEASE_PASSWORD_FILE` に、履歴用のファイルと同じディレクトリの `release-password` を絶対パスで指定すると、実行ファイルが5秒ごとに枠を解放します。`SAUNA_LOCAL_CANCELLATION=1` も必要です。

- 対象は、返金がない取消、返金の成功を記録した取消、[施設が枠を空けると決めた取消](LOCAL_FACILITY_HTTP.md#予約枠を空ける)です。解放してよいかは、1件ごとに[解放の関数](LOCAL_MIGRATIONS.md)が予約をロックして確かめ直します。
- 解放できない取消や一時的な失敗があっても、続きへ進みます。一覧の終わりまで進むと、先頭から見直します。
- 紛争や割当の食い違いなどで解放を断られた取消は、10分空けてから確かめ直します。確かめるたびに施設の行をロックするためです。
- 接続先の DB、実行 ID、ログイン、権限、施設を HTTP の開始前に確かめます。合わなければ起動しません。
- 断られた取消と失敗は、件数だけを警告として記録します。予約や利用者の ID は残しません。断られた件数が続くときは、個別の確認が必要です。Stripe には接続しません。

## 施設境界の次の設計

業務entityはfacility_idを明示し、施設内entity参照は(facility_id,id)の複合unique/FKで越境を防ぐ。user identityは施設membershipと分離する。UUIDは識別子であり認可の代替にしない。複合PK/FKのDB制約とappのDDL権限分離はローカル実装・検証済み。Swift施設アクセス層は[ローカル認証基盤](LOCAL_IDENTITY.md)を参照する。認証済sessionによるHTTP施設認可は後続Issueで実装する。

## 社員資格の定期再確認

社員確認の対象として登録された施設・ユーザーの組だけをDBキューで扱います。ワーカーは1件ずつ取得し、5秒間隔で次の照会を行います。照会不能なら5分後、適格なら1時間後に再確認します。非適格が確定した場合は、取得した紐付け・施設ロール・リースが現在も有効であることを確認し、施設ロールの失効と監査行を同じ更新で保存します。同時更新で行がロックされている場合はリースの期限後に再確認します。PostgreSQLの行バージョンは短いリース中の変更検知に使います。他施設のロールと利用者セッションは維持します。監査に保存するのはSauna側の施設・ユーザーID、照会ID、失効時刻です。本番での監査表の閲覧権限と保持期間は [Issue #36](https://github.com/sauna-studio/sauna-api/issues/36) で扱います。

ワーカーは既定で停止しています。合成モードを起動するには、`SAUNA_LOCAL_EMPLOYMENT_RECHECK=synthetic-ineligible`、`SAUNA_LOCAL_AUTH=1`、`PGDATABASE=sauna_employment_worker_test` を明示し、APIとDBの接続先をループバックに設定します。照会対象は、検証専用の固定ユーザーID・テナントID・グループIDの3つが一致する登録だけです。このモードは一致した登録に非適格を返します。専用DBは下記の統合テストが新規コンテナ内に作成します。監査の権限と削除方法は[ローカル監査手順](LOCAL_EMPLOYMENT_AUDIT.md)を参照してください。

```sh
.venv/bin/python scripts/local_integration_db.py --filter WorkspaceEmployment
.venv/bin/python scripts/local_integration_db.py --restrict-employment-audit --filter executableStartsSyntheticEmploymentWorkerAndExitsWithSIGTERM
```

実Workspaceとの紐付け、対象登録、運用時の起動設定は [Issue #4](https://github.com/sauna-studio/sauna-api/issues/4) と [Issue #14](https://github.com/sauna-studio/sauna-api/issues/14) で扱います。
