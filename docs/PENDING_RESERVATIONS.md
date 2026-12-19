# 支払い待ち予約の作成と決済前の取消

[API #22](https://github.com/sauna-studio/sauna-api/issues/22) と [ADR-0031](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0031-pending-reservations.md) に基づく。[仮押さえ](INVENTORY_HOLDS.md) の有効期間中、本人の顧客セッションとCSRFを必要とする。

## 作成と再送

`POST /facilities/{facilityID}/reservations` に `{"holdID":"<UUID>"}` を送る。200で予約ID、施設ID、仮押さえID、状態 `pending_payment`、決済状態 `not_started`、元の仮押さえ期限、通貨、最小単位の整数合計（十進文字列）を返す。新しい仮押さえや決済は作らない。別人・別施設の仮押さえは404。期限切れ、取消済み、決済開始後、割当不足は409となる。

施設、仮押さえ、既存予約の順にロックする。仮押さえ時に再検証した価格と数量を使い、見積もりの期限が切れたり商品が値上がりしたりしても有効な仮押さえの条件を維持する。商品名は予約作成時に保存する。見積もりの全明細に対応する未解放の割当を検証する。個数は貸切1、共用は人数、テントは張数。課金数量は別に検証し、既存の予約明細の整数型に正確に収まる場合のみ保存する。

予約、[作成時の取消規定](CANCELLATION_PRICING.md#予約に適用する規定)、明細、見積もり内での明細位置、仮押さえの状態を同じ取引で保存する。最後にセッションと認証情報のロックを取った後のDB時刻で期限を検査する。再送は同じ仮押さえIDに紐付く未決済の有効な予約を返し、規定や期限を変更しない。

## 取消と決済の境界

`POST /facilities/{facilityID}/inventory-holds/{holdID}/cancel` は本文不要。本人の仮押さえ、または決済未開始と確認できる支払い待ち予約に限り、全在庫を一括解放して204を返す。取消の再送は同じ結果になり、後から取得した別の仮押さえに影響しない。決済状態が不明な支払い待ちや決済開始後の取消は409とする。

通常のアプリは予約と仮押さえの紐付け時に決済状態を指定できない。[決済試行](CHECKOUT_ATTEMPTS.md) が作られた予約は、予約作成時の初期状態にかかわらず本人取消と作成再送を拒否する。決済確定は専用の接続と模擬照会で検証し、実際の Stripe には接続しない。

## 検証

```sh
.venv/bin/python scripts/local_integration_db.py --filter 'ReservationHTTPTests|InventoryHoldHTTPTests|CartQuoteHTTPTests'
.venv/bin/python scripts/migration_ci.py --runtime apple --base "$(git rev-parse origin/main)"
```

隔離したPostgreSQL 18で同時再送・同時取消・作成と取消の競合、割当欠落、ロック待ち中の失効、決済開始後の在庫保護、施設・本人の境界を検証する。

## 決済開始前の予約を読み直す

[API #115](https://github.com/sauna-studio/sauna-api/issues/115) では、本人の顧客セッションと顧客用の Origin を使い、指定施設にある本人の予約だけを取得する。両方の GET で `scope=before_checkout` の指定が必要。レスポンスは `Cache-Control: no-store` で、利用者や決済事業者の識別情報を含めない。

- 一覧は `GET /facilities/{facilityID}/reservations?scope=before_checkout&limit=10`。作成日時、予約 ID の降順で返す。件数は既定10、1〜20件。次のページがある場合は `nextBefore` を次の要求の `before` に指定する。同じ作成日時の予約も ID で区別する。所有者や施設の違うカーソル、決済が始まったカーソルなど、表示対象外の ID は404になる。この場合は先頭から読み直す。
- 詳細は `GET /facilities/{facilityID}/reservations/{reservationID}?scope=before_checkout`。対象外の予約は404。予約と明細を返す。商品名、期間、並び順、課金数量、単価は作成時の値を使い、単価と数量から明細合計を計算する。金額はすべて最小単位の十進文字列。保存時の行数・並び順や合計に矛盾がある場合、部分的な明細を返さない。

表示範囲は決済試行が一度もない、本人の仮押さえに対応する予約に限る。決済状態は `not_started`。予約状態は `pending_payment`、`cancelled`、`expired`。仮押さえ期限に達した支払い待ちは在庫解放処理の前でも `expired` と表示する。読み取りで在庫や予約は更新しない。状態は取得した時点の情報なので、取消や決済開始時には本人と最新状態を再検証する。決済後の予約、返金・変更可能操作の表示は [#28](https://github.com/sauna-studio/sauna-api/issues/28) に残す。

対象試験は新規の使い捨て PostgreSQL 18 に対し `python3 scripts/local_integration_db.py --filter 'ReservationReadHTTPTests|CheckoutHTTPTests'` で実行する。
