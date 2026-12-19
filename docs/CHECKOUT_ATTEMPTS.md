# 支払い画面の作成と期限後の入金

[API #24](https://github.com/sauna-studio/sauna-api/issues/24) と [ADR-0033](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0033-checkout-attempts.md) のうち、テスト用ゲートウェイで検証する範囲を示す。

通常の実行バイナリでは決済を無効にしている。正しい認証情報を伴う開始要求に503を返し、試行を作成しない。実行時に模擬決済を有効化する設定はない。Stripeの認証情報は不要。実際の決済・返金や、本番・テスト環境への外部通信は行わない。

## 試行の開始

`POST /facilities/{facilityID}/checkout-sessions` は顧客セッション・Origin・CSRFを検査し、本文には `{"reservationID":"<UUID>"}` のみを受け付ける。テストでは200で予約ID、支払い画面のURLと仮押さえ期限を返す。価格や通貨はサーバーで保存した [支払い待ち予約](PENDING_RESERVATIONS.md) と仮押さえ時の見積もりを照合する。合計が0の予約では決済を作成しない。

同じ予約への再送では一意の試行と作成キーを再利用する。外部呼び出し前に試行をコミットし、応答が失われても予約を保護する。注文、金額、通貨、テスト環境、支払い画面のIDとURLの一致を検証する。注文に紐付く外部IDを記録した後、URLを返す前に本人と期限を再検証する。URLや生の応答をDBに保存しない。

## 再照合

注文と返金の通貨コード、再照会や返金の対象となる決済IDは保存済みの値とバイト単位で照合する。注文の通貨が一致しなければ新たな決済画面IDを記録せず、URLも返さない。返金結果の通貨や決済IDが一致しない場合は在庫を維持する。返金 ID があれば個別に取得し、なければ決済 ID で一覧を取得して返金キーを含む参照値で照合する。全額返金の成功を確認してから解放する。

`CheckoutCoordinator` は、指定した施設の予約1件を照合する。試行がある予約の決済状態は `checkout_attempts` を参照する。`reservation_holds.payment_status` は予約作成時に設定したままであり、これだけを根拠に本人取消・[定期解放](INVENTORY_EXPIRY.md)は行えない。

| 試行の状態 | 対応 |
| --- | --- |
| creating | 作成結果不明なら既存の注文を照会し、期限後に新しい支払い画面を作らない |
| open | 期限後は支払い画面の失効を要求する。失効要求が失敗しても状態を再取得する |
| payment_unresolved | 入金の情報はあるが成立時刻などが不明。古い未入金情報では解放しない |
| paid_on_time | 期限より前に決済成立。通知が期限後でも返金せず、署名検証済みの確定処理を待つ |
| refunding | 期限と同時または期限後に成立。永続化したキーで全額返金し、通信結果が不明なら先に照会する |
| refund_pending | 返金IDを使って結果を照会する |
| refund_failed | 確定した失敗。自動再送せず、在庫を保持してスタッフ対応を待つ |
| expired / refunded | 未入金での失効、または対象の決済に対する全額返金成功を確認し、予約・仮押さえを失効して全割当を解放 |

返金の再送は開始から23時間未満に限り、以後は照合のみを行う。支払い・返金処理の途中でDB接続を保持しない。結果の反映時には改めて対象をロックし、完了済みの状態を遅れて届いた応答で上書きしない。

## 施設ごとの巡回

[API #130](https://github.com/sauna-studio/sauna-api/issues/130) では、試験から信頼済みの施設1件と模擬ゲートウェイを渡し、`CheckoutReconciliationScheduler` を実行する。サーバーの通常起動時には登録しない。

1. `CheckoutReconciliationStore` は、通知の有無にかかわらず、支払い待ち予約のうち `creating`、`open`、`payment_unresolved`、`refunding`、`refund_pending` の試行を予約 ID の昇順に選ぶ。結果が確定した注文と、スタッフ対応が必要な返金失敗は対象外。
2. 予約 ID を最大33件取得し、接続を返してから先頭32件までを順に処理する。各予約の照合では改めてロックを取り、最新の状態を確認する。33件目があれば、次回は32件目の ID より後を読み直す。位置を別施設に転用することはできない。
3. 1件の処理が10秒に達したらキャンセルを要求する。通信側がキャンセルを受け付けて子タスクが終了するまで待つ。個別の失敗は件数だけ記録して次の予約に進む。入金時刻が不明な場合や返金保留は処理エラーに含めず、次の巡回で再照会する。巡回自体がキャンセルされた場合は後続の要求を開始しない。
4. 候補の読み取りに失敗した場合は前回の位置を維持する。末尾まで到達した場合と再起動後は先頭から再開する。空のページでも後続がある場合でも次の読み取りまで5秒待つ。ログには件数と固定文だけを残す。

## 検証と残作業

```sh
.venv/bin/python scripts/local_integration_db.py --filter 'CheckoutHTTPTests|CheckoutReconciliationSchedulerTests|CheckoutEventTests|SignedStripeDeliveryTests|StripeWebhookHTTPTests|InventoryExpiryTests|ReservationHTTPTests'
.venv/bin/python scripts/migration_ci.py --runtime apple --base "$(git rev-parse origin/main)"
```

実 Stripe の認証と通信、正確な決済成立時刻の取得、一覧での可視性、返金の実接続は #24 に残る。外部受付と予約確定は #25、運用環境での定期実行・監査・手動復旧は #26、支払い済み予約の通常取消は #27 で扱う。

## 決済試行がある予約の状態制約

[#154](https://github.com/sauna-studio/sauna-api/issues/154) で変更する `checkout_release_valid` は、決済試行を持つ予約の状態が `confirmed` になるときに `paid_on_time` を要求する。成立時刻と期限が同じ場合は対象外。予約と仮押さえの関連行でも `reservation_holds_confirmation_valid` が支払済みを要求する。通常アプリはこの関連行の支払状態を変更できない。

[制限権限の SQL 試験](../db/tests/012_checkout_attempts.sql)では、実際の CHECK を複製した一時テーブルで9状態を比較し、実テーブルでは通常アプリによる支払済みへの変更と未払いのままの確定を拒否することを確認する。[Swift 試験](../Tests/SaunaAPIServerTests/CheckoutConstraintTests.swift)では、使い捨て環境だけの権限で関連行を支払済みにし、実テーブルへの状態伝播、失敗時のロールバックと在庫5件の保持を確認する。

この検査は決済事業者の応答の真偽を判定しない。[ADR-0042](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0042-checkout-confirmation.md) の確定用ロール、署名済み通知と外部再照会の照合、監査と再送時の処理は後続の実装範囲。監査記録による変更制限や確定後の支払済み予約の表示も未実装である。

## Stripe の作成・取得・失効の模擬通信

[#139](https://github.com/sauna-studio/sauna-api/issues/139) では `StripeCheckoutGateway` にテスト用の `StripeTransport` だけを注入する。対象は [API 版](https://docs.stripe.com/api/versioning) `2026-12-16.endive` の [公開スキーマ](https://github.com/stripe/openapi/blob/6354f2762cfe3f9ed2546af8c476de6b35fb8234/openapi/spec3.sdk.json) のうち、サーバーが送るフォームと検証に必要な応答項目である。Webhook のイベントの受理版は別に管理する。

- [作成](https://docs.stripe.com/api/checkout/sessions/create)では保存済みの作成キーを [Idempotency-Key](https://docs.stripe.com/api/idempotent_requests) として渡す。`hosted_page` でカードに絞り、自動通貨変換を無効にし、予約合計を1明細で渡す。合計は正の整数で、フォームの単価上限は99,999,999,999,999。通貨ごとの決済上限、実際にカードが使えるかどうかは別途確認する。作成の再送で時刻に依存する値を足さない。開始を許可するのは仮押さえ期限の直前までで、決済画面の作成時の期限は Stripe の既定値を使う。
- 注文の参照値は、`sauna-checkout-v1`、施設・予約・作成キーの UUID、通貨、合計、期限の Unix 秒をこの順で縦線で区切り、SHA-256 の結果をパディングなしの Base64URL にした値。同一注文かを[再取得](https://docs.stripe.com/api/checkout/sessions/retrieve)時にも照合する。決済先の認証や署名検証を代替しない。戻り先は試験用の顧客予約一覧に固定し、画面の遷移で予約を確定しない。
- [明示失効](https://docs.stripe.com/api/checkout/sessions/expire)には作成とは別のキーを使う。失効要求に入金を示す応答が返る異例のケースでは、再照会が失敗しても証拠を失わないように、先に注文を再確認して照合待ちを保存する。失効要求の応答だけで在庫は戻さない。再取得で失効、未払い、URL なし、回復設定なしを確認する。作成時の30分の下限は早期失効後には適用しない。
- [決済画面](https://docs.stripe.com/api/checkout/sessions/object)の完了後も支払いが処理中の場合や入金の時刻が不明な場合、照合待ちで在庫を保持する。作成日時・通知の時刻から入金時刻を推定しない。

`swift test --force-resolved-versions --filter StripeCheckoutGatewayTests` で送信内容と応答境界を、`.venv/bin/python scripts/local_integration_db.py --filter StripeCheckoutIntegrationTests` で使い捨て PostgreSQL 18 の注文と在庫を確認する。試験用の応答は必要な項目に限定しており、実際の決済事業者との疎通や有効な API キーは必要ない。

## 作成結果を保存できなかった決済画面の検索

[#141](https://github.com/sauna-studio/sauna-api/issues/141) では、画面 ID が未登録の試行を巡回するときに [決済画面の一覧](https://docs.stripe.com/api/checkout/sessions/list) を模擬通信で検索する。DB の試行作成日時を秒単位で切り捨て、`created[gte]` に渡す。期限以降に作成された画面や未払い以外の状態も確認する。

1. 1ページ10件、262,144バイト、最大8ページに制限する。作成秒の降順を確認し、最後の ID を [次ページの起点](https://docs.stripe.com/api/pagination) にする。同じ ID の再登場、異なる画面での同じ注文参照値、未完の走査や通信失敗では結果を採用しない。他の注文の顧客情報、URL、カーソルや応答本文を保存・記録しない。
2. 読み取れたページで対象の注文参照値が一致し、テスト用画面が完了または入金を示したら、後続の照会より先に施設・予約ごとの[保護記録](LOCAL_MIGRATIONS.md)を確定する。重複や順序の異常で検索を打ち切る場合にも保護する。画面 ID がない間は `creating` を維持し、本人による再作成も拒否する。保存に失敗したときは照会を中断する。観測は入金の確定や時刻の根拠に使わない。
3. 走査を完了して、その範囲で参照値が1件だけ一致した場合に、その ID を個別に再取得する。作成秒と ID の一致を検査し、注文・金額・通貨を再照合する。保護記録のある注文では、再取得で未払いと返っても、確認した画面 ID を保存して `payment_unresolved` とする。失効要求を送らず、後で古い未払い応答が届いても在庫を保持する。署名済み通知の再送で決済 ID を補える。
4. 走査で一致がなくても、画面が存在しないとは判断しない。巡回では決済画面を作成せず、在庫を保持する。期限内の本人からの再試行で保護記録がなければ、保存済みの作成キーを使う。再取得中に試行が進んだ場合は、再ロックして別の画面への失効や入金後の解放を防ぐ。

`swift test --force-resolved-versions --filter StripeRecoveryTests` と上記の DB 試験で確認する。実際の一覧は走査中に変化し得る。時計のずれや件数超過で照合できない場合の運用と手動復旧は #24・#26 に残る。

## 通知の署名と時刻の照合

[API #121](https://github.com/sauna-studio/sauna-api/issues/121) の `SignedStripeDelivery` を [API #147](https://github.com/sauna-studio/sauna-api/issues/147) の `POST /webhooks/stripe/checkout` で使用する。通常起動では受信先が未設定のため 503 を返す。公開の起動設定や環境変数で署名鍵を指定する経路はない。隔離試験でのみ受信処理を組み込み、[Stripe の署名検証手順](https://docs.stripe.com/webhooks/signature) に従って合成通知を検証する。

- 署名を検証する操作だけを OpenAPI の型への変換とセッション認証の前に処理する。Cookie やブラウザの戻り先に権限は与えない。署名付き通知は顧客やスタッフの操作を代行できない。
- クエリと Content-Encoding を許可しない。本文は UTF-8 の `application/json` とし、任意の `charset=utf-8` を許可する。既知の本文長と各チャンクの合計に65,536バイトの上限を設ける。本文受信と DB 操作にはそれぞれ10秒の期限を設け、取り消し後の後片付けも待つ。

- 検証には本文の元のバイト列、単一の `Stripe-Signature` ヘッダー、対象の受信先の署名鍵、信頼する現在時刻（Unix秒）を渡す。内部の入力制限としてヘッダーは8,192バイト以内、時刻は先頭ゼロのない正の十進整数1件に限る。ヘッダー、鍵、本文をログに記録しない。
- 時刻の文字列、ピリオド、本文の順でHMAC-SHA256を求める。本文をJSONに変換する前に照合する。複数のv1がある場合は正しい長さで復号できた各署名と照合し、一致するものが1件以上必要になる。他の方式やデバッグ情報は署名の根拠にできない。
- 過去・未来とも300秒ちょうどまでを許容する。これは通知の署名時刻であり、入金時刻や仮押さえ期限の判定には使えない。再送のたびに新しい時刻と署名になり得る。同じ本文が複数回検証を通るため、署名だけで処理済みかどうかは決められない。

`swift test --force-resolved-versions --filter SignedStripeDeliveryTests` は公開テスト用のバイト列と合成本文を使う。運用の鍵は不要。

## 署名済み通知の再送と在庫の保護

[API #125](https://github.com/sauna-studio/sauna-api/issues/125) と [ADR-0036](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0036-checkout-event-receipts.md) に基づき、`CheckoutEventStore.record` は署名を検証した本文だけを読み取る。[イベントの種類](https://docs.stripe.com/api/events/types) と [決済画面の状態](https://docs.stripe.com/api/checkout/sessions/object) を組み合わせて判定する。

| テスト用イベント | 受け付ける状態 | 受領時の扱い |
| --- | --- | --- |
| `checkout.session.completed` | complete / paid または unpaid | paid の場合のみ入金の証拠を記録 |
| `checkout.session.async_payment_succeeded` | complete / paid | 入金の証拠を記録 |
| `checkout.session.async_payment_failed` | complete / unpaid | 受領だけを記録 |
| `checkout.session.expired` | expired / unpaid | 受領だけを記録 |

合成データは単一アカウントのテスト用スナップショット（`2026-12-16.endive`、最大65,536バイト）に限定する。重複キー、対象外のモード、別アカウント、決済 ID のない入金を拒否する。金額は元の JSON で十進数字だけの正の整数とし、通貨は小文字の ASCII 3字を検査して大文字に変換する。登録済み決済画面の ID から施設と予約を特定し、ロック取得後に注文と照合する。画面 ID 未登録時は処理済みにせず、作成結果が保存されてから再送できる。

`checkout_event_receipts` の主キーはイベント ID。施設、予約、決済画面を複合外部キーで決済試行に固定する。対象、種別、入金の有無、決済 ID が一致する再送では、署名や配信先の残数が変わっても `duplicate` を返す。アプリには受領時刻を除く列の追加と参照だけを許可する。通知本文、署名、氏名、メールアドレスは保存しない。

新しい入金の記録と受領は同じ DB 取引で行う。未照合の入金は `payment_unresolved` で在庫を保護し、未払い通知や古い失効照会でも維持する。同じ決済の成功を別のイベントが伝えても、判定済みの状態を戻さない。受領処理自体は決済先を呼び出さない。テストでは別途 `CheckoutCoordinator` に模擬応答を渡し、成立時刻に応じた判断を確認する。未入金で失効が完了した後の入金通知は競合として拒否し、再取得や自動確定は行わない。

使い捨て DB の試験では、並行した8件の再送、未払い完了から非同期入金への遷移、失効照会との競合、返金完了後の再送、別の決済試行との ID 衝突時のロールバックと再送を確認する。HTTP でも4つのサーバーに同じ通知を送り、記録が1件であることを確認する。コミット応答の喪失、実際の Stripe 配信や公開環境での受信は試験に含まない。

| HTTP | 応答の条件 |
|---|---|
| 204 | 新規受領か一致する再送の DB 取引が完了。本文なし。予約確定や返金を意味しない |
| 400 | 形式、署名、時刻、対象環境などの検証に失敗 |
| 413 | 通知本文のサイズ上限を超過 |
| 503 | 未設定、決済画面を保存中、対象の不一致、取引失敗、処理中断など。再送時にあらためて署名と記録を照合する |

応答には `Cache-Control: no-store` を設定する。処理中断時は応答できる場合に限り、他の失敗と同じ固定形式で返す。例外、通知本文、署名、決済情報を応答に含めない。

## 失効要求前の再確認

[API #131](https://github.com/sauna-studio/sauna-api/issues/131) では、照会先から「支払い可能」が返った時点でも、失効要求の前に施設、仮押さえ、予約、決済試行を再ロックする。照会中に入金の記録や状態の確定が済んでいれば送信しない。作成時の応答を失った決済画面は、この取引で ID を保存し、別の予約との重複がないことを確かめてから送信する。外部呼び出しには DB のロックを持ち越さない。

処理開始時と再ロック後の DB 時刻がともに期限以降の場合に限り、失効要求や未払い失効後の在庫解放に進む。送信前の確認と決済先での失効の間にも入金が成立し得るため、通常の送信失敗を含めて決済画面の状態を再取得する。キャンセルに気付いた後は追加の要求を開始しない。既に送信した要求の結果は次の照会で判断する。

## 返金の再照会と応答の順序

[API #122](https://github.com/sauna-studio/sauna-api/issues/122) では `CheckoutHTTPTests` を使い、返金の開始時刻から23時間の1秒前までは同じキーで再試行でき、23時間と同時および以後は照会だけになることを検証する。古い保留応答を、成功または失敗の確定後に返す場合も試験する。失敗時は在庫を保持し、成功時だけ全割当を解放する。対象は模擬ゲートウェイと使い捨てPostgreSQL 18で、実際の通知配信や決済は含まない。

[API #127](https://github.com/sauna-studio/sauna-api/issues/127) では、対象の決済に既存の返金がないと確認した場合に、別の取引で施設、仮押さえ、予約、決済試行を再びロックする。返金 ID のない `refunding` に限り、注文、所有者、決済画面、決済 ID、入金時刻、返金キー、返金開始時刻を照合する。照合の開始時と再ロック後の DB 時刻が両方とも返金開始以上かつ23時間未満のときだけ送信に進む。検索中に別の処理が結果を保存した場合や、検索の失敗・キャンセル時は送信しない。期限を過ぎても決済 ID による一覧の取得や返金 ID による個別の照会を続ける。

外部呼び出しは DB 取引を終了してから行う。二つの処理が送信前の確認をともに通過すると、同じ永続キーで要求が重なることがある。応答の反映時にも対象と状態を再確認する。試験では、最初の要求の応答を待つ間に二つ目を処理し、両方が保存済みの同じキーを使い、予約と在庫の解放は一度で済むことを確認する。

## 期限後の全額返金の模擬通信

[#142](https://github.com/sauna-studio/sauna-api/issues/142) では、試験で期限以降の決済成立時刻を与えて `refunding` を記録し、その後の [Stripe 返金 API](https://docs.stripe.com/api/refunds) への要求と応答を模擬する。通常起動では無効。決済画面から成立時刻を取得する機能や、利用者都合の取消は含まない。

1. 返金 ID があれば[個別取得](https://docs.stripe.com/api/refunds/retrieve)だけを行う。ID がなければ [一覧](https://docs.stripe.com/api/refunds/list)を決済 ID で絞り、1件かつ続きがない場合に返金 ID、照合用の参照値、請求 ID、金額・通貨を検査して個別に取得する。別の返金、複数、部分返金、検索失敗は新しい送信を許可しない。
2. 結果が空で続きを示す情報もない場合だけ、元の決済画面を再取得して注文と入金済みの決済 ID を検査する。次に [PaymentIntent](https://docs.stripe.com/api/payment_intents/retrieve) と展開した最新の [Charge](https://docs.stripe.com/api/charges/object) について、テスト環境、同じ決済、全額の入金・売上確定、返金額ゼロ、紛争なしを確認する。すべてを確認してから送信内容を準備し、上記の再ロックと23時間の期限確認を行う。
3. [作成](https://docs.stripe.com/api/refunds/create)には保存済みの決済 ID と注文全額を明示し、返金キーを `Idempotency-Key` に使う。`metadata[sauna_refund]` は `sauna-refund-v1`、注文参照値、返金キー、画面 ID、決済 ID を縦線で区切って SHA-256 で計算したパディングなしの Base64URL。参照値は照合用であり署名の代用にはならない。再送は同じキーと同じ本文を使う。
4. 返金自体に `livemode` がないため、作成・個別取得の応答は [Charge の展開](https://docs.stripe.com/api/expanding_objects)を要求する。未展開や ID 不一致、通信失敗、未知の状態では結果を確定しない。返金の `succeeded` と請求側の `refunded`、全額と同じ返金額がそろった場合だけ在庫を戻す。`pending` と `requires_action` は保留、`failed` と `canceled` は未返金の一致を確認してスタッフ対応待ちとする。

### 一度受け取った情報を次の照会に引き継ぐ

- 一覧・作成応答で対象の決済に属する返金 ID を検出した場合、または同じテスト決済の請求に返金額や返金済みの表示がある場合、[観測を別の取引で保存](LOCAL_MIGRATIONS.md)する。照合用の参照値が付かない手動返金や部分返金、一覧の後の通信断も対象になる。一度記録したら、後から未返金の応答が返っても送信に進まない。照合対象の既存返金の取得は続ける。
- 送信前の再ロックで観測の有無を確認し、`sauna-test-charge-v1|` に請求 ID を連結した UTF-8 の SHA-256 を保存する。待機後の時刻を再確認し、期限を超えたら送信しない。この照合値は確認した請求を表す。送信の成否は表さない。
- 既存返金を初めて特定できた場合も、結果の確定と同じ取引で請求を照合または記録する。以後は保留の再照会を含めて返金 ID と請求の両方の一致を要求する。導入前から保留中で比較する照合値がない場合は在庫を維持し、手動確認に委ねる。

`swift test --force-resolved-versions --filter StripeRefundTests` で応答の境界と送信内容を、`.venv/bin/python scripts/local_integration_db.py --filter CheckoutHTTPTests` で応答消失、再照会、先行する別処理、履歴と在庫の変化を確認する。実際の決済先での本人確認、キーの保持、反映の遅延、保留中の追加操作や失敗後の手動復旧は別途確認する。

## 返金の履歴と記録失敗時の扱い

[API #134](https://github.com/sauna-studio/sauna-api/issues/134) では、期限と同時かそれ以降の入金で全額返金が必要になったとき、`checkout_refund_history` に施設と予約、変更前後の状態、DB の記録時刻を保存する。ロックした決済試行から変更前の状態を読み、開始、保留、成功、失敗の各遷移を試行の更新と同じ取引で記録する。時刻は入金の成立時刻や順序の判断に使わない。導入前の経緯は補わない。

- 開始の保存に失敗した場合は返金要求を送らない。送信後に結果を保存できなければ、在庫を維持して次回の照合で決済 ID から一覧を取得するか、記録済みの返金 ID で個別に取得する。通信失敗だけで返金の失敗を確定しない。
- 同じ保留の再照会でも、ロックを取り直して対象と返金 ID を照合する。保留が続く場合や成功・失敗の確定後に届いた応答では追記しない。DB も同じ状態の重複と、同じ予約に成功と失敗の両方が残ることを拒否する。
- 全額返金の成功を確認した場合だけ、成功の記録と同じ取引で全割当を解放する。返金 ID の発行前に拒否が確定した場合も失敗を記録し、スタッフの対応まで在庫を保持する。

履歴に決済 ID、返金 ID、冪等キーや通知本文は複製しない。通常のアプリには[指定列への追加だけを許可する](LOCAL_MIGRATIONS.md)。直接 SQL を実行できる主体が架空の履歴を追加したり、履歴なしに試行を更新したりすることは防げない。操作主体、改ざん対策、閲覧と保持は [業務監査 #36](https://github.com/sauna-studio/sauna-api/issues/36) に残る。
