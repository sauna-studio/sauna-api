# 支払い画面の作成と期限後の入金

[API #24](https://github.com/sauna-studio/sauna-api/issues/24) と [ADR-0033](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0033-checkout-attempts.md) のうち、テスト用ゲートウェイで検証する範囲を示す。

通常の実行バイナリでは決済を無効にしている。正しい認証情報を伴う開始要求に503を返し、試行を作成しない。実行時に模擬決済を有効化する設定はない。Stripeの認証情報は不要。実際の決済・返金や、本番・テスト環境への外部通信は行わない。

## 試行の開始

`POST /facilities/{facilityID}/checkout-sessions` は顧客セッション・Origin・CSRFを検査し、本文には `{"reservationID":"<UUID>"}` のみを受け付ける。テストでは200で予約ID、支払い画面のURLと仮押さえ期限を返す。価格や通貨はサーバーで保存した [支払い待ち予約](PENDING_RESERVATIONS.md) と仮押さえ時の見積もりを照合する。合計が0の予約では決済を作成しない。

同じ予約への再送では一意の試行と作成キーを再利用する。外部呼び出し前に試行をコミットし、応答が失われても予約を保護する。注文、金額、通貨、テスト環境、支払い画面のIDとURLの一致を検証する。注文に紐付く外部IDを記録した後、URLを返す前に本人と期限を再検証する。URLや生の応答をDBに保存しない。

## 再照合

注文と返金の通貨コード、再照会や返金の対象となる決済IDは保存済みの値とバイト単位で照合する。注文の通貨が一致しなければ新たな決済画面IDを記録せず、URLも返さない。返金結果の通貨や決済IDが一致しない場合は在庫を維持する。同じ返金キーまたは記録済みの返金IDで再照会し、全額返金の成功を確認してから解放する。

`CheckoutCoordinator` は外部接続を持たず、試験から対象施設と予約を明示して実行する。試行がある予約の決済状態は `checkout_attempts` を参照する。`reservation_holds.payment_status` は予約作成時に設定したままであり、これだけを根拠に本人取消・[定期解放](INVENTORY_EXPIRY.md)は行えない。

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

## 検証と残作業

```sh
.venv/bin/python scripts/local_integration_db.py --filter 'CheckoutHTTPTests|InventoryExpiryTests|ReservationHTTPTests'
.venv/bin/python scripts/migration_ci.py --runtime apple --base "$(git rev-parse origin/main)"
```

実Stripeのクライアント、正確な決済成立時刻と注文・返金の照合手段は #24 に残る。署名検証と確定は #25、定期照合と監査は #26、支払い済み予約の通常取消は #27 で扱う。現在のDB制約は決済試行のある予約の確定を許可しない。署名済み決済の検証と専用権限を追加するときに変更する。
