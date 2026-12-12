# 複数商品の仮押さえ

[API #21](https://github.com/sauna-studio/sauna-api/issues/21) と [ADR-0030](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0030-atomic-inventory-holds.md) に従い、[カートの見積もり](CART_QUOTES.md) の全明細に対する在庫を一つのトランザクションで確保する。

## 期限と件数

運営者が指定した見積もりの有効時間は10分、仮押さえは確保から15分。どちらも最初の利用開始を上限とし、終了時刻は有効期間に含まない。仮押さえ成立後に見積もりが切れても、確保した期限は変わらない。サーバーのローカル設定はそれぞれ `SAUNA_CART_QUOTE_LIFETIME_SECONDS` と `SAUNA_INVENTORY_HOLD_LIFETIME_SECONDS`。未指定なら600秒・900秒を使用し、1〜86400の整数以外の設定値では該当操作を503にする。

同じ顧客が同一施設で持てる有効な仮押さえは、支払い待ちを含め1件。利用日が異なっても、変更するには前の確保を解放する必要がある。別施設や別の利用者にはこの制約を広げない。

## HTTP

顧客本人のセッションとOrigin、CSRF、リクエストごとに作った1つのUUID形式の `Idempotency-Key` を使う。同じ操作の再送では同じキーを指定する。

```http
POST /facilities/{facilityID}/inventory-holds
Content-Type: application/json

{"quoteID":"bbbbbbbb-0000-4000-8000-000000000001"}
```

成功時には施設、見積もり、仮押さえの各IDと作成・失効時刻を返す。価格、人数、割当先、期限を本文に指定できない。別施設・別人の見積もりは404。同じキー・見積もりの再送は期限内なら同じ結果を返す。別のキーでの二重確保、キーの別見積もりへの流用、期限後の再送、在庫不足は409。期限の延長や再確保にはならない。

## 競合と解放

1. 顧客と施設を照合して施設行をロックし、READ COMMITTED の次の文で既存要求を照合する。初回は対象商品と設備をそれぞれID順でロックする。
2. 期限切れの未決済の仮押さえを解放し、見積もりを再検証する。施設内の各商品の候補を取得し、全利用時間を通じて同じ席または設備を割り当てる。候補の少ない明細から試し、組み合わせが成立するまで割当を見直す。
3. 一意制約とGiSTの排他制約を使い、親、物理割当、見積明細との対応、期限を一括登録する。ロック後の時計でセッション、見積もり、仮押さえを検査し、失敗すれば全件を取り消す。管理者の単体解放操作から仮押さえに属する席や設備だけを外すことはできない。

1件に割り当てる席と設備は合計256まで。1明細の候補行が8192を超える場合や探索の計算量の上限に達した場合は処理を中止し、503を返す。施設内の処理は直列になる。[支払い待ち予約の作成と決済前の取消](PENDING_RESERVATIONS.md)を参照。[定期的な解放](INVENTORY_EXPIRY.md) は施設を指定した場合に起動する。支払い待ちの在庫は期限だけで再販しない。

## 検証

```sh
.venv/bin/python scripts/local_integration_db.py --filter 'InventoryHoldHTTPTests|HoldAllocationTests'
.venv/bin/python scripts/migration_ci.py --runtime apple --base "$(git rev-parse origin/main)"
```

実際のPostgreSQL 18で2つのHTTP要求のロック待ちを確認し、貸切と共用、共用同士、同一リクエスト、同一人物の異なる見積もりを競合させる。期限切れ、支払い待ち、施設・本人境界、全明細の取り消しも合成データで検証する。
