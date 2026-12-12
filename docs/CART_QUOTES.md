# 複数商品のカートと見積もり

[API #20](https://github.com/sauna-studio/sauna-api/issues/20) と [ADR-0029](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0029-customer-cart-quotes.md) の顧客向け機能。カートは選択した全明細をまとめて送る。選択を変更した場合は見積もりを発行し直す。買い物途中の保存、在庫の仮押さえ、予約作成、決済は含まない。

## 利用条件

- [ローカルのPasskey認証](LOCAL_IDENTITY.md)を有効にしたAPIで、発行時だけサーバーの `SAUNA_CART_QUOTE_LIFETIME_SECONDS` を使用する。秒数は1〜86400の整数。未設定・不正なら発行は503とし、既存の見積もりの有効期間は変更しない。テスト用の価格、営業時間、期限を実運用の既定値にしない。
- 施設・人数・通貨を全明細で揃える。日帰りは日本時間の同じ日、宿泊は到着日から出発日までを含める。同じ商品を時間の重なる明細に分割しない。サウナのテント張数は0、テント商品は1以上。同じ施設内の公開商品と営業設定、空き状況を照合する。
- 顧客の有効なセッションと厳密なOriginが必要。全Passkey紛失時の回復は [#13](https://github.com/sauna-studio/sauna-api/issues/13) で継続し、スタッフ代理や代替ログインを追加しない。

## 契約

`POST /facilities/{facilityID}/cart-quotes` はCSRF検証を行い、人数と1〜16件の明細だけを受け取る。明細の開始・終了は[空き検索](AVAILABILITY.md)と同じUTC分境界の半開区間。明細内も含め申告金額・余分なキー・重複キーを拒否する。下記は合成例である。

```json
{
  "people": 3,
  "items": [
    {"productID":"bbbbbbbb-0000-4000-8000-000000000001","startsAt":"2100-01-01T06:00:00Z","endsAt":"2100-01-03T01:00:00Z","tents":2},
    {"productID":"bbbbbbbb-0000-4000-8000-000000000002","startsAt":"2100-01-02T00:00:00Z","endsAt":"2100-01-02T02:00:00Z","tents":0}
  ]
}
```

`GET /facilities/{facilityID}/cart-quotes/{quoteID}` は本人の有効な見積もりだけを再検証する。別施設、別人、失効、売り止め、再計算との不一致は共通の404。現在の単価や課金数量が変われば、合計が同じでも再発行を求める。再照会で期限は延びない。

両操作とも金額は通貨と最小単位の整数で扱い、HTTPでは金額と課金数量を十進文字列で返す。サーバーで[各商品の課金単位](BOOKING_PRICING.md)を求め、積・合計の桁あふれを拒否する。保存する単価は見積発行時の値。DB期限は発行時刻を含み、設定期限と最初の利用開始時刻のうち早い方を含まない。応答は no-store とし、在庫を確保しないため guaranteed は常に false。

## 整合性と検証

全明細に同じREPEATABLE READスナップショットとDBの判定時刻を使う。通常アプリには見積もりと明細のSELECT・INSERTだけを許可し、発行と最終認可を一つのトランザクションで実行する。待機中に期限が過ぎる場合に備えて、セッションと認証情報をロックした後にDBの時計で有効期限を再検査する。実運用前に期限切れデータの保存期間と削除方法を決める。

各商品の残数は個別に判定する。異なる商品が共有設備を必要とする場合の一括確保と再検証は [#21](https://github.com/sauna-studio/sauna-api/issues/21) で扱う。

```sh
swift build --force-resolved-versions
swift test --force-resolved-versions
.venv/bin/python scripts/local_integration_db.py --filter 'CartQuoteHTTPTests|CartQuoteTests'
.venv/bin/python scripts/migration_ci.py --runtime apple --base "$(git rev-parse origin/main)"
```
