# 商品カタログと利用条件

[Issue16](https://github.com/sauna-studio/sauna-api/issues/16)の対象は、貸切/共用サウナと日帰り/宿泊テントの販売区分・公開一覧/詳細・設定された利用条件。予約枠、実在庫、施設の営業・閉鎖、価格見積もり、決済は含まない。fixtureにある定員・時間・泊数はテスト用で、実施設の運用方針や既定値ではない。

## 正本と整合性

既存`products.published`だけを商品の公開状態の正本とする。`product_offerings`は施設/商品に一対一で、kind・定員・最小/最大利用分数・最小/最大泊数を保持する。既存商品の条件を推測してbackfillせず、新tableは空から始める。publishedがtrueでも条件未設定の商品は公開しない。

productsの(facility_id,id,kind)にunique constraintを追加し、offeringの同じ三要素から複合FKで参照する。kindを単にコピーすると宿泊条件と商品区分がずれるため、offeringがある商品のkind変更はDBが拒否する。kindの変更と商品の作成はAPIに含めない。単価は[別の操作](#単価の変更と履歴)で変更する。

定員と利用分数は正のPostgreSQL integer、最大利用分数は最小以上。宿泊テントの泊数は正で最大が最小以上、他三種類は両方0。最大2147483647はDB表現の技術的上限であり、施設の販売上限ではない。定員は在庫台数・同時販売可能数ではない。利用分数と泊数は独立した設定範囲で、泊数×24時間、check-in/out、DSTや営業枠の判定を実装したとは扱わない。

## HTTP

OpenAPIが正本。公開projectionは施設/商品ID、名前、区分、published、定員・利用分数・泊数だけを返す。価格/通貨は将来の見積もり契約まで含めず、bigint金額をJavaScript numberに暗黙変換しない。

- `GET /facilities/{facilityID}/products?kind=private_sauna&limit=100`
- `GET /facilities/{facilityID}/products/{productID}`

公開readは認証不要で、各SQLにpublished=trueと条件tableのjoinを固定する。draft、条件未設定、別施設にしかない商品、欠落した商品のdetailは同じ固定404。対象施設に公開可能な商品がない場合、施設の存在に関わらず一覧は200と空配列。施設名/所属/セッション情報を公開しない。施設自体のactive/休業/閉鎖フラグは現在のschemaに存在せず、このAPIが施設の営業可否を保証することはない。

公開queryはkind/limitだけを許可し、publication/published/userID等の未知key、重複/escaped重複key、空値、範囲外limitを拒否する。公開bodyは空に限定し、cookieやOriginを権限根拠にしない。一覧・詳細と[空き状況検索](AVAILABILITY.md)は認証middlewareの明示的なpublic分岐を通り、staff/auth routeの条件を緩めない。success/errorともno-store、cookieを発行しない。rate limitはローカルprocess内であり、本番の分散制御ではない。

- `GET /staff/facilities/{facilityID}/offerings?publication=draft&kind=day_tent&limit=100`
- `GET /staff/facilities/{facilityID}/products/{productID}/offering`

staff readは現在のowner/manager/staffだけにdraft/published filterを提供する。変更は[商品の設定の変更](#商品名利用条件公開状態の変更と履歴)で行う。照合も記録もしない`PUT`は廃止した。

## 商品名・利用条件・公開状態の変更と履歴

[#256](https://github.com/sauna-studio/sauna-api/issues/256) の操作です。設計は [ADR-0058](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0058-product-settings-changes.md) にあります。パスの先頭は `/staff/facilities/{facilityID}/products/{productID}` です。

| 操作 | 実行できる人 | 結果 |
| --- | --- | --- |
| `GET /settings` | owner、manager、staff | 種別、版番号、商品名、公開状態、利用条件、現在の単価、単価と営業設定の版番号 |
| `POST /settings-changes` | owner、manager（CSRF が必要） | 変更後の設定 |
| `GET /settings-changes` | owner、manager、staff | 変更の履歴。新しい順に1〜100件 |

- 変更では、読み取った版番号を `expectedRevision` に入れます。現在の番号と違えば409を返し、何も変更しません。
- `name`、`conditions`、`published` のうち一つ以上を指定します。指定した項目はまとめて反映し、指定しない項目は変えません。
- 公開するとき（`published` が `true`）は、見ていた単価と、単価・営業設定の版番号を `expectedSale` に入れます。どれかが変わっていれば409を返します。公開しない要求には `expectedSale` を付けられません。
- `conditions` は、定員、利用時間の最小・最大、泊数の最小・最大をすべて指定します。商品の種別は変更できません。
- 利用条件が未設定の商品は公開できません。公開の印だけが付いた商品に条件を設定するときは、`published` も指定します。
- 商品名は、前後の空白を除き、NFC にそろえて保存します。Unicode スカラー値で200までとし、改行、制御文字、双方向制御文字、見える文字のない名前を拒否します。規則に合わない既存の名前も `GET /settings` では返すため、読み取って直せます。
- 内容がすべて現在と同じなら、同じ版番号を返し、履歴には残しません。応答を失ったら、設定を読み直して確かめます。
- `matchesHistory` と `followsPrevious` の意味は[単価](#単価の変更と履歴)と同じです。
- 変更者は DB に残りますが、応答には含めません。

変更は、既存の仮押さえ、予約、決済を変えません。非公開にすると、見積もりの作成と照会、空き状況の検索、新しい仮押さえができなくなります。期限内の仮押さえは、予約と決済に進めます。予約の商品名は、予約を作成した時点の名前です。

貸切サウナの定員は、割り当てた設備の席数と照合しません。席数を超えないことは施設が確認します。

## 単価の変更と履歴

[#250](https://github.com/sauna-studio/sauna-api/issues/250) の操作です。設計は [ADR-0056](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0056-product-price-changes.md) にあります。パスの先頭は `/staff/facilities/{facilityID}/products/{productID}` です。

| 操作 | 実行できる人 | 結果 |
| --- | --- | --- |
| `GET /price` | owner、manager、staff | 現在の単価、通貨、版番号 |
| `PUT /price` | owner、manager（CSRF が必要） | 変更後の単価と版番号 |
| `GET /price-changes` | owner、manager、staff | 変更の履歴。新しい順に1〜100件 |

- 変更では、読み取った単価と版番号を `expectedUnitPriceMinor` と `expectedRevision` に入れます。どちらかが現在の値と違えば409を返し、何も変更しません。
- 金額は最小通貨単位の十進文字列で、上限は1,000,000,000です。通貨は変更できません。
- 応答を失ったら、単価を読み直して確かめます。変更が済んでいれば、同じ要求は409になります。
- 新しい単価は、変更後に価格を読んだ見積もりから使います。その商品を含む古い見積もりは仮押さえに使えません。変更前の仮押さえ、予約、決済の価格は変わりません。
- `matchesHistory` が `false` なら、最新の履歴の後に記録のない変更があります。履歴の `followsPrevious` が `false` なら、一つ前の履歴との間に記録のない変更があります。履歴がないことや、両方が `true` であることは、記録のない変更がなかった証明にはなりません。
- 変更者は DB に残りますが、応答には含めません。

0円の商品だけの予約は決済を始められず、確定できません。決済先が受け付けない少額の合計の扱いは [#251](https://github.com/sauna-studio/sauna-api/issues/251) で検討します。

## 営業日と販売規則の変更と履歴

[#254](https://github.com/sauna-studio/sauna-api/issues/254) の操作です。設計は [ADR-0057](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0057-product-schedule-changes.md) にあります。パスの先頭は `/staff/facilities/{facilityID}/products/{productID}` です。

| 操作 | 実行できる人 | 結果 |
| --- | --- | --- |
| `GET /schedule?from&through` | owner、manager、staff | 商品の種別、版番号、今日の日付、規則、期間内の営業日。期間は両端を含め366日以内 |
| `POST /schedule-changes` | owner、manager（CSRF が必要） | 変更後の版番号と、残っている割当の件数 |
| `GET /schedule-changes` | owner、manager、staff | 変更の履歴。新しい順に1〜10件 |

- 変更では、読み取った版番号を `expectedRevision` に入れます。現在の番号と違えば409を返し、何も変更しません。
- `rule` と `days` のどちらか、または両方を指定します。両方を指定すると、まとめて反映します。
- `days` は1〜366日です。各日付に `status` を付けます。`open` には `opensMinute` と `closesMinute` が必要で、`closed` には付けられません。時刻は日本時間の0時からの分で、閉店は翌日0時を表す1440までです。
- 指定しない日付は変わりません。`GET /schedule` に出ない日付は休業です。過去の日付は変更できません。
- `rule` は、貸切・共用サウナでは `slotMinutes`、宿泊テントでは `checkInMinute` と `checkOutMinute` です。日帰りテントでは `{}` を指定します。規則がない商品に営業日を設定するときは、同じ要求で規則も指定します。利用条件が未設定の商品には、規則を設定できません。
- 内容がすべて現在と同じなら、同じ版番号を返し、履歴には残しません。`remainingAllocations` も返しません。
- 応答を失ったら、設定を読み直して確かめます。変更が済んでいれば、同じ要求は409になります。
- 変更者は DB に残りますが、応答には含めません。

変更は、既存の仮押さえ、予約、決済を変えません。`remainingAllocations` は、変更した日付に重なり、利用が終わっていない割当の件数です。一つの仮押さえは1件と数えます。規則を変えた場合は、今後のすべての割当を数えます。変更後の設定に合わなくなった予約の数ではありません。スタッフの個別割当が同時に作られた場合は、含まれないことがあります。

利用条件の時間に合わない枠や、営業時間外のチェックインも設定できます。その組み合わせは予約できません。

## ローカル検証

既存DBのschemaが古いままSwift PG testを実行しない。`scripts/local_integration_db.py`で新しい使い捨てVM/loopback55433へ正本schemaを適用し、既存の承認済みlocal app password fileだけを同じlocal DB用途で再利用する。helperが既存55432や既存DB/volumeを変更しないことを確認する。新しい秘密値は不要。

```sh
.venv/bin/python scripts/local_integration_db.py --filter 'ProductCatalogHTTPTests|ProductConditionsTests|ProductSettingsHTTPTests'
.venv/bin/python scripts/local_integration_db.py
migration_base=$(git rev-parse refs/remotes/origin/main)
.venv/bin/python scripts/migration_ci.py --runtime apple --base "$migration_base"
```

migrationは公式Atlas1.3.0で新しいpeer-only VMから生成した。過去SQLは不変。独立migration replayでは新migration、二度目のapply、schema一致、drift保持、kind/FK/条件拒否を確認する。Swift fixtureは生成した正確なUUIDだけをcleanupし、無関係な行を削除しない。実行結果はLOCAL_VALIDATION.md/PRに記録する。Workspace所属確認、本番公開、Web/nativeのカタログUIは未検証。
