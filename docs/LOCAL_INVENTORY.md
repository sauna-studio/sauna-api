# ローカル在庫・物理リソース基盤

Issue #17 / sauna-docs ADR0024。商品条件のparty capacityと物理在庫は別である。`inventory_resources`を施設内の実体とし、複数商品を同じresourceへ対応付ける。実施設の設備数・定員は未設定であり、テスト値は合成fixtureのみ。

## 保証と境界

- `inventory_product_resources`は施設・商品kind・resource kindを複合FK/CHECKで固定する。private/shared saunaはsauna実体、day/overnight tentはtent実体に対応する。
- 有効claimは有限の半開区間 `[starts_at,ends_at)` を使用する。shared saunaは0起点の単一seat `[i,i+1)`、private saunaとテントは全seatを表す非有界rangeを占有する。隣接時刻は競合しない。
- PostgreSQLのGiST exclusionが施設UUID・resource UUID・時間・seatの重複を拒否する。貸切商品と共用商品でも同じ実体なら競合する。resource capacityはcatalog capacityから推測しない。
- capacity/typeは複合FKにより参照中の変更を拒否する。解放済み履歴も参照を保持するため、過去claimがあるresourceのcapacity変更には将来の明示的な移行設計が必要となる。
- resourceは既定でdisabled。typed `InventoryService`はstaff RPの有効session・CSRF・施設owner/managerを変更時に検査する。staffは参照のみ。割り当てでは施設、resourceの順に行をlockした後、新しいSQL statementでsession・credential・membership・enabledと停止期間を再検査する。
- disabledへの変更は既存claimを取り消さない。解放はdisabledでも可能。serviceに解放済みclaimを復活させるAPIはなく、再解放も拒否する。直接DB更新全般を不変にするledger triggerは設けていない。

Swiftの時間入力はPostgreSQL 18 timestamp範囲と、利用中のPostgresNIOが符号付き64bitのmicrosecondへ変換する方式に合わせて検証する。非有限・範囲外・microsecond量子化後に空になる区間はDBへ送らない。

操作は既存の10秒上限のsession transactionで実行し、commit前のcancel確認により待機中deadlineの書き込みをrollbackする。COMMITと同時のキャンセルや応答喪失は通常の結果不明問題として残る。認可がCOMMITと直列化する保証ではない。

HTTP/UI、公開空き状況、利用者予約、hold期限、複数商品holdの原子性、予約確定、料金、運営上の枠設定は今回の範囲外。Workspace所属確認の完了も意味しない。

## 設備停止と臨時閉鎖

[ADR-0055](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0055-inventory-block-management.md) に沿って、`InventoryService` と[スタッフ用の HTTP](LOCAL_FACILITY_HTTP.md#設備停止と影響する予約)で停止を扱います。[管理画面](https://github.com/sauna-studio/sauna-admin-web/blob/main/docs/LOCAL_DEVELOPMENT.md#equipment-stops)からも停止を登録・解除できます。

| 操作 | 実行できる人 | 結果 |
| --- | --- | --- |
| `registerBlock` | owner、manager | 設備1件または施設全体の停止を登録します。期間は分単位です。終了が過去の場合と、開始が2000年より前の場合は拒否します。 |
| `releaseBlock` | owner、manager | 停止を解除します。解除済みなら最初の解除を返します。 |
| `blocks` | staff も可 | 指定した期間に重なる停止を、解除済みも含めて開始順に返します。 |
| `blockedBookings` | staff も可 | 停止期間に重なり、利用が終わっていない未解放の割当を、仮押さえごとに返します。 |

- 登録と解除は仮押さえの作成と同じ施設の行をロックします。`allocate` も同じ順でロックし、停止と重なる割当を拒否します。
- `requestID` は登録ごとに1つ使い、再送でも変えません。同じ条件なら元の登録を返し、条件や登録者が違えば `conflict` を返します。
- 登録と解除の記録は、通常の接続からは追加と参照しかできません。記録済みの解除時刻は、外部キーがあるため変更できません。記録を伴わない停止は `registration`、記録を伴わない解除は `release.userID` が `nil` になります。
- 一覧は1〜100件ずつ返します。続きがあれば `next` を次の `after` に渡します。
- 停止を登録しても、予約や仮押さえは変わりません。本人の取消が受理された予約も、在庫の解放が終わるまでは確定のまま表示されます。`blockedBookings` の結果だけで連絡や返金をしないでください。

停止期間に重なる `allocate` は、権限がない場合と同じ `notAvailable` を返します。`allocate` には HTTP がないため、区別していません。

既存 DB で使うには、[移行と列単位の権限](LOCAL_MIGRATIONS.md#設備停止の記録)の適用が必要です。今回は使い捨て DB だけで確認しています。

## PostgreSQL拡張の前提

`db/postgresql-prerequisites.json`は`btree_gist` version `1.8`、schema `extensions`、owner `postgres`だけを認める閉じたmanifestである。Atlas Communityのpublic schema管理と拡張の管理を分ける。固定bootstrap SQLと独立metadata/権限検査を両方の使い捨てDB harnessで実行し、qualified operator class `extensions.gist_uuid_ops`を使用する。

Atlas CEが拡張lifecycleを管理・修復するとは扱わない。実環境のインストール・更新・Cloud SQL対応は別途検証し、追跡Issue [#64](https://github.com/sauna-studio/sauna-api/issues/64)が解消するまではこの境界を維持する。今回、既存DBへの拡張導入や課金リソース作成は行わない。

名称CHECKの`BETWEEN`と外側のANDをAtlas CEが異なる表現として再検出するため、正本は生成SQLと等価な括弧付き比較の形を保持する。検出・削除条件は追跡Issue [#66](https://github.com/sauna-studio/sauna-api/issues/66)に記録し、schema diffを抑制したりmigration履歴を編集したりしない。

## 検証

通常のSwift PG検証は`python scripts/local_integration_db.py --filter Inventory`で新しいApple containerの使い捨てDBへ行う。既存55432/live replayへschema適用・reset・新fixture投入を行わない。migration検証は`python scripts/migration_ci.py --runtime apple --base <trusted-full-SHA>`を使用する。

実行結果は`docs/LOCAL_VALIDATION.md`に記録する。直接SQLの否定検証は`db/tests/006_inventory.sql`と`db/tests/022_inventory_block_records.sql`、Swiftの境界・service・競合検証は`InventoryIntervalTests`、`InventoryStoreTests`、`InventoryBlockTests`、`InventoryBlockHTTPTests`に配置する。
