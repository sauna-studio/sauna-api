# ローカルAtlas migration

## 現在の利用状態（2026-12-12）

`sauna_atlas_replay`は現在ローカルAPI/Webの利用中DBであり、使い捨てではない。`scripts/local_migrations.py test --base <trusted-full-SHA>` は `migration_ci.py --runtime apple` に委譲し、新規VMで検証する。既存のreplay DBは操作しない。所有markerが一致しても利用中データを破棄する許可にはならない。fixtureの掃除は自分が作成した正確なIDを照合して個別に行い、schema/DB/volumeをresetしない。

以下のscratch準備・reset手順と実行結果は初期段階の履歴であり、現在の実行許可や最新CIの証明ではない。migrationの受入条件はIssue8で別途追跡する。新規の使い捨て検証環境が必要なら利用中の固定名へ流用せず、隔離と所有の設計を先に行う。

対象: [Issue8 / B04](https://github.com/sauna-studio/sauna-api/issues/8)と[Issue9 / B05](https://github.com/sauna-studio/sauna-api/issues/9)のDB部分。Issue6/7のローカルHTTP/接続pool実装に続く作業であり、未push・未mergeの積み重ねである。

## Swift 統合試験で失敗箇所を調べる

[#182](https://github.com/sauna-studio/sauna-api/issues/182) の [FixtureDatabase](../Tests/SaunaAPITestSupport/FixtureDatabase.swift) を通る施設・予約・認証の試験は `scripts/local_integration_db.py` から実行する。接続先を自動で置き換えず、ホスト `127.0.0.1`、ポート `55433`、DB `sauna_atlas_replay`、ユーザー `sauna_app`、パスワードファイルの絶対パスを明示した場合だけ接続を試みる。既定ポートの既存 DB へは向けない。

接続後も PostgreSQL 18 の使い捨て環境の印、接続ユーザー、管理権限の有無、試験専用の削除権限を確認してから準備に入る。不一致なら後片付けにも入らない。これは誤接続を防ぐ検査で、認証を代替しない。診断と、別の DB を使用する制限権限・入金確定ワーカーの検証は別経路で行う。

[Issue #111](https://github.com/sauna-studio/sauna-api/issues/111) の切り分けには、Apple `container` と承認済みのローカルアプリ用パスワードファイルを使う。各実行で専用ポート 55433 に新しい PostgreSQL 18 の VM を起動する。以下は上から順に実行し、先に観測なしの結果を確認する。

```sh
.venv/bin/python scripts/local_integration_db.py
.venv/bin/python scripts/local_integration_db.py --restrict-employment-audit
.venv/bin/python scripts/local_integration_db.py --observe
.venv/bin/python scripts/local_integration_db.py --observe --restrict-employment-audit
```

### 起動直後の時刻変更を待つ

Apple `container` 1.7.1 が使う [TimeSyncer](https://github.com/apple/containerization/blob/baf212e5a8e432e539beee325050aa26443a154d/Sources/Containerization/TimeSyncer.swift#L31-L58) は通常30秒ごとにゲストの実時間を設定する。[上流の報告](https://github.com/apple/containerization/issues/1019) と同様に、使い捨て VM で時計が約460ミリ秒戻り、見積りの失敗直後には合成セッションの作成時刻が DB 時刻より410ミリ秒先だった。別の実行では時計が戻っても失敗しなかった。過去の失敗すべてとの因果関係は未確認である。

[暫定対応 #111](https://github.com/sauna-studio/sauna-api/issues/111#issuecomment-7861867553) として、通常・監査権限制限付きともに、パスワードの仮置きファイルを削除してから Swift 試験の前にゲストの時計変更を1回待つ。固定した PostgreSQL イメージ内の Perl と [Linux の timerfd](https://man7.org/linux/man-pages/man2/timerfd_create.2.html) を非特権の `postgres` ユーザーで使用する。実時間の不連続な変更を示す `ECANCELED` のみを受け入れる。通常のタイマー満了、想定外の標準出力、待機失敗は `guest clock change` の失敗として扱い、Swift を起動せずに VM を後片付けする。

ゲストの待機上限は同期周期に10秒の余裕を加えた40秒、ホストのコマンド上限は起動・終了も含めて50秒。検知した変更の発生元や、その後の時計の単調性は保証しない。認証・見積りの期限判定は維持し、失敗した試験を自動再試行しない。上流の時刻同期処理や固定イメージの変更時は #111 の削除条件を再確認する。

### 診断と後片付け

失敗時は通常の `fixture` と監査権限を制限した `restricted` を区別し、起動、DB 準備、Swift 試験、後片付けなど失敗した段階を標準エラーに出す。自動削除と後片付けが競合した場合は、一覧を再取得して自分の VM が消えたことを確認する。所有情報が不正なら削除しない。

ポート検査は `127.0.0.1:55433` への通常の bind だけを使う。`EADDRINUSE` の場合は2秒経過後に一度だけ待機を知らせ、開始から35秒を上限に再確認する。macOS の別の一時ポートで、サーバー側から先に切断すると再び bind できるまで約30秒かかったため、5秒の余裕を設けた。この結果だけでは過去の VM の起動失敗の原因は特定できない。期限に達した場合や別のエラーでは、認証情報を読む前に停止する。ポートの強制再利用、リスナーへの接続、他のプロセスの停止は行わない。再確認結果は [#111](https://github.com/sauna-studio/sauna-api/issues/111) で追跡する。

`--observe` は一時 VM 内のソケットから既存の DB 所有者 `sauna_admin`（非スーパーユーザー）で読み取り専用の集計を行う。観測のたびに一時的に接続を1本使い、次の観測まで250ミリ秒待つ。観測回数、前回より DB 時刻が戻った回数と最大の戻り幅（ミリ秒単位で切り上げ）、対象 DB の `sauna_app` と `sauna_assertion` を合算した接続数とそのうち未取得のロックがある接続数の各最大値、サーバーの接続上限だけを出力する。短い待ちや観測間の時刻変化を見逃すことがある。最大値は観測時点の値で、全接続枠の使用数や失敗原因を示すものではない。途中で観測に失敗した場合は取得済みの集計を残して実行を失敗にする。調査記録には集計と失敗段階だけを転記し、生ログや識別子を含めない。

## 現在の隔離検証・CI

通常の検証は新しい使い捨てclusterで行う。ローカルはApple `container`だけを使い、既存のPostgreSQLやcredential fileへ接続しない。

```sh
# origin/main等のレビュー済み履歴から、実在する完全SHAを明示する。
migration_base=$(git rev-parse refs/remotes/origin/main)
.venv/bin/python scripts/migration_ci.py --runtime apple --base "$migration_base"
```

入力は追跡済みの schema.sql、migration SQL、atlas.sum、SQL 試験、replay スクリプト、明示した確定用関数・権限・試験データに限定する。symlink・非regular・未追跡入力を拒否し、検査後のバイト列を固定する。private fileや.gitはstageしない。candidateのatlas.sum symlinkがhost側のAtlas hashで外部fileを書き換えないよう、canary作成前にこの検査を行う。

trusted base の guard を Git から取り出し、既存 migration SQL のバイト列、14桁の版番号の一意性、新規の版がすべて基準より後に続くこと、許可した DDL を検査する。Atlas hash/validate で再計算した履歴改変と破壊的 DDL の検出も試す。方針の拡張は新しい SQL を提出する前に独立した PR でレビューする。workflow 自体の改変へ耐える保証とは区別し、通常のレビュー・必須 check を維持する。

[#153](https://github.com/sauna-studio/sauna-api/issues/153) で事前審査する `20261219100012_verified_checkout_confirmation.sql` は `checkout_attempts.checkout_release_valid` を単一の ALTER 文で同名の検証済み CHECK に置き換える。従来の条件に `confirmed` かつ `paid_on_time` だけを追加する。[審査対象の全文](../scripts/test_migrations.py) と一致するファイル名と全バイトの SHA-256 を [guard](../scripts/local_migrations.py) で固定する。この版の別名、末尾改行の変更、他の制約への置換、追加の SQL は許容しない。ほかの版での DROP も許可しない。

[#177](https://github.com/sauna-studio/sauna-api/issues/177) の事前審査は `20261219123305_recovered_checkout_event.sql` に限定する。`checkout_event_receipts` で初回に個別取得した成功イベントを区別するため、既定値 false の必須列 `recovered` と、true には入金済みを要求する CHECK を一つの ALTER 文で追加する。上記と同じく版ごとにファイル名と全バイトを固定し、両版の入れ替えや別の列追加を拒否する。審査対象にも過去の履歴との照合と版の順序検査を適用する。[#176](https://github.com/sauna-studio/sauna-api/issues/176) でこの SQL を適用し、通常アプリに新しい列の INSERT を許す。既存の受領と HTTP 受領の既定値は false。受領時刻の指定や更新・削除を許可しない。確定専用処理は取得経路を参照せず、従来の権限を維持する。

既存データの移行検査では使い捨ての PostgreSQL 18 に旧スキーマと合成した受領188件・履歴3件を用意し、既存の全項目と DB の受領時刻を適用後と比較した。未払いを回復済みとする追加は CHECK で拒否され、再適用後もジャーナルに変更はなかった。実際の制限権限での復旧は `python scripts/local_integration_db.py --restrict-employment-audit --filter ReceiptRecoveryDatabaseTests` で検証する。

[#258](https://github.com/sauna-studio/sauna-api/issues/258) の事前審査は `20261228055204_facility_cancellations.sql` に限定する。[ADR-0059](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0059-facility-cancellation.md) に沿って、取消の受理 `reservation_cancellations` に次の変更を一つの ALTER 文で加える。

- 施設都合を判断した人 `decided_by`（`users` への外部キー）と理由の区分 `closure_reason` の列を追加する。既定値はなく、既存の行は両方が空のまま利用者都合を表す。
- 金額の制約 `cancellation_price_valid` を同名で置き換える。判断した人がいる行には、期限に関わらず全額返金を求める。利用者都合の条件は変えない。
- 新しい制約 `cancellation_decision_valid` で、片方だけの記録、予約した本人による判断、決めていない理由を拒否する。

ファイル名と全バイトを固定し、ほかの版での列の追加や制約の置換は許可しない。この変更だけでは、施設都合の受理を書き込む関数も権限も増えない。

生成した SQL を使い捨ての PostgreSQL 18 で適用し、合成した13通りの行で、両方の制約が許可と拒否を分けることを確認した。移行の前に合成した受理300件（24時間ちょうどと、それより1マイクロ秒短い場合を含む）と返金の開始200件を置き、適用後も全列が変わらず、新しい2列が空で、すべての制約が検証済みになることも確認した。判断した人が owner か manager だったかは表では検査せず、受理の関数が検査する。

表の書き換えは起きないが、既存の行を制約の検査で読む。適用中は `reservation_cancellations` を占有し、`users` への書き込みも待たせる。`users` に書き込んだ取引が開いたままだと、適用とその後ろの取消の処理が待ち続ける。既存 DB へ適用するときは、書き込みを止めてから行う。

後続 PR では検査方針のマージ後の main を基準に、隔離した PostgreSQL 18 と Atlas Community 1.3.0 で差分を再生成する。生成時刻に由来する名前を除いて出力をバイト単位で照合し、一致した場合だけ予約済みのファイル名で配置する。最新の履歴全体から Atlas で atlas.sum を生成し、過去の SQL とチェックサム行が不変なことを確認する。新しい版が先に入った場合や生成結果に差がある場合は審査をやり直す。再実行、既存行の検証、状態の組み合わせ、権限の拒否を試す。実 DB でのロック時間、確定権限や入金の真偽の保証はこの検査の範囲に含まれない。

公式PostgreSQL18 imageをdigest固定し、OS postgresとして新しい一時clusterだけをinitdbする。local peer/kernel identityを使い、明示pg_identでpostgresから一時sauna_admin/app roleへ対応させる。両DB roleはNOSUPERUSER/NOCREATEDB/NOCREATEROLE/NOREPLICATION/NOBYPASSRLS。これはSQL権限分離の検証であり、同一OS userを別のOS境界に分ける方式ではない。Unix socketは0700、TCP listenは空、host HBAはreject、password/trust認証や新しい秘密値は使わない。

ローカルはnetwork none、host portなし、read-only rootfs、一時tmpfs、public inputのread-only mountだけを使う。UUID名/所有labelを確認して自分のcontainerだけをcleanupする。GitHub Actionsは標準のjob containerを使い、job network自体をnoneにしているとは主張しない。DBは同じsocket-only制限を使い、postgres実行環境からGitHub/PG/Atlasの継承環境を除外する。公式Atlas Community1.3.0はOS/arch別の固定SHA256を照合してから実行する。

検証内容は空DBへのapply、二度目のrevision journal byte同一、schema.sqlとの差分なし、実driftの検出とcolumn保持、明示したcanary除去後の差分なし、制限された接続による [db/tests](../db/tests) の全SQL試験。fixtureはROLLBACKされる。正本・既存migrationは変更しない。ローカルでCIのLinux amd64 job全体を実行したとは扱わず、その結果はPRの実CIで確認する。

[確定履歴の権限試験](../db/tests/016_confirmation_permissions.sql) は通常の `sauna_app` で閲覧・書込み・権限切替の拒否を確認する。[履歴と決済の対応を検査する SQL](../db/tests/017_confirmation_history.sql) だけを、使い捨ての `sauna_atlas_replay` に限って peer 接続する `sauna_confirmation_test` で実行する。このロールは非所有者で、履歴には入力列の追加だけを許可する。合成した親行の準備と事後の変更拒否を試すための権限を含む。実際の確定処理には別の権限設計が必要になる。

[返金履歴の試験](../db/tests/014_checkout_refund_history.sql) では施設と予約の組み合わせ、遷移、重複、成功と失敗の競合を検査する。アプリには施設、予約、変更前後の状態の4列への追加だけを許可し、時刻の指定、閲覧、更新、削除を拒否する。権限の設定は一つの取引で完了させる。Swift 統合試験の使い捨て DB では、結果の確認と片付けのために閲覧と削除も許可する。

CIのtrusted baseはPR base SHA、push before SHA（新規branchのall-zeroだけfetched origin/main）、manual実行の必須base_shaから選ぶ。完全SHA・commit存在・HEADのancestor・過去migrationの存在を検証し、HEAD自身への暗黙fallbackは設けない。manual入力もレビュー済みmain履歴のSHAを指定する。

## 署名検証用の接続と公開鍵の権限

[#223](https://github.com/sauna-studio/sauna-api/issues/223) の[権限試験](../scripts/assertion_replay.sh)は、上記の `migration_ci.py` で、既存の権限制限 SQL 試験と決済・取消の競合試験を終えた後に実行する。過去の migration と既存 DB は変更しない。

1. `sauna_atlas_replay` だけに接続を許す。固定したロールとその所属はクラスタの初期化権限で用意し、テーブル所有者が[列権限](../db/assertion/001_grants.sql)を設定する。通常接続に以前付与した公開鍵の列の読取も撤回する。
2. 一時的な設置用ログインから `sauna_assertion_owner` に切り替え、[固定関数](../db/assertion/002_verification.sql)の作成と実行権の制限を一つの取引で行う。再設置後も余分な個別付与を検出する。スキーマの作成権限と所属を撤回し、設置用ログインを無効にして接続拒否を検査する。
3. [権限照合](../db/assertion/003_verify.sql)では、ロールの属性・所属、列・表の実効権限、公開鍵の読取を付与した相手、関数の所有者・戻り値・検索先・実行者を検査する。第三者への付与や `PUBLIC` への重複した付与も意図的に加え、拒否することを確認する。
4. 実際の通常接続と署名検証用の接続で、公開鍵の直接参照、更新結果を通した取得、ロールの切替を拒否する。アカウント行の待機を DB で観測し、同じ鍵を別接続が待機せずロックできることを確認する。待機中の権限変更、鍵の失効の確定とロールバックを区別する。

[#225](https://github.com/sauna-studio/sauna-api/issues/225) では、通常の Swift 統合試験も同じ列権限と署名検証用の関数を使う。`python scripts/local_integration_db.py` は新しい VM のソケット上でロールと関数を用意し、設置権限を撤回してから TCP を開く。再起動後に接続規則と実行 ID を確認する。ホストには `127.0.0.1:55433` だけを公開する。

- 既存のアプリ用ファイルは通常接続だけで再利用する。署名検証専用の資格情報は実行ごとに一時ファイルに用意する。署名検証を使う試験（`FixtureDatabase.withAuthentication`）では両接続でロール、DB 名、実行 ID と主要な権限を確認してから書き込みを始める。監査制限、入金確認、取消の専用試験には署名用の接続設定を渡さない。
- 通常ロールには登録に必要な INSERT を残す。`003_authentication.sql` は公開鍵の SELECT 権限がないことを確認する。ソケット試験では旧構成の列権限を意図的に付与してから撤回し、導入後の権限を検査する。
- [署名検証の設定](LOCAL_IDENTITY.md#署名の検証と専用接続)を既存 DB へ適用する際は、双方のロール、関数と権限、専用の資格情報、対応する API を同時に切り替える計画が必要になる。`local_migrations.py apply` は通常ロールの公開鍵読取を撤回するが、専用接続を用意しない。`verify` 単独では権限を検査しない。旧 API のまま権限を変更すると署名検証が失敗する。既存 DB への導入、永続的な資格情報の発行、本番環境は今回の検証範囲に含めていない。

## Workspace 紐付け開始前の再認証

[#230](https://github.com/sauna-studio/sauna-api/issues/230) は、[ADR-0053](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0053-workspace-link-authorization.md) の4段階の履歴を追加する。[前進 migration](../db/migrations/20261219180947_workspace_link_intents.sql) ではスタッフ用セッションの利用者とハッシュ、利用元を複合外部キーで照合できるようにする。既存の社員やセッションから申請を推測して作らない。

| 表 | 追加するログイン | 前段階との対応 |
| --- | --- | --- |
| `workspace_link_intents` | `sauna_app` | スタッフ用の利用元と本人のセッションを照合する。チャレンジは32バイトで重複不可。 |
| `workspace_link_consumptions` | `sauna_app` | 発行時刻と期限を保持し、署名検証前に消費する。 |
| `workspace_link_authorizations` | `sauna_assertion` | 消費時刻と期限に加え、認可に使う鍵の所有者を照合する。 |
| `workspace_link_handoffs` | `sauna_app` | 認可時刻と期限を引き継ぎ、後続処理への引き渡しを記録する。 |

すべての段階で申請 ID は主キーであり、同じ利用者と有限の時刻を要求する。発行から最長5分間だけ利用できる。期限ちょうど、前段階より早い記録、時刻や期限の差し替えを拒否する。どちらの接続にもこの4表の更新・削除・切り詰めを許可しない。通常側で生成したチャレンジを DB から読み直せるのは署名側で、署名側から引き渡しはできない。参照権は列単位であり、申請の本人・消費済みかどうかの絞り込み、現在時刻とセッション・鍵の失効、署名と UV は別途 [#232](https://github.com/sauna-studio/sauna-api/issues/232) の認証処理で検査する。

[通常権限の SQL](../db/tests/021_workspace_link_intents.sql) はロールバックする。[両接続の試験](../scripts/workspace_link_replay.sh) は署名用ロールの設置後にソケット接続だけで実行する。各段階で2接続が同じ主キーを挿入するときに、後続が実際に待機したことを PostgreSQL で確認する。先行側のコミットとロールバックで結果を分け、別の接続で件数と保存時刻を照合する。セッションや施設ロール、所属の再確認対象が増えないことも検査する。

この段階では申請と Google 側の情報は紐付かない。申請の期限切れや親の失効で行は自動削除されず、履歴から参照されている認証情報やセッションの物理削除は制限される。既存環境へ適用する前に保持・削除の手順、ロールごとの列権限、複合索引の追加に伴う待機と切替順を確認する。

## 施設ごとの入金確定候補と結果の反映

[#160](https://github.com/sauna-studio/sauna-api/issues/160) の施設とロールの対応表は Atlas の対象とし、通常アプリに権限を与えない。表の作成だけでは候補取得は有効にならない。[試験スクリプト](../scripts/confirmation_replay.sh)が、通常の SQL 試験のロールバックを確認した後に同じ使い捨てクラスタで別接続の検査を行う。2施設を使う[合成データ](../scripts/fixtures/confirmation_candidates.sql)は接続をまたいで観測するためにコミットし、クラスタとともに破棄する。

- [列ごとの参照権限](../db/confirmation/001_reader_grants.sql)と[結果の反映に必要な権限](../db/confirmation/002_writer_grants.sql)は通常の DB 管理ロールが設定する。行ロックのため対象表で最低1列の更新を関数所有者に許可する。履歴は指定列の参照と追加だけを許可する。
- 一時的な導入用接続から専用の非管理者に切り替えて関数を設定する。これらのファイルをスーパーユーザーで実行しない。関数作成と同じ取引で PUBLIC の実行権限を取り消し、[候補取得](../db/confirmation/001_candidates.sql)、[反映](../db/confirmation/002_apply.sql)、[再確認](../db/confirmation/002_outcome.sql)だけを試験用 LOGIN に許可する。導入後はロール切替権限、導入用のログイン、所有者が専用スキーマ内にオブジェクトを作る権限を取り除く。
- 所有者の列権限、関数の引数・戻り値・定義・検索パス・実行権限を確認する。再適用で定義が同一であること、余計な権限が残る場合に検査が失敗することも確認する。これは Atlas のスキーマ差分検査と別に行う。
- 同一名で再作成したロール、登録名との不一致、未登録、権限失効後の同じ接続、他施設、指定外の分離レベルでの拒否を確認する。通常アプリからの関数呼出し、ワーカーからの直接の業務表操作も許可しない。

[#162](https://github.com/sauna-studio/sauna-api/issues/162) の[合成予約](../scripts/fixtures/confirmation_effects.sql)を使い、履歴追加の失敗によるロールバック、応答を読み捨てた取引の再確認と、同じ決済の確定と停止を検査する。並行試験は2接続の PID を取得し、`pg_blocking_pids` が先行接続を返すまでコミットさせない。登録失効、明細追加、割当解放、返金の記録などが先に確定した場合は後続処理が再確認して拒否する。

実環境にロールや関数を導入する手順ではない。既存 DB や Swift の通常の統合試験 VM には、これらの LOGIN を追加しない。

### 入金照合ワーカーの接続試験

[#167](https://github.com/sauna-studio/sauna-api/issues/167) の [Swift 試験](../Tests/SaunaAPIServerTests/ConfirmationWorkerDatabaseTests.swift)は、Apple container が起動済みの macOS で次を単独実行する。

```sh
python scripts/local_integration_db.py --confirmation-worker
```

- [起動処理](../scripts/confirmation_database.py)は新規の PostgreSQL 18 VM を使う。通常の試験と同じ `127.0.0.1:55433` が空いていることを調べ、入力、スキーマ、前提拡張を検査する。今回の VM だけで使う DB パスワードを所有者限定の一時ファイルに生成し、VM の専用ディレクトリに読み取り専用で渡す。既存の認証情報を使わない。
- TCP を無効にした状態で上記のロール導入、権限・失効の検査、合成データの準備を行う。関数の導入権限とテスト用の peer マッピングを取り除き、専用 DB `sauna_confirmation_worker_test` の `sauna_checkout_east` だけが TCP で接続できる設定で再起動する。コンテナ内は明示的に `0.0.0.0` で待ち受け、ホストでは IPv4 ループバックだけに公開する。
- 起動後の TCP 接続で、別の DB、担当外の LOGIN、通常アプリ、管理者がパスワード照合前に拒否されることを検査する。Swift にはビルドに使う環境変数と専用のファイルパス、実行 ID だけを渡す。
- Swift は今回の VM の識別子、DB、接続ロール、分離レベル、直接権限を照合する。担当外施設、直接の読み書き、ロール変更、壊れたカーソルの拒否を SQLSTATE で確認する。担当施設の候補をページ単位で取得し、複数通知の順序と整数マイクロ秒を照合する。
- `--observe`、`--filter`、`--restrict-employment-audit` との併用を拒否する。Swift の終了成功と、検証完了後に一度だけ出る今回の実行 ID を必要とする。生の出力は表示しない。終了時は所有ラベルを検査した VM と一時ファイルを破棄する。

[#170 の試験](../Tests/SaunaAPIServerTests/ConfirmationScenarios.swift)は2つの独立した接続プールを使い、通知の重複、並行処理、停止の前後と入金時刻の照合を検査する。各プールの上限を1接続にし、外部照会中の再読を確認する。ロック待機そのものは #162 のソケット試験で検査する。

切断対象の接続で実行 ID、DB、ロール、バックエンド PID を確認する。[試験専用の受信処理](../Tests/SaunaAPIServerTests/ConfirmationReplyLoss.swift)は認証後に PostgresNIO の受信経路に取り付け、[CommandComplete](https://www.postgresql.org/docs/18/protocol-message-formats.html) を判別する。反映文の完了応答、またはコミットの完了応答をドライバへ渡す直前に接続を閉じる。別の接続で元の PID の終了を待ち、[関数統計](https://www.postgresql.org/docs/18/monitoring-stats.html#MONITORING-PG-STAT-USER-FUNCTIONS-VIEW)で反映が1回、コミット応答消失時だけ結果の追加読取りが1回であることを確かめてから保存状態を照合する。統計の `track_functions=pl` はこの使い捨て VM だけで設定する。

実際の外部決済や本番への適用は検証していない。ソケット専用のマイグレーション試験と通常・制限権限の統合試験も、それぞれ別途実行する。

## 予約時の取消規定

[#180](https://github.com/sauna-studio/sauna-api/issues/180) は施設の版を `facility_cancellation_policies`、新規予約の規定を `reservation_cancellation_terms` に保存する。複合外部キーで施設・予約・本人・作成時刻と、施設・発効時刻・両規定を照合する。後者は NULL を一部だけ含むと外部キーの検査を受けないため、全項目の有無を CHECK でも検査する。未来の版を参照できない。既存予約のデータは補完しない。

通常アプリは版を参照し、保存行を参照・追加できる。保存行の予約作成時刻は指定できず、親の予約 ID・施設 ID・作成時刻を変更できない。直接 SQL を実行できる主体が新規予約に古い有効版や版なしを割り当てることまでは防げない。[最新版の選択](CANCELLATION_PRICING.md#予約に適用する規定) は予約を保存する SQL が行う。保存行単独で返金を許可しない。

[SQL 試験](../db/tests/018_reservation_cancellation_terms.sql) は使い捨て DB に管理者が固定の合成規定を用意し、通常のアプリ接続で制約と列権限を検証する。Swift 統合試験の一般の使い捨て環境だけに、規定の追加・削除、保存行の削除、旧予約の同時刻ページングを再現するための作成時刻更新を許可する。

### 施設にMVPの取消規定を発行する

[#205](https://github.com/sauna-studio/sauna-api/issues/205) の [発行用 SQL](../db/cancellation/publish_mvp_policy.sql) は、[MVP の規定](CANCELLATION_PRICING.md) を対象施設の新規予約に適用する。利用者都合は `at_least_24_hours_before`、施設都合は `manual_review` に固定する。マイグレーションやサーバーの起動時には実行しない。

1. 環境と接続先、対象 DB 名、対象施設の UUID を個別に確認する。所有者の専用接続を新しく開き、既存の接続・認証設定を使う。以下は適用先が承認されているときの書式で、接続情報や秘密値をコマンドに含めない。
2. 非スーパーユーザーの `sauna_admin` 本人で、他ロールとの相互の所属、作成・複製・RLS 回避の権限がなく、DB と対象4表を所有することが条件となる。現行のローカル開発 DB の初期管理者はスーパーユーザーのため対象外。ロールや認証設定を変更して実行しない。
3. `psql` の新規セッションから、2変数を毎回両方指定する。施設 ID はハイフン付きの小文字表記を使う。

```sh
psql -X -w --single-transaction --set=ON_ERROR_STOP=1 \
  --set=policy_database='<確認したDB名>' --set=policy_facility='<確認した施設UUID>' \
  --file=db/cancellation/publish_mvp_policy.sql
```

入力は取引の終了時に破棄する一時表に渡す。分離レベルは READ COMMITTED に限定し、施設行をロックする前後で所有者と権限を検査する。同じ規定が最新なら再実行しても追記しない。別の版で置き換えた後の再実行、未来の版、既存予約や版と重なる発効時刻は拒否する。発効時刻は待機後の DB 時刻で決める。待機中に確定した予約を含め、過去の予約や保存行は変更しない。

コミットの結果が不明な場合は、確認した施設の `facility_cancellation_policies` を発効時刻の降順で読み、最新の両規定と過去の版を確認する。別の版が発行済みなら判断を仰ぎ、発効時刻の変更や過去の規定の削除はしない。

[使い捨て DB の試験](../scripts/policy_replay.sh) で、対象の省略や誤り、別のログイン、施設のロック待機中の権限変更、二重実行、先行取り消し、同一マイクロ秒の予約、発行の失敗、後発の版の保護を検証する。Swift でも施設ロック待機後の保存、無料明細を含む最初の利用開始、24時間ちょうどと前後1マイクロ秒を検証する。

## 確定後の取消履歴

[#188](https://github.com/sauna-studio/sauna-api/issues/188) は [ADR-0046](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0046-confirmed-cancellation-history.md) に沿って顧客本人からの全体取消を記録する4表を追加する。既存予約への補完は行わない。確定入金、予約と仮押さえの確定状態、期限後入金の返金履歴は保持する。

| 表 | 制約で保証する範囲 |
| --- | --- |
| `reservation_cancellations` | 施設・予約ごとに受理1件、申請 ID は全体で一意。確定入金と元の規定、本人、仮押さえ、位置のある明細の利用開始時刻に結び付ける。予約作成から確定と受理までの順序を検査し、開始前の受理に限定する。施設都合の受理では、判断した人と理由の区分も残し、全額返金に限る。 |
| `cancellation_refund_starts` | 返金額が正の受理だけに送信前の開始を1件記録できる。冪等キーを別の開始に流用できない。 |
| `cancellation_refund_results` | 返金成功は同じ申請の返金額・開始時刻・冪等キーを参照し、返金 ID を一意に保存する。返金不要は受理の返金額が0で、開始への参照と返金 ID がすべて空のときだけ許す。 |
| `cancellation_inventory_releases` | 同じ申請・仮押さえで、返金成功または返金不要の記録以後に解放完了を1回だけ記録できる。 |

該当規定がない場合、手動確認の規定、開始時刻以降は自動受理できない。開始の24時間前は経過時間で判定し、ちょうど86,400秒前を含める。対象の全額を返金するか、全額が取消料になる場合だけ記録する。いずれの運用規定も有効にしていない。

通常アプリには4表の表・列権限を与えない。[権限の試験](../db/tests/019_cancellation_permissions.sql) は通常アプリで行う。[履歴の試験](../scripts/fixtures/cancellation_history.sql) はソケット専用の使い捨て環境だけで、非スーパーユーザーの所有者が合成データを使って実行する。照合専用の権限では実行できない。[同時書き込みの試験](../scripts/confirmation_replay.sh) は別接続の待機を PostgreSQL で確認してから、先行の書き込みをコミットまたはロールバックする。

この移行だけでは実際の取消を受け付けない。最も早い明細の選択、当時の有効版、本人の認可、停止履歴、期限後入金の返金との重複、外部返金の成功は受理・実行時に別途検査する。在庫の実際の解放と完了記録は同じ取引で行う必要がある。

## 顧客による取消の受理

[#190](https://github.com/sauna-studio/sauna-api/issues/190) で追加した `cancellation_request_roles` は施設ごとの接続と有効状態を管理する。移行直後は空で、追加時の既定は無効。ロール名と OID の両方を照合する。ロールを作り直す場合は旧対応を無効にし、既存の接続を終了して、管理者が新たな対応を検証する。対応の自動引き継ぎはない。

使い捨ての socket 専用クラスタでは [権限と競合の検証](../scripts/cancellation_replay.sh) が `customer_cancellation` を作成する。入金確定・通常アプリ・取消の接続を分ける。権限を継承せず所属のない専用ログインは、対応する一施設で [試算と受理](../db/cancellation/002_accept.sql)、[結果照会](../db/cancellation/001_access.sql)、[本人の予約履歴](../db/cancellation/006_reservations.sql) だけを呼び出せる。分離レベルは READ COMMITTED を要求する。スキーマ内の関数は検索先を固定し、非ログイン所有者に [列権限](../db/cancellation/001_grants.sql) と割当照合の実行権限を与える。行ロックに必要な UPDATE も列を指定する。設置用の所属と CREATE 権限は設置後に取り消す。

[#218](https://github.com/sauna-studio/sauna-api/issues/218) は試算と新規受理だけが使う内部関数 `offer` の直接呼出を関数所有者に限定する。申請ログインが呼び出せる関数は、これとは別の入口に限る。試算後に利用開始を48時間動かした合成明細で、ロック待機前に確認した旧額を拒否することを検査する。実際の DB 時刻の経過を待つのはセッション期限の試験。24時間ちょうどと1マイクロ秒後の差は履歴の制約と Swift の単体試験で確認する。

設置後に列単位の余分な付与、関数の定義・公開範囲、他の接続からの直接アクセスを検査する。別接続の競合は `pg_blocking_pids` で待機を確認してから確定またはロールバックする。対象外の照会による認証行の保持は別接続からの `FOR UPDATE NOWAIT` で検出する。通常の Swift 統合 DB と入金確定ワーカーにはこの設置用スクリプトや合成データを渡さない。

### 本人の予約一覧と明細

[#234](https://github.com/sauna-studio/sauna-api/issues/234) と [ADR-0054](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0054-customer-reservation-history.md) に従い、顧客の取消と同じ施設別接続に [reservations](../db/cancellation/006_reservations.sql) の実行権を追加する。[#237](https://github.com/sauna-studio/sauna-api/issues/237) の [HTTP](PENDING_RESERVATIONS.md#決済後も含む予約履歴を読む) はこの関数だけから読む。既存 DB や本番への導入は含まない。処理は設置用 SQL に限られ、履歴表や過去の migration は変わらない。

- 施設の登録、顧客のセッションとログイン鍵を共有ロックする。別人の予約やページの位置は本人確認後、顧客の行をロックする前に拒否する。ロック待機後に新しい文を開始し、同じ時点の予約、明細、入金、返金と割当を調べる。読み終わりにも資格と時刻を検査し、失効したら全行を破棄する。
- 一覧は予約 ID を指定せず、作成日時と ID の降順で1〜20件を返す。前ページの末尾を起点にする場合は同じ施設・本人の ID から時刻を引き直す。明細は予約 ID を指定し、起点なし・上限1で明細位置の順に返す。仮押さえに結び付かない下書きはどちらにも含めない。起点・予約が見つからない場合は `P0002`、正常な最終ページの後は0行。セッション不成立は `28000`、接続と施設の不一致は `42501`、不正なページ指定は `22023`、見積もり・明細の欠落や金額の不整合は `22000` とする。
- 予約、決済、返金、要確認を別々に返す。決済の通知だけで確定とは表示しない。取消後は送信許可と同じ申請の成功結果を照合する。後から停止した場合も、確認済みの返金成功と要確認を両方返す。期限後入金に対する返金は遷移履歴、開始時刻、保留・成功時の請求根拠も必要。古い記録で検証できない場合は要確認とする。未解決の決済・返金や未利用の確定予約で割当が不足すれば要確認とし、解放後の取消・返金履歴は再販売後でも表示できる。
- 施設都合の取消かどうかを `by_facility` で返す。判断した人と理由は返さない。
- 操作は DB 上の候補に限る。HTTP では設定の有無と [#236 の決済先の条件](https://github.com/sauna-studio/sauna-api/issues/236) も照合し、満たさない決済の案内を除く。実行時の認可、CSRF、価格や期限の再検査は必要。履歴の取得時には外部通信や業務データの更新を行わない。

[専用の検証](../scripts/reservation_history_replay.sh) はソケット専用の使い捨て環境でのみ実行する。[合成データ](../scripts/fixtures/reservation_history.sql) は取消の専用 DB の準備にも使い、Swift から実 HTTP で読む。2施設での同じ予約 ID、時刻差1マイクロ秒と同時刻を含む21件の一覧、無料明細、期限後入金と返金、再販売後、施設・鍵・セッションの失効とロック待機中の期限切れを調べる。設置時に余分な列の付与と必要な列の不足も検出する。

### 取消の受理時に割当を記録する

[#197](https://github.com/sauna-studio/sauna-api/issues/197) の [移行](../db/migrations/20261219144247_cancellation_claim_snapshots.sql) は、割当と予約明細の位置を含む一意索引と、割当ごとの `cancellation_claim_snapshots` を追加する。施設・予約・申請・仮押さえ、見積もり・割当の位置、予約明細の位置を複合外部キーで結ぶ。過去の受理には行を追加しない。

- [受理](../db/cancellation/002_accept.sql) が新しい親を書き込んだときだけ同じ取引で保存する。対象は1〜256件。保存後の別の文で受理時の全件を確認し、待機後にも本人・時刻・返金額の条件を検査する。過不足や失敗があれば親と子を一緒に取り消す。
- [内部関数](../db/cancellation/002_allocations.sql) は呼出者の権限で実行する。対象の予約と全割当のロックが必要。解放済みを含む割当総数、未解放で明細と一致する件数、保存件数を照合し、全列を両方向に比較する。見積もりの通貨・明細・総額と請求単位も再確認する。関数単独で本人や施設を認可しない。
- 保存表は通常・入金確定・申請の接続から直接扱えない。申請の関数所有者には列単位の参照と追加だけを許す。[試験](../scripts/cancellation_replay.sh) では専用の設置権限を外す前に、[4明細・6割当の予約](../scripts/fixtures/cancellation_allocations.sql) を使って保存の途中失敗、設備や座席の変更、一部解放、過不足、履歴の欠落を検査する。Swift 試験にはこの追加データを入れない。

[ADR-0047](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0047-cancellation-allocation-snapshot.md) の受理時の保存と照合が対象。返金と在庫解放は実行しない。

### 顧客の取消申請と受理結果を Swift から検証する

[#220](https://github.com/sauna-studio/sauna-api/issues/220) の HTTP 試験もこのコマンドで実行する。通知の再送を終えた後、同じ施設で試算・申請・照会を行い、別接続から取得した受理日時・利用開始日時と照合する。解放後の再送と他人の申請の拒否、固定した問題応答とレスポンスヘッダー、試験用のアプリログも検査する。専用試験の成功記録はこの確認後に出力する。外部のトレース出力は検査しない。

試算では本人、CSRF と施設を検査し、専用接続を使う時点で上限1の通常接続を再取得できることを確認する。旧版と24時間規定、開始済みや受理済みの拒否を同じ予約での申請・照会と組み合わせる。

[#193](https://github.com/sauna-studio/sauna-api/issues/193) の結合試験は `python3 scripts/local_integration_db.py --cancellation-worker` で単独実行する。通常・監査制限・入金確定用の試験と同じホストポート 55433 を使うため、並行実行しない。テスト名のフィルターや観測モードは指定できない。

- 所有ラベル付きの Apple container に新しい PostgreSQL 18 の DB `sauna_cancellation_worker_test` を用意する。顧客の確認に限った通常接続、一施設の取消申請、同施設の返金送信、在庫解放、通知再送の受領試験でそれぞれ別の一時パスワードを使う。既存 DB・既存パスワードを使わない。テスト専用の合成セッションは実行 ID とは別に毎回生成し、ホストの非公開ファイルに限定する。照合値だけを VM に渡し、準備後に受け渡し用のファイルを削除する。
- socket のみの段階で表・列・関数の権限、登録施設、受理・返金・解放履歴の初期状態を確認する。入金確定から再利用するのは呼出者権限で動く割当検査だけ。peer の設置用の対応を取り除いた後、専用 DB の5ロールだけに SCRAM を許可する。ホストへの公開は loopback のみ。
- [Swift 試験](../Tests/SaunaAPIServerTests/CancellationWorkerDatabaseTests.swift) は実行 ID、DB、ロール、権限を検査し、顧客と申請の照合、期限・失効、同一申請の並行呼び出し、応答消失を確認する。セッション・認証情報の失効は対象の接続が実際にロックを待っていることを確かめてから確定する。同一申請の競合での DB の待機は上記の socket 試験でも確認する。パスキーの署名はこの合成データでは検証しない。
- 障害は認証と接続確認の後、試験用のクライアントだけで応答を破棄する。初回受理の SQL 応答を失う場合と COMMIT 応答を失う場合で、旧接続の終了と別の接続、関数の呼出回数を確認する。Swift の終了コードと今回の完了記録1件を要求し、失敗時にも所有者を確認して VM を片付ける。ホストや通常 DB の実行でこの専用試験がスキップされた場合、成功件数に数えない。

[#213](https://github.com/sauna-studio/sauna-api/issues/213) の[送信専用接続の試験](../Tests/SaunaAPIServerTests/CancellationRefundDatabaseTests.swift) は同じコマンドで実行する。顧客による受理後、別々の接続から同じ申請を照会し、初回の許可を確定できた呼び出しだけが送信する。通信は模擬し、送信処理の記録には実際の PostgreSQL 18 を使う。照会中に上限1のプールから接続を再取得し、許可の SQL 応答と COMMIT 応答をそれぞれ破棄して、関数の実行回数、再接続、別接続での許可の有無、送信回数を検査する。

送信ログインは `cancellation_refund` の準備・許可・停止・結果保存・照会の5関数だけを使う。申請側の内部5関数の実行権限はログインできない送信関数と解放関数の所有者に追加する。

[#215](https://github.com/sauna-studio/sauna-api/issues/215) の[在庫解放の接続試験](../Tests/SaunaAPIServerTests/CancellationReleaseDatabaseTests.swift) は、顧客の申請から模擬通信の結果を経て同じ予約の解放を確認する。返金不要と全額返金済みでそれぞれ、2接続からの実行と履歴の一致を確認する。解放の SQL 応答と COMMIT 応答を失った場合は、元の接続が閉じたことと関数の呼び出し回数を照合する。座席ごとの更新結果やロック待機の確認は別の socket 試験で行う。

[#216](https://github.com/sauna-studio/sauna-api/issues/216) の[再送試験](../Tests/SaunaAPIServerTests/CancellationRedeliveryTests.swift) は、署名を付けて既存の Checkout 受領先へ実 HTTP で送る。署名用の入力は公開試験ベクトルを使う。返金不要、送信応答消失後の成功、返金失敗、解放前と解放後の停止を含める。同じ成功通知と遅れて届いた未払い通知、期限外の署名、金額や決済の違い、別施設で使用済みの通知 ID を区別する。受領記録、受理結果、返金 ID と結果、解放時刻を再検査し、同じ処理を明示的に呼び直しても送信許可・返金結果登録・割当更新や外部通信が増えないことを確かめる。

受領試験用のログインはこの使い捨て環境に限る。確定済みの予約と決済の照合に必要な列を読み、通知の7列だけを追加できる。既存のロック処理には施設、仮押さえ、予約、決済試行の各1列に UPDATE 権限が必要で、実際にその列を更新できる権限でもある。認証・申請・送信・解放の権限は与えない。本番用のロール設計や外部との疎通検証は含まない。

[#237](https://github.com/sauna-studio/sauna-api/issues/237) の[履歴の試験](../Tests/SaunaAPIServerTests/ReservationHistoryDatabaseTests.swift) は、受理の前と全処理の後に実 HTTP で読む。21件のページ送り、明細、他人・別施設・下書き・存在しない ID の非開示、セッションと鍵の失効、行ロックの待機上限、決済の設定と条件による操作の有無、取消後の返金待ち・返金不要・返金済みを確認する。通常・送信・解放・受領のログインと別施設の要求が関数を実行できないことも調べる。[#241](https://github.com/sauna-studio/sauna-api/issues/241) の[実行ファイルの試験](../Tests/SaunaAPIServerTests/HistoryExecutableTests.swift)は、同じ DB に接続した実際のプロセスで履歴を読み、取消の3つの経路が503のままで受理を記録しないこと、実行 ID・施設・パスワードの不一致で HTTP を始めずに終了することを確認する。

申請・送信・解放・通知再送と履歴の試験が完了してから、今回の実行 ID を含む完了記録を1件出力する。

### 返金不要の取消で全割当を解放する

[#195](https://github.com/sauna-studio/sauna-api/issues/195) は [移行](../db/migrations/20261219145122_cancellation_release_roles.sql) で空の `cancellation_release_roles` を追加する。登録時の既定は無効。[権限設定](../db/cancellation/003_release_grants.sql) は送信に共通の読み取り・行ロックも含むため、取消申請の Swift 試験でも導入する。解放の所有者はログインできない。解放用のログイン・施設登録と [関数](../db/cancellation/003_release.sql) は使い捨ての socket 試験と取消申請の Swift 試験だけに導入する。

- 専用ログインの名前・OID・施設・有効状態、ロール属性と双方向の所属を検査する。ログインに表の直接権限を与えず、返金不要、全額返金後、[施設の決定](#手作業で対応した取消の予約枠)のそれぞれに完了と結果照会の2関数を公開し、ほかには、解放を試みる取消を探す `pending` だけを公開する。`pending` は対象を挙げるだけで、解放を許可しない。関数所有者にはセッション・Passkey の権限を与えない。業務データで書き換えるのは対象の `inventory_claims.released_at` だけ。他の列の UPDATE 権限は行ロックに必要になる。通常アプリの既存の在庫操作権限は変えない。
- `complete_without_refund` は、施設・予約・申請を指定する。受理済みの本人を取得し、申請時と同じ順で予約一式をロックする。待機後に完了記録を再照会する。未完了なら、[受理時と共通の照合](../db/cancellation/002_accept.sql) で元の入金、最初の利用、規定、停止情報を確認する。受理時の金額と [割当履歴](../db/cancellation/002_allocations.sql) がすべて一致した場合だけ、返金不要、全割当の解放、完了を一括で確定する。更新件数が不足した場合も途中の変更を残さない。
- `outcome` は返金不要と解放完了が同じ申請にそろったときだけ、その時刻を返す。完了後に新たな停止記録や別の予約が追加されても元の結果を返す。別接続で処理中の場合や COMMIT 応答の消失後に0件でも、未実行と断定して自動再試行しない。
- [2接続の試験](../scripts/release_replay.sh) は `pg_blocking_pids` で競合を確認する。施設登録の失効、別決済、返金や紛争、座席変更、一部・全部解放済みの拒否を試す。更新を1件だけ省くトリガーと完了記録を拒否する制約は、この使い捨て DB に試験中だけ導入する。同時実行・先行処理のロールバック、再販売後の照会と再実行も検査する。

### 全額返金の送信許可

[#203](https://github.com/sauna-studio/sauna-api/issues/203) は [ADR-0049](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0049-confirmed-refund-dispatch.md) に沿い、受理時点で全額返金と決まった本人の申請を対象とする。返金額を申請時の値から変更しない。施設都合の判断は保留であり、この経路では扱わない。

- 新しい [4表](../db/migrations/20261219152954_cancellation_refund_dispatch.sql) は空で、施設への登録は既定で無効。ロール名、OID、施設、属性、双方向の所属と READ COMMITTED を検査する。通常アプリと各処理のログインには新しい表の直接権限を与えない。送信用ログインは[送信許可と停止の3関数](../db/cancellation/004_dispatch.sql)と[結果の2関数](../db/cancellation/005_receipt.sql)、[対象を探す関数](#返金の定期実行)だけを実行する。申請、入金確定、在庫解放のログインでは実行できない。
- [共通の読み取りと行ロック](../db/cancellation/003_release_grants.sql)と[送信専用の権限](../db/cancellation/004_dispatch_grants.sql)を分ける。送信用関数の所有者には、返金 ID の対応行と成功記録の照合・追記に必要な列を許可する。在庫解放、期限後用の ID 列への追加、セッションや認証情報へのアクセスは許可しない。署名が変わった内部関数 `customer_cancellation.booking_basis` は引数を明示して呼ぶ。既存環境に適用する際は旧3引数版と権限の管理が必要で、同名の関数を作るだけでは更新できない。
- `prepare` は施設、予約、申請を確認する。予約一式に続いて返金開始と対象をロックし、別の文で金額・元の決済・規定・割当と停止条件を再確認する。新規の開始と照合対象は同じ取引で記録する。対象のない旧開始は補完しない。再取得では元のキーと時刻を維持する。請求照合値があるときは照会だけを行う。停止中でも取得できる情報は送信の根拠にならない。
- `authorize_once` は照会した注文と返金のキー、決済 ID、通貨、金額、マイクロ秒単位の各時刻を再照合する。照合中の他の返金、紛争、別決済、割当の変更があれば新規の許可を返さない。請求の照合値と送信許可を両方追加した場合だけ真を返す。送信はその取引のコミット成功を確認した呼び出しに限る。応答消失や未確定の照会結果を理由に再送しない。
- 請求の照合値の一意性は期限後の入金と共有する。通常アプリは従来の列権限で照合値を参照・追加できる。先に照合値がある場合は、同じ値でも新しい許可には使わない。許可の複合外部キーと請求行の制約により、許可ごとに同じ施設・予約の請求行が1件必要になる。入金確認用の関数所有者は許可の施設 ID と予約 ID だけを読める。[入金確定の再照会](../db/confirmation/002_outcome.sql)では当該許可と結び付いた1件だけを除外し、別の観測があれば不整合とする。
- `stop` は割当に変更があっても、施設と同じ申請、返金キー、決済 ID を確認して停止理由を記録できる。後から空の一覧が返っても停止は取り消さない。再取得の `stopped` は専用の停止理由のほか、現在の紛争、別の返金、申請・割当の不整合も反映する。

[送信許可の試験](../scripts/dispatch_replay.sh)は使い捨ての socket 専用 DB で実行する。別施設の同じ請求の競合、待機中のロール所属変更、取消後の再試行、登録を1件だけ省略した場合の全体の取り消し、通常アプリが先に請求行を追加する場合を検査する。試験用の権限変更はこの DB の中に限る。外部との通信、返金結果と在庫解放の連携、既存環境への適用は含まない。

### 返金の定期実行

[#272](https://github.com/sauna-studio/sauna-api/issues/272) では、送信と同じ専用ログインに、対象を探す `cancellation_refund.pending` を加える。返金額があり、成功も停止も記録していない取消を、予約 ID の順に最大100件返す。対象を挙げるだけで、送信は許可しない。

[定期実行](../Sources/SaunaAPIDatabase/CancellationRefundRunner.swift)は、1件ずつ既存の処理に渡す。送信の許可は再発行せず、許可済みのものは照会だけを行う。

| 結果 | 次に確かめるまで | 人の確認 |
| --- | --- | --- |
| 成功 | 一覧から外れる | 不要 |
| 返金サービスで処理中 | 5分 | 不要 |
| 許可済みだが、返金が見つからないか、照会の結果がそろわない | 5分 | 続くときに必要 |
| 停止を記録した | 一覧から外れる | 必要 |
| 紛争などをほかの処理が記録した、または処理の対象にならない | 10分 | 必要 |
| 通信や DB の失敗 | 1分 | 続くときに必要 |

- 人の確認が必要な件数と失敗の件数だけを警告として記録する。施設、予約、返金の ID は残さない。
- 停止を記録した返金は一覧から外れるので、警告は一度しか出ない。残っている停止は `cancellation_refund_stops` にある。残りを監視する仕組みは、実際に動かす前に別途必要になる。
- 終了の合図が来たら、送信の許可を得る前なら中断し、許可は使わない。許可を得た後は、送信と返金 ID の保存まで終わらせる。許可は一度だけなので、間で止めると返金が送られないまま手作業になるためである。強制終了では防げない。
- 返金サービスへの1回の通信は30秒で打ち切る。送信を打ち切っても送り直さず、次の照会で結果を探す。
- 送信の許可を求めてから1分を過ぎたら送信しない。処理が長く止まった後に再開しても、[手作業で返金した後](#手作業で対応した返金の記録)に自動の返金が送られないようにするためである。許可は使ったままになり、以後は照会だけを行う。
- 実行ファイルでは動かない。実際の Stripe への接続がないためである。試験は模擬の応答で行う。

#### 成功を記録した後の照会

[#280](https://github.com/sauna-studio/sauna-api/issues/280) では、[ADR-0064](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0064-later-refund-checks.md) に沿って、[移行](../db/migrations/20261230155330_refund_checks.sql)で、前回の照会の時刻を残す `cancellation_refund_checks` を加える。通常のアプリに表の権限はない。

- `cancellation_refund.due_checks` は、照会の時期が来た成功済みの返金を最大100件返す。間隔は、成功の記録から35日までは1日、その後は7日とする。成功の記録と最初の利用予定のうち、遅い方から180日で終える。停止を記録したものは含めない。
- 照会は、成功を確認するときと同じ検査を使い、読み取りだけを行う。失敗、紛争、別の返金、食い違いは停止として記録する。成功の記録は消さない。
- 照会を終えたときだけ `record_check` が時刻を残す。照会の途中で失敗したときは10分後、結果がそろわないときは1時間後にもう一度行う。停止を記録したときは人の確認が必要な件数に数える。
- 返金の失敗は、申し立てや別の返金と同時に起きていても `failed` として記録する。申し立ても分かれば両方を残す。
- 照会が毎回失敗しても、施設の一覧には現れない。警告の件数だけに現れる。実際に動かす前に、この警告を監視する仕組みが必要になる。
- 新しい返金とは別の定期実行で、60秒ごとに時期が来たものを探す。返金と同じ理由で、実行ファイルでは動かない。
- 既存 DB へ適用するときは、移行、列の権限、送信と記録の関数、履歴と一覧の関数の順に行う。

### 全額返金の結果の保存と再照会

[#207](https://github.com/sauna-studio/sauna-api/issues/207) では、送信と同じ施設専用の接続で[照合済みの結果](../db/cancellation/005_receipt.sql)を処理する。DB の許可は送信の実行も外部応答の正しさも保証しない。呼び出し元は許可のコミットを確認し、外部との通信を終えてから新しい取引で呼び出す。空の検索結果やタイムアウトを失敗に変換しない。

1. `record_verified` は本人による申請、返金キー、許可された請求と元の決済、通貨、全額を照合する。送信許可のない申請や異なるキーは対象外。許可済みの対象に不正な金額・識別子などを受けたら、別の予約の ID を保存せずに停止する。
2. 正しく照合した ID は、期限後の経路と同じアドバイザリーロックを取得してから [共通の対応表](#返金-id-を期限後入金と確定予約の取消で共有する) に追加する。競合後は別の文で権限と同じ施設・予約・申請・決済・入金時刻・期限・返金 ID を再検査する。別施設にある対応行の情報を返さない。
3. 保留なら ID だけを残す。確定した失敗は ID と停止を残す。全額返金の成功には、保護された許可、停止の不在、元の予約・規定・全割当の再検査が必要で、結果時刻は待機後の DB 時刻で決める。許可時刻より早い成功を認めない。同じ ID の保留や重複成功で結果を上書きしない。失敗や別の ID を後から観測した場合は、元の履歴を維持して止める。
4. `receipt` は同じ施設・予約・申請・返金キーの許可について、照合済みの返金 ID、成功時刻、停止の有無を返す。成功前後の紛争や別の返金は [入金・取消に共通する判定](../db/cancellation/002_accept.sql) で検出する。成功と停止は同時に成立する。再送や解放の許可として扱わない。照会にもロックを使うので、専用の READ COMMITTED 取引で実行する。

[使い捨て DB の試験](../scripts/receipt_replay.sh) は、先行取引の確定・取り消しを別接続から待機し、同一 ID による異施設と期限後入金の競合、登録失敗、後から届いた停止、成功後の保留と在庫維持を確認する。保存の応答を使わない再照会も含む。実際の通信切断や決済サービスへの送金、成功後の在庫解放はこの試験の対象外。

### 全額返金が成功した後の在庫解放

[#208](https://github.com/sauna-studio/sauna-api/issues/208) では、[施設別の解放専用ログイン](../db/cancellation/003_release_grants.sql) で [2関数](../db/cancellation/003_release.sql) を追加する。送信側の関数を実行する権限や、返金成功に必要な ID・キー・開始時刻を書き込む権限はない。返金不要の結果を作る列権限はそのまま維持する。

1. `complete_after_refund` は同じ施設・予約・申請の受理済みの本人を確認する。施設権限、予約一式の順でロックし、さらに送信時に保存した返金対象をロックする。停止側もこの対象をロックするので、予約一式を取得しない停止処理とも直列化できる。待機後の別の文でログインの属性・所属と登録を再確認する。
2. 元の入金、申請の規定、返金開始、送信許可、全額成功、共通の返金 ID が一致することを検査する。成功時刻は許可以後で、解放時刻は成功以後となる。許可前の旧データや保留中の ID では解放できない。追加の返金・紛争・停止、割当の欠落、部分解放、受理時との違いがあれば中断する。
3. 返金不要の処理と共通の内部関数で、保存した割当の全件を更新し、完了記録を追加する。変更件数だけで判断せず、保存した各割当の解放時刻と完了記録の両時刻を再検査する。失敗時は全件を元に戻す。先に確定した返金の履歴は保持する。
4. `refunded_outcome` は同じ申請での解放を確認し、成功時刻と解放時刻を返す。既に完了していれば同じ時刻を返し、再販売した席を変更しない。後発の停止は返金の照会で確認し、完了履歴と区別する。返金不要の申請には従来の `outcome` を使う。

[複数接続の試験](../scripts/refunded_release_replay.sh) は使い捨ての DB で、停止と解放の競合、待機中の権限変更、先行取引の取り消し、無料明細を含む全件の解放、再販売、解放時刻や完了記録の保存失敗を検証する。既存環境への導入と外部との通信は含まない。

## 施設都合の取消の受理

[#258](https://github.com/sauna-studio/sauna-api/issues/258) では、[ADR-0059](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0059-facility-cancellation.md) に沿って、顧客の取消と同じ施設専用の接続に [3つの関数](../db/cancellation/007_facility.sql) を加える。次の3節の関数を含めた全27関数のうち、申請ログインが呼び出せるのは10関数になる。

| 関数 | 実行できる人 | 内容 |
| --- | --- | --- |
| `facility_preview` | owner、manager、staff | 取り消せるか、支払額、返金予定額、最初の利用開始を返す。ロックせずに読み、内容を返す文と返す直前に権限を確かめる |
| `facility_accept` | owner、manager | 理由と確認した金額を受け取り、全額返金の受理を記録する |
| `facility_outcome` | owner、manager、staff | 申請 ID で施設都合の受理の記録を返す |

- `facility_preview` の状態は、`accepted`（受理済み）、`unpaid`（支払い前）、`inactive`（支払いがないまま取消または期限切れになった）、`started`（利用開始後）、`own_booking`（本人の予約）、`available`（取り消せる）、`needs_review`（個別対応が必要）のどれかである。入金の記録があれば、予約が支払い待ちや期限切れのままでも `unpaid` や `inactive` とは示さない。`unblocked_claims` は、利用期間の全体が停止で覆われていない割当の数を表す。0でなければ、返金の後にその時間が再び売り出される。
- `facility_accept` は、施設の登録、申請 ID、予約一式、セッションと鍵、所属の順にロックし、待機後と書き込み後に権限と DB の時刻を検査する。同じ人が同じ条件で送り直した場合は、利用開始、返金、在庫の解放の後でも元の結果を返す。
- 返金の対象の検査（`cancellation_refund.eligible`）と返金後の解放（`cancellation_release.complete_after_refund`）は、判断した人がいる受理なら24時間の期限を問わない。金額が全額であることは、どちらの受理でも検査する。
- 顧客の照会と再送は、判断した人がいない受理だけを返す。

関数の所有者には、所属の4列の参照、所属の行ロックに必要な `created_at` の更新、停止の5列の参照を加える。申請ログインに表の権限は与えない。

[施設都合の試験](../scripts/facility_cancellation_replay.sh) は、同じ使い捨て環境で、役割と施設の拒否、顧客の取消との競合の両方の順序、待機中の失効、利用開始の通過、24時間以内の受理から返金と在庫解放までを確認する。返金の結果は合成した値で、Stripe には接続しない。

既存 DB へ適用するときは、移行、列の権限、返金・解放・照会の関数、施設都合の関数の順に行う。`reservations` と内部の `history_rows` は戻り値の列が増えるため、`CREATE OR REPLACE` だけでは更新できない。1つの取引の中で両方を削除し、`SET LOCAL ROLE sauna_cancellation_owner` で作り直し、`PUBLIC` の実行権を外して、申請ログインの実行権を戻す。設置後に外したスキーマの作成権と所有者ロールへの所属は、この間だけ戻す。所有者が変わると、履歴を読めなくなるか、管理者の権限で動くため、更新後に設置時と同じ所有者と定義の検査を行う。この更新は、新しい列を読む API より先に行い、戻すときは API を先に戻す。古い関数を設置した環境はまだなく、この更新手順は試していない。施設都合の受理が1件でもあれば、古い返金と解放の関数へ戻さない。[スタッフ向けの HTTP](LOCAL_FACILITY_HTTP.md#施設都合の取消)は、実行ファイルでは[使い捨て DB での設定](LOCAL_DEVELOPMENT.md#取消の受付を試す)がある場合だけ使える。既存 DB では、返金と解放の定期実行がそろうまで、施設都合の関数を呼び出せるようにしない。

### 取消した予約の返金の状況

[#274](https://github.com/sauna-studio/sauna-api/issues/274) では、同じ接続に、読み取りだけの [`facility_refunds`](../db/cancellation/008_facility_refunds.sql) を加える。owner、manager、staff が、利用者都合と施設都合の受理を、新しい順に最大50件ずつ読む（次のページの有無を調べる1件を含め、関数が返すのは51件まで）。

返金の状態は次の4つで、記録だけから決める。

| 状態 | 条件 |
| --- | --- |
| `not_required` | 返金額が0 |
| `succeeded` | 成功の記録があり、受理、送信の許可、成功の時刻が順に並ぶ。`resolved_at` も返す |
| `failed` | 成功の記録がなく、失敗による停止がある |
| `pending` | それ以外 |

人の確認が必要なときは、上から順に最初に当てはまる理由を `attention` に返す。

| 理由 | 条件 |
| --- | --- |
| `failed` | 失敗による停止がある。成功を記録した後に失敗へ変わった場合も含む |
| `dispute` | 紛争による停止か、紛争の観測がある |
| `needs_review` | ほかの停止、別の返金や入金、記録の食い違いがある。別の方法で返金した後に、自動の返金も成功した場合を含む |
| `delayed` | ほかの問題がなく、手続き中のまま、受理か送信の許可から24時間たった |

- 成功を記録した後に紛争や失敗が見つかっても、状態は `succeeded` のまま残る。表示するときは、必ず `attention` と合わせる。
- 成功を記録した後の失敗や紛争は、[その後の照会](#成功を記録した後の照会)が見つけると `attention` に現れる。見つけるまでに数日かかることがあり、期限の後の変化は見つからない。
- 利用者の予約履歴では、成功を記録した後に失敗した返金を `failed` とする。お金が届いていないためである。
- `failed`、`dispute`、`needs_review` は、決済サービスの管理画面で手作業の返金をしても消えない。対応したら[記録](#手作業で対応した返金の記録)する。
- `paid_at` は入金の時刻で、決済サービスで支払いを探す手がかりになる。同じ金額の別の支払いと取り違えないよう、これだけで支払いを特定しない。
- 送信の許可を使った後に、送信されないまま止まった返金は、記録からは区別できない。24時間後に `delayed` として現れる。
- 施設のすべての受理を並べ替えてからページを取り出す。確認が必要なものだけに絞ると、さらにすべての返金の記録を調べる。使い捨ての DB に合成データを1万件入れて HTTP で計った結果は、絞り込みが約2.2秒、絞り込みなしが約0.08秒だった。通信の打ち切りは10秒である。件数がさらに増えたら索引が必要になる。
- 枠の状態は `seats`（`held`、`releasing`、`released`）で返す。期限後の入金の返金は対象に含めない。
- 権限は読む前と返す直前に確かめる。途中で失った場合は例外にして、読んだ行を渡さない。

### 手作業で対応した返金の記録

[#276](https://github.com/sauna-studio/sauna-api/issues/276) では、[ADR-0062](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0062-refund-resolutions.md) に沿って、[移行](../db/migrations/20261230142855_refund_resolutions.sql)で `cancellation_refund_resolutions` を加える。取消ごとに番号を付け、結果、分かっていた問題、記録した人、時刻を追記する。通常のアプリに表の権限はなく、関数の所有者も参照と追加だけができる。

- `facility_resolve_refund` は、owner と manager だけが使える。画面で見た最後の番号と問題の一覧を受け取り、どちらかがいまの値と違えば何も記録しない。同時に記録した場合は、番号の一意制約で1件だけが残る。
- 内部の `refund_status` が、返金の状態と問題（`conflict`、`dispute`、`failed`、`other_payment`、`other_refund`、`delayed`、`duplicate`）を1か所で決める。一覧と記録の両方がこれを使う。
- 有効なのは最後の記録で、いまの問題がすべてその記録に含まれるときだけ `covered` が真になる。後から問題が加われば偽になり、`attention=true` の一覧に戻る。
- 有効な記録がある間は、`cancellation_refund.eligible` が新しい返金を対象から外し、`authorize_once` は送信を許可しない。記録と許可は同じ予約のロックを取るので、同時に進んでも後の方が先の結果を見る。取り消すと、自動の返金が再び対象になる。
- 送信の許可を得た返金は止められない。許可から24時間は `delayed` とせず、記録もできない。後から成功したら結果を記録し、別の方法で返金した記録があれば `duplicate` として一覧に戻す。成功の後に別の方法で返金したと記録した場合も同じで、その後の記録で対応済みにはできるが、`duplicate` は消えない。自動の返金が後から失敗したときだけは、二重ではなくなるので `duplicate` を外し、`failed` を残す。
- `refunded_in_stripe` の記録は、後から見つかる `other_refund` も含むとみなす。自動の照会が、その返金を見つけるためである。
- 問題がないときに記録できるのは、有効な記録の取り消しと、成功した後の `refunded_otherwise` だけになる。
- 記録は停止と予約枠を変えない。
- 関数の所有者には、業務用の表示名の参照も加える。記録した人の名前を一覧に示すためである。返金の送信を扱う関数の所有者には、番号と結果の参照だけを加える。

既存 DB へ適用するときは、移行、列の権限、返金の送信の関数、一覧と記録の関数の順に行う。古い送信の関数が残っていると、記録した後にも自動で返金するためである。`facility_refunds` は戻り値の列が増えるため、`CREATE OR REPLACE` では更新できない。古い関数を設置した環境はまだない。

### 手作業で対応した取消の予約枠

[#278](https://github.com/sauna-studio/sauna-api/issues/278) では、[ADR-0063](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0063-decided-seat-release.md) に沿って、[移行](../db/migrations/20261230151757_decided_seat_release.sql)で、枠を空ける決定の `cancellation_release_decisions` と、その完了の `cancellation_decided_releases` を加える。通常のアプリに表の権限はない。

- `facility_release_seats` は、owner と manager だけが使える。いまの問題をすべて含む有効な対応の記録があり、未解放の枠がある取消に、決定を1回だけ追記する。返金が不要か成功済みで問題がないのに枠が残った取消は、記録がなくても受け付ける。割当が変わると自動の解放が進まないためである。画面で見た記録の番号が違えば何も書かない。
- 受付の関数の所有者は、枠を書き換えられない。解放専用のログインの定期実行が決定を見つけ、`complete_by_decision` で解放する。予約一式をロックし、その予約の仮押さえに結び付く未解放の枠をすべて空け、同じ取引で完了を残す。受理時の割当と違っていても空ける。再販売した枠は別の行なので触れない。
- `cancellation_release.pending` は、返金の有無ではなく、使う関数を示す `path`（`without_refund`、`after_refund`、`decision`）を返す。
- 決定の後は、対応の記録を取り消しても自動の返金を始めない。すでに送信した返金は、枠を空けた後も照会を続ける。このときだけ割当の検査を省き、入金の検査は続ける。成功すれば記録し、別の方法で返金した記録があれば `duplicate` として一覧に戻す。
- 利用者の履歴の `refund_handling` は、返金の成功を確認していない取消に、いまの問題をすべて含む有効な記録があるときだけ、`facility_refund` か `facility_checked` を返す。担当者の申告なので、返金の状態と確認の要否は変えない。

既存 DB へ適用するときは、移行、列の権限、返金の送信、解放、履歴、一覧の関数の順に行い、新しい API より先に終える。`cancellation_release.pending`、`history_rows`、`reservations`、`facility_refunds` は戻り値が変わるため、`CREATE OR REPLACE` では更新できない。

## 画面 ID の照合前に受け取った完了情報

[#141](https://github.com/sauna-studio/sauna-api/issues/141) の `checkout_completion_observations` は、決済試行と同じ施設・予約の組に限って1行を保持する。DB が最初の記録時刻を付ける。[一覧からの復旧](CHECKOUT_ATTEMPTS.md)で画面 ID の照合を終える前に通信が切れても、後の未払い応答で解放しないために参照する。既存の試行の制約・権限は変更しない。

[SQL 試験](../db/tests/012_checkout_attempts.sql) では、通常のアプリが施設 ID と予約 ID だけを追加・参照できること、時刻の指定や読み取り、更新、削除、別施設の試行への参照、重複が拒否されることを検査する。Swift 試験の使い捨て DB では後始末のため削除を許可する。直接 SQL を実行できる主体による誤った保護記録の追加は防げない。保護記録だけで入金・返金を認めない。

## 返金の観測と請求の照合

[#142](https://github.com/sauna-studio/sauna-api/issues/142) の `checkout_refund_evidence` は決済試行の施設と予約を参照し、請求の照合値を持つ `charge` と、照合値を持たない `observed` を各1件に制限する。請求の照合値は32バイトで全施設を通じて一意。どちらの行も送信済み・返金済みを証明しない。既存の返金待ちに照合値を推測して追加しない。

[制限権限の SQL 試験](../db/tests/012_checkout_attempts.sql)で、施設、予約、種別、照合値だけを追加・参照でき、記録時刻の指定と参照、更新、削除が拒否されることを確認する。Swift 統合試験の通常の使い捨て DB だけに後始末用の削除権限を追加する。直接 SQL を実行できる主体による誤った追加は防げない。状態と返金キー、決済 ID、他の処理が保存した結果の確認は[照合処理](CHECKOUT_ATTEMPTS.md)が担う。

## 返金 ID を期限後入金と確定予約の取消で共有する

[#200](https://github.com/sauna-studio/sauna-api/issues/200) と [ADR-0048](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0048-shared-refund-identity.md) に基づき、`refund_bindings` に外部の返金 ID ごとに一組の施設・予約・決済と入金時刻・期限を保存する。期限以降の入金では同じ ID を持つ試行を、期限内の入金では元の申請に一致する返金開始を必須とする。保留中の ID を割り当てても、返金の成功や在庫解放を示すものではない。

通常アプリに許可するのは、申請 ID を除く指定列への追加だけ。確定予約の返金を登録・閲覧する権限はない。Swift の通常の使い捨て試験では後始末のため施設 ID の読取と削除を追加する。処理の流れは[決済試行](CHECKOUT_ATTEMPTS.md#同じ返金の重複登録を防ぐ)を参照。

### 既存の返金を移す手順

対象 DB と停止時間を明示して承認を得る。書き込みを停止し、実行中の取引を終了させ、両経路の処理が再開しないことを確認する。バックアップと復旧手順、移行履歴と配布 SQL の一致、所有者の権限を事前に確認する。

- 空の DB または両経路に返金 ID がない旧版では、2版を続けて適用できる。`local_migrations.py apply` は旧版に ID がある場合、途中の版、または導入状態が不明な場合、Atlas の実行前に停止する。事前検査は両外部キーの検証状態と列の対応を確認する。並行書き込みを防ぐ機能はない。適用後もスキーマに差異が残る場合はアプリ権限の設定に進まない。すでに適用された移行や既存権限は自動で取り消されない。
- ID がある場合は、承認した対象だけに Atlas を [20261219150504](../db/migrations/20261219150504_refund_bindings.sql) まで適用する。未適用の版数を確認し、`atlas migrate apply` にその件数を指定する。履歴の最新がこの版で全件適用済み、後続の外部キーが未導入であることを確認する。
- [転記 SQL](../db/upgrade/transfer_refund_bindings.sql) を表の所有者 `sauna_admin` 自身で実行する。非スーパーユーザーで DB 作成、ロール作成、レプリケーション、RLS 回避の権限を持たないことが必要。既存のローカル起動設定が作成する管理者はこの条件を満たさない。該当環境に既存の返金がある場合は停止し、所有権の扱いを別途検討する。管理者権限のまま実行したり、権限や既存データを自動で変更したりしない。
- 接続先を信頼できる設定に固定し、認証情報を引数やログへ出さない。専用の新しい接続で、トランザクション外から `psql -X -v ON_ERROR_STOP=1 -c "SET sauna.refund_binding_target='承認したDB名'" -f db/upgrade/transfer_refund_bindings.sql` 相当を実行する。対象名は独立に確認し、接続先から自動補完しない。生の診断や ID は記録しない。
- 転記は READ COMMITTED で履歴・試行・返金開始・結果・対応表をロックしてから、ID のある全行を検査する。古い形式の ID も変更しない。重複、矛盾、件数または全列の双方向の差異は失敗とする。ロック待ち5秒、文の実行30秒の上限を超えた場合も停止する。失敗時は個別確認とし、履歴の削除や勝者の自動選択を行わない。後続版の適用前であれば、転記を再実行して同一性を確認できる。
- [20261219150538](../db/migrations/20261219150538_require_refund_bindings.sql) を適用し、両方の外部キーが有効かつ検証済みであること、移行履歴、スキーマ、権限と新しい書き込み経路を確認してから再開する。転記済みの中間状態にも一括適用は使用しない。

[隔離試験](../scripts/refund_upgrade_replay.sh) は使い捨ての別 DB に旧版と合成データを用意する。重複、一部だけの転記、待機中の更新、再実行と両順序の書き込み競合を検査する。競合は所有者による模擬 SQL を使う。実環境での移行、外部送金、確定予約の返金担当者の権限設定は含まない。

## 認証情報とチャレンジの列権限

[#145](https://github.com/sauna-studio/sauna-api/issues/145) は、[認証用の2表](LOCAL_IDENTITY.md)を一括の更新・削除許可から外す。forward 適用用の設定、Atlas の再生、Swift 統合試験は同じ列を列挙し、表と列の既存権限を `PUBLIC` と `sauna_app` から取り消してから付与する。通常の Swift 試験の使い捨て DB では、この2表について削除だけを追加する。制限権限の VM では追加しない。

[チャレンジ](../db/tests/002_challenges.sql)と[認証情報](../db/tests/003_authentication.sql)の試験では、実際のアプリ用ロールで列ごとの許可・拒否と行ロックを確認する。更新が認められない列の値に対する制約は新規行を使って検査する。権限設定だけを変更し、既存の SQL 履歴とテーブル定義は変更しない。既存環境には別途明示的な適用が必要になる。

制限権限での社員再確認のプロセス試験は、VM の目印、接続先、アプリ用ロール、削除権限と監査の閲覧権限がないことを確認した上で、合成ユーザー1件と所属2件を投入する。認証情報やセッションは作らず、監査行と試験データは所有を確認した VM ごと破棄する。通常の試験では引き続き、認証済みのセッションから所属を失った施設だけが見えなくなることも検査する。

## 設備停止の記録

[#244](https://github.com/sauna-studio/sauna-api/issues/244) の移行は、停止の表に一意制約を1つ加え、登録と解除の記録の表を新しく作ります。既存の停止は変更しません。記録のない停止として一覧に現れ、解除もできます。

通常の接続には3つの表の参照を許します。書き込みは、停止の追加と解除時刻の更新、記録の追加に必要な列だけに限ります。記録時刻の指定と、記録の更新・削除はできません。移行、CI の再生、統合試験の3構成で同じ権限を設定し、[権限試験](../db/tests/022_inventory_block_records.sql)で許可した列を照合します。

既存 DB では、移行を適用した後に `local_migrations.py` の権限設定も実行します。権限を設定するまで、新しい表は通常の接続から使えず、停止の登録と解除は失敗します。

## 単価の変更履歴

[#250](https://github.com/sauna-studio/sauna-api/issues/250) の移行は、単価の変更履歴の表を加えるだけです。既存の商品と単価は変更しません。通常の接続には、履歴の参照と、時刻以外の列の追加だけを許します。[権限試験](../db/tests/023_product_price_changes.sql)で許可した列と制約を照合します。既存 DB では、移行の後に `local_migrations.py` の権限設定も実行します。

## 営業日と販売規則の変更履歴

[#254](https://github.com/sauna-studio/sauna-api/issues/254) の移行は、変更の見出し、規則の変更、日付ごとの変更を残す3つの表を加えるだけです。既存の営業日と規則は変更しません。

権限は変わります。これまで参照だけだった通常の接続に、規則の追加と枠・時刻の更新、営業日の追加・時刻の更新・削除を許します。履歴は参照と追加だけで、時刻は DB が決めます。[権限試験](../db/tests/024_product_schedule.sql)で、許可する操作と拒否する操作の両方を照合します。既存 DB では、移行の後に `local_migrations.py` の権限設定も実行します。

## 商品の設定の変更履歴

[#256](https://github.com/sauna-studio/sauna-api/issues/256) の移行は、商品名、利用条件、公開状態の変更履歴の表を加えるだけです。既存の商品と利用条件は変更しません。通常の接続には、履歴の参照と、時刻以外の列の追加だけを許します。商品と利用条件の表の権限は変わりません。[権限試験](../db/tests/025_product_settings_changes.sql)で許可した列と制約を照合します。既存 DB では、移行の後に `local_migrations.py` の権限設定も実行します。

## 初期段階の正本と手順（履歴）

`db/schema.sql`を正本とし、Atlas Communityで`db/migrations`のforward-only SQLと`atlas.sum`を生成する。生成後の過去SQLを編集せず、修正はschema更新と新しいmigrationで行う。既存開発DBやvolumeをresetしない。

```sh
.venv/bin/python -m pip install -r scripts/requirements.txt
# schema.sql編集後のみ、新migrationを生成
.venv/bin/python scripts/local_migrations.py generate --name describe_change
# trusted baseは既存migrationが入ったcommit。CI導入時はPR base SHAを指定する
.venv/bin/python scripts/local_migrations.py guard --base HEAD
# 返金の移行条件を確認し、対象の承認と書き込み停止後にローカル開発DBだけへ適用
.venv/bin/python scripts/local_migrations.py apply
.venv/bin/python scripts/local_migrations.py verify
```

Atlas Community1.3.0は公式versioned binaryと公開SHA256を照合し、ワークスペースの`.tools/atlas/atlas`へ配置した。シェルprofileやシステムPATHは変更していない。helperも実行前に同digestを検査する。別platformへの導入は公式binaryとchecksumを確認してhelperの固定値をレビューする。

- 配布: https://release.ariga.io/atlas/atlas-community-darwin-arm64-v1.3.0
- SHA256: `4e5ffdc10b2b4fd3a06074aba72848150907d5316cacad7b19bae6c6ae3db991`
- 公式導入・機能差: https://atlasgo.io/community-edition

## DB・秘密情報・保護範囲

承認済みadmin passwordをprivate一時HCL（directory0700/file0600）に読み込み、完了時に削除する。URL/secretをargv・environment・diagnosticsへ出さない。接続先は固定loopbackのみ。別のAPIキーや鍵は生成しない。

`sauna_local`は永続開発DB。`sauna_atlas_dev`と`sauna_atlas_replay`は専用scratch DBで、作成者ownerとDB commentを照合する。Atlas dev処理はdev DBを変更し、旧版のtestはreplayのpublic schemaをresetしていた。現行のtestは新規VMだけを使う。名前が一致しても所有marker不一致なら停止する。業務テストのsynthetic fixtureはreplay内でROLLBACKする。

migration ownerはadmin。初期は業務6tablesとchallenge状態tableにDMLを許可した。現在の認証情報とチャレンジの権限は上記の列ごとの設定に従う。appにschema USAGEを許可し、schema CREATE、TRUNCATE、table ownership、admin membership、revision table権限は与えない。施設ごとの認可はAPIの操作ごとに検証する。

## schemaの保証と未実装

施設、global user identity、施設membership、商品、予約、予約明細を定義。施設内entityは複合PK、明細参照はfacility_idを含む複合FKとし、越境参照を拒否する。金額は通貨とminor integer、予約明細は価格/商品名snapshotを保持する。数量・種別・status・有限の利用期間を制約で検証する。

認証済みsessionからのtenant context、RLS/API認可、Workspace社員確認、価格合計/通貨の業務整合、在庫hold・競合制御、決済状態遷移は未実装。商品と予約の通貨・価格一致は後続の見積もりtransactionで検証する。time_zoneのIANA実在検証も後続であり、現在は空白と長さの検査のみ。

## 検証とforward fix

- Atlas checksum/SQL replay、適用済DBとschema.sqlの`schema diff`で一致を確認する。Atlas自身のrevision tableだけ比較から除外する。
- Git trusted baseのSQL byte比較で過去改変/削除とbackdated新規fileを拒否する。atlas.sumの再生成だけではこの比較を迂回できない。
- pglast の PostgreSQL AST で DDL を解析し、CREATE TABLE/INDEX、ALTER TABLE ADD CONSTRAINT と上記の個別審査済み CHECK 置換を許可する。その他の操作は個別の方針レビューまで停止する。全てのロックやデータ移行の安全性までは保証しない。
- 実scratch DBへ余分columnを追加するとdrift検証が失敗し、columnが残ることを確認する。修復はtestが明示的に実施し、一致回復を確認する。
- 制約/越境/DDL権限のSQLテストは実app接続で業務21件とchallenge8件の拒否を検証する。

driftやmigration失敗時に自動down/resetは行わない。適用履歴とDB状態を確認し、backupと復旧方針を検討した上で新規forward fixを作成・review・再検証する。今回のhelperに本番操作やbackup自動化は含めない。

Atlas CEにProのmigrate lint/managed drift機能は含まれないため、利用したとは記録しない。上記はCEのschema diffと独立guard/testを組み合わせたローカル検証。GitHub workflowへの接続・リモートCIとrequired checkは未実施で、Issue8のCI受入およびIssue9全体は未完了である。

## 外部ライブラリ

Atlas CommunityはApache2.0。pglast は GPL3 以降の開発検証用 Python 依存として [requirements.txt](../scripts/requirements.txt) で固定し、API/Webの実行binaryへ組み込まない。PostgreSQL parserを使い、SQLを正規表現だけで判定しない。公式releaseをそのまま利用しており、forkは不要だった。

## 独立レビュー結果

独立Review Agentがfresh replay/reapply、schema一致、実drift拒否とcolumn残存、app接続の21拒否SQLを再実行し成功。guardのAST拒否ケースとPythonテストも再実行した。Security Review Agentはmain/replay両DBの6業務tableとrevision tableのadmin所有、appのDML許可/CREATE・TRUNCATE不可/revision閲覧不可/admin membershipなしをreadonly SQLで確認し、helperのtemp config・所有DB保護・secret非出力をレビューした。未解決blocking指摘なし。GitHub Codexレビュー・遠隔CIは今回未依頼であり、このローカルレビューで代替済みとは扱わない。


GitHub job containerではcheckoutされたworkspaceと実行userのownerが異なる。migration stepにだけ`GIT_CONFIG_COUNT/KEY_0/VALUE_0`で正確な`${{ github.workspace }}`の`safe.directory`を渡す。初回pushのbase選択、Python、trusted guardの子Gitへ同じcommand-scope設定を継承し、global設定や`*`許可は作らない。peer clusterへは`env -i`で引き継がない。これはjobの共有workspaceを明示する通常のGit保護設定であり、所有権検査全体を無効にする方式ではない。公式仕様: https://git-scm.com/docs/git-config#Documentation/git-config.txt-safedirectory

## スタッフの表示名と予定

[#32](https://github.com/sauna-studio/sauna-api/issues/32) の移行は、[ADR-0060](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0060-staff-shifts.md) に沿って3つの表を加えるだけです。既存の表は変えません。

| 表 | 通常の接続に許す操作 |
| --- | --- |
| `facility_staff_names` 表示名 | 参照、時刻と版以外の列の追加、名前・版・更新者・時刻の更新 |
| `staff_shifts` 勤務と休暇 | 参照、取消時刻以外の列の追加、期間・休暇の区分・取消時刻の更新 |
| `staff_shift_changes` 変更の記録 | 参照、記録時刻以外の列の追加 |

- 同じ施設では、同じ人の取り消していない予定が重なると、排他制約 `staff_shift_no_overlap` が拒否します。勤務は24時間、休暇は93日までです。
- 記録の1行は、その変更の後の状態を表します。変更前の状態は、1つ前の版の行です。要求 ID は登録の行だけに残します。
- 施設の行への外部キーは設けません。仮押さえが施設の行をロックしている間も、予定を書き込めるようにするためです。

表示名、予定、休暇の区分はスタッフの個人情報です。保持期間が決まるまで（[#36](https://github.com/sauna-studio/sauna-api/issues/36)）、本番のデータを入れないでください。[権限と制約の試験](../db/tests/026_staff_shifts.sql) は通常の接続で実行します。

## 予約ごとの会話

[#29](https://github.com/sauna-studio/sauna-api/issues/29) の移行は、[ADR-0061](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0061-booking-messages.md) に沿って2つの表を加えるだけです。既存の表は変えません。

| 表 | 通常の接続に許す操作 |
| --- | --- |
| `booking_conversations` 会話の要約 | 参照、施設と予約の ID の追加、番号・時刻・「返信不要」の印の更新 |
| `booking_messages` メッセージ | 参照と追加だけ |

- 予約への外部キーは会話の表にだけあります。予約の行のロックを待つのは、会話を作る最初のメッセージだけです。
- 本文は1〜1,000文字で、改行以外の制御文字を拒否します。文字の向きを変える記号と、見える文字のない本文は、アプリが拒否します。

本文は利用者とスタッフの個人情報です。保持期間が決まるまで（[#36](https://github.com/sauna-studio/sauna-api/issues/36)）、本番のデータを入れないでください。[権限と制約の試験](../db/tests/027_booking_messages.sql) は通常の接続で実行します。
