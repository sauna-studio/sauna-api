# 公開商品の空き状況検索

[API #19](https://github.com/sauna-studio/sauna-api/issues/19) と [ADR-0028](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0028-availability.md) に従い、[公開カタログ](LOCAL_PRODUCT_CATALOG.md) に掲載した商品のみを匿名で検索する。

```http
GET /facilities/{facilityID}/products/{productID}/availability?startsAt=2030-07-01T01:00:00Z&endsAt=2030-07-01T02:00:00Z&people=2
```

開始を含み、終了を含まない。両時刻は秒が00のUTC表記で、期間は正かつ366日以内。人数は1〜2147483647で省略時は1名。未知のパラメータ、重複、本文、不正な時刻は400、未公開・条件なし・他施設・存在しない商品は共通の404になる。検索結果は保存せず、成功・失敗ともに no-store を返す。

```json
{"remaining":3,"unit":"seats","status":"available","guaranteed":false}
```

- 共用サウナは期間全体で連続利用できる席数（seats）を返す。同じ席の複数の予約を一度だけ除外し、貸切中はその設備の全席を除外する。
- 貸切サウナとテントは利用可能な設備数（resources）を返す。共用の1席でも使用中なら当該設備を貸切から外す。人数は商品の定員で判定する。設備ごとに利用者を振り分ける処理は行わない。
- 過去の開始、営業設定の欠落、時間・泊数・枠の条件外、施設全体の閉鎖は closed で残数0。営業時間内は商品定員を超えると party_too_large、設備または希望人数分の席が足りないと sold_out、それ以外は available。残数は希望人数で切り詰めない。
- guaranteed は常に false。検索で在庫を確保しない。複数商品を順に検索した場合に、各結果を同時に利用できる保証もない。

## 在庫と営業判定

PostgreSQLの1文で施設と公開商品、営業設定、利用可能な設備と同じ設備を使う全商品の占有を照合する。営業判定は[料金計算](BOOKING_PRICING.md)と共通で、Asia/Tokyo の各日の営業時間、サウナの枠長、宿泊のチェックイン・アウトを設定から読む。実施設の営業時間・価格・枠長は初期投入しない。停止は施設単位と設備単位を区別し、解除済みのものは除外する。

占有は未解放の inventory_claims に基づく。[仮押さえ](INVENTORY_HOLDS.md)の親が held で予約リンクがなく、DBの判定時刻までに期限を迎えた割当は空きに戻す。親がない個別割当では inventory_hold_expirations の明示期限を使う。支払い待ちや確定後の割当はこの期限で空きに戻さない。期限情報のない割当は解放まで占有する。検索で排他制約や割当行を変更しない。予約明細の課金数量だけでは設備や席を特定できないため、未割当の明細を別途減算しない。[予約と割当の対応](PENDING_RESERVATIONS.md)と[期限切れの定期処理](INVENTORY_EXPIRY.md)を参照。停止の登録と解除は[設備停止と臨時閉鎖](LOCAL_INVENTORY.md#設備停止と臨時閉鎖)を参照。営業設定の管理は #30 の対象で、営業規則と営業時間は読み取り専用。仮押さえの期限は参照と追加だけを許可する。

## ローカル検証

[マイグレーション検証](LOCAL_MIGRATIONS.md) の準備後に、使い捨てPostgreSQL 18で実行する。公開APIのテストでは合成した施設・商品のみを使用する。

```sh
.venv/bin/python scripts/local_integration_db.py --filter AvailabilityHTTPTests
.venv/bin/python scripts/migration_ci.py --runtime apple --base "$(git rev-parse origin/main)"
```
