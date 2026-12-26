# 商品別の料金と営業日

[Issue 18](https://github.com/sauna-studio/sauna-api/issues/18) と [ADR-0027](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0027-booking-pricing-rules.md) の単一明細を `ProductCatalogService.quote(schedule:request:)` で計算する。パッケージ内のサーバー処理であり、公開商品DTO・HTTP契約は変更しない。

## 入力と参照先

- サーバーが `BookingSchedule` に施設ID、商品ID、種別に応じた利用規則、日付ごとの営業時間、見積もりの有効秒数を設定する。実施設の値は未設定で、[スタッフ用の操作](LOCAL_PRODUCT_CATALOG.md#営業日と販売規則の変更と履歴)で設定する。営業時間は日本時間で1日1区間とし、設定のない日は休業とする。
- `BookingRequest` は利用区間、人数、テントの張数だけを持つ。定員は予約の合計人数に適用する。サウナでは張数を0、テントでは正の整数とする。張数や在庫数を定員から推測しない。
- `PublishedPrice` は施設と商品の組で公開中かつ同じ種別の利用条件がある商品を検索する。施設のタイムゾーンは `Asia/Tokyo` に限定し、単価、通貨、定員、利用分数、泊数、発行時刻を同じSQLで取得する。別施設、下書き、条件未設定への代替参照は行わない。

## 明細の計算

| 商品 | 課金数量 | 条件 |
| --- | --- | --- |
| 貸切サウナ | 枠数 | 開店起点で開始・終了が枠の境界に一致する |
| 共用サウナ | 人数 × 枠数 | 貸切と同じ枠判定を使う |
| 日帰りテント | 張数 × 1日 | 1明細は1営業日内。翌日0時閉店の場合は0時終了まで含められる |
| 宿泊テント | 張数 × 泊数 | 日本時間の暦日差で数え、到着から出発まで営業日の連続を確認する |

利用は開始を含み終了を含まない。開始・終了とも分単位とし、端数の枠を丸めない。宿泊はチェックイン・アウト時刻を各日0時からの分で指定する。到着は営業時間内、出発は開店から閉店ちょうどまでとする。0時に出発する場合も出発日の営業設定が必要。利用分数と泊数の制限は独立に適用する。

金額はDBの通貨と最小単位の整数で扱う。数量と金額の乗算で `Int64` を超える場合は拒否する。有効期間は発行時刻を含み、期限と利用開始の早い方を含まない。価格や公開状態の変更は次回計算に反映する。単価は[スタッフ用の操作](LOCAL_PRODUCT_CATALOG.md#単価の変更と履歴)で変更する。

見積もりは在庫を確保しない。検索は #19、複数明細の検証と再計算は #20、設定の管理は #30 で扱う。予約明細への永続化時には課金数量と在庫数量を区別し、保存先の整数範囲を検証する。

## 検証

```sh
TZ=America/Los_Angeles swift test --force-resolved-versions --filter BookingPricingTests
.venv/bin/python scripts/local_integration_db.py --filter BookingPriceStoreTests
.venv/bin/python scripts/generate_queries.py --check
```

テスト値は合成データ。DBテストには専用の使い捨てPostgreSQL 18を使用し、同一商品IDを持つ2施設の価格、通貨、条件、公開状態、タイムゾーンを個別に検証する。
