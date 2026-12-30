# ローカル施設HTTPの認証・施設境界

Issue [#59](https://github.com/sauna-studio/sauna-api/issues/59) は親 [#9](https://github.com/sauna-studio/sauna-api/issues/9) のローカルHTTP slice。Atlasの本番受入やWorkspace社員確認が完了したという意味ではない。設計はsauna-docs ADR0021。

## 契約と利用範囲

`SAUNA_LOCAL_AUTH=1` のloopback APIでのみDB接続を有効にする。既定serverはDBを持たず固定503。`Origin: http://localhost:5174` とstaff profile session cookieを要求する。customer originは403、customer sessionをstaff cookie名へ移してもorigin照合で401。ログインだけではmembershipを作成せず、APIからmembership/roleを付与する経路はない。DB fixtureだけを用いるローカル開発境界であり、Workspace所属確認・実社員のprovisioning・本番管理者APIの代用ではない。

- `GET /staff/facilities/{facilityID}/products?limit=100`：現在のowner/manager/staffに最大100件のID/name投影。認可済み空施設は200と空配列。
- `GET /staff/facilities/{facilityID}/products/{productID}`：同じ閲覧roleで施設と商品の複合IDを照合。
- 名称の変更は[商品の設定の変更](LOCAL_PRODUCT_CATALOG.md#商品名利用条件公開状態の変更と履歴)で行う。照合も記録もしない`PATCH`は廃止した。

施設IDは対象選択であり権限の証拠ではない。各SQLはactive membership/role/facilityを同時検査し、session hash/user/exact origin/DB時刻の有効期限/失効/credential ownerと失効も同statementで再照合する。セッションからだけVerifiedSubjectを生成し、外部入力userIDから生成しない。期限やroleをstore構築時の値へ固定しない。

未認証は401、施設・商品が欠落または閲覧/更新不可の場合は同一の固定404。構文・入力不正は400、固定Origin違反は403、DB利用不可は503。エラーにSQL、driver、cookie、tokenを含めず、成功・失敗ともno-store。名前はtrim後1〜200 Unicode scalar、NUL不可。販売区分/時間/定員/在庫/価格/予約の公開カタログは別Issue16以降。

## 並行処理の意味

SessionStoreのpackage限定callbackが10秒deadlineの中でpool leaseとtransactionを所有し、session照合と施設操作を実行し、cancel検査後にCOMMITする。autocommit UPDATEは切断後にrow lockが解放されると遅延commitし得るため、この経路には使わない。timeout/cancellationはこのleaseだけをcloseし、その完了を待ってpoolへ返す。共有poolを止めない。

READ COMMITTED statement snapshotが境界。失効が次のstatement開始前にcommitされれば拒否する。進行中statementと別transactionのsession/membership失効を大域的に直列化していない。特にUPDATEが商品row lockを待つ間に失効・期限到達した場合、既に評価した認可predicateをcommit直前に再検査する保証はない。COMMIT前に10秒deadlineを超えたblocked操作はleaseを破棄し、lock解放後の遅延commitを許さない。COMMITと同時のcancelや応答喪失は通常の結果不明の境界を持ち、503があらゆる場合の未変更を保証するわけではない。本番業務で強い直列化が必要なら、別Issueでlock順序/再検査を設計する。

## 検証とデータ保護

`FacilityHTTPTests`は二施設の同一商品ID、別施設だけの商品、空施設、owner/manager/staff、非member、降格/失効、customer origin/session、CSRF、入力制約、固定404、no-storeを実HTTP/PostgreSQLで検証する。内部issuerを使うsynthetic session fixtureであり、このtest単体を暗号署名ログインの証明としない。既存AuthenticationStore/PasskeyManagement testsが署名/UVログインを検証する。

直接構築したsession-bound storeへの後続失効で、list/detail/updateすべての同statement guardを検証する。10秒blocked updateのtimeout、遅延commitなし、pool再利用も検証する。fixtureは生成した正確なUUIDだけを依存順にsuccess/error cleanupし、DB/schema/volumeのresetを行わない。

実行結果はLOCAL_VALIDATION.mdへ記録する。新しい秘密鍵・外部API keyは不要。実Workspace所属確認、実Safari/iOS、BFFやnative clientの施設UI、production設定は未検証。

## 所属する施設と設備

[#248](https://github.com/sauna-studio/sauna-api/issues/248) の一覧は、管理画面で施設と設備を選ぶために使います。どちらもスタッフ用の Origin とセッションが必要です。1〜100件ずつ返し、続きがあれば `next` を次の `after` に渡します。

- `GET /staff/facilities`: 本人の有効な所属を、施設名と役割付きで返します。所属がなければ空の一覧を返します。セッションが失効していれば401です。
- `GET /staff/facilities/{facilityID}/inventory-resources`: 施設の設備を、無効なものも含めて返します。所属していない施設は404です。

役割は画面で操作を案内するための情報です。更新できるかどうかは、各操作がその時点の所属で判定します。所属は DB の設定だけを見ており、Workspace の在籍は確認していません。

## 設備停止と影響する予約

[#246](https://github.com/sauna-studio/sauna-api/issues/246) の操作です。パスの先頭は `/staff/facilities/{facilityID}/inventory-blocks` で、スタッフ用の Origin とセッションが必要です。業務上の規則は[在庫の説明](LOCAL_INVENTORY.md#設備停止と臨時閉鎖)、項目の定義は[契約](../Sources/SaunaAPIContract/openapi.yaml)にあります。

| 操作 | 実行できる人 | 追加で必要なもの |
| --- | --- | --- |
| 一覧 `GET` | owner、manager、staff | `startsAt` と `endsAt` |
| 登録 `POST` | owner、manager | CSRF と `Idempotency-Key` |
| 解除 `POST /{blockID}/release` | owner、manager | CSRF。本文は受け付けません |
| 影響する予約 `GET /{blockID}/affected-bookings` | owner、manager、staff | なし |

- 登録では `scope` に `resource` か `facility` を指定します。`resource` なら `resourceID` が必須で、`facility` では指定できません。設備の指定漏れで施設全体が止まるのを防ぎます。
- 応答を失ったら、同じ `Idempotency-Key` と同じ内容で送り直します。条件が違えば409を返し、何も変更しません。
- 権限がない場合、別施設の場合、存在しない場合は、同じ404を返します。
- 応答の時刻は UTC で、マイクロ秒6桁です。DB に直接書かれた1〜9999年の範囲外の時刻は、範囲の端の時刻で示します。登録者と解除者は返しません。
- 影響する予約には、本人の取消を受理した予約が確定のまま含まれることがあります。この一覧だけで連絡や返金をしないでください。

- 一覧と解除では `Idempotency-Key` を受け付けず、400を返します。解除は同じ停止に送り直しても最初の解除を返すため、キーは不要です。

検索の計測結果は[検証記録](LOCAL_VALIDATION.md#影響する予約の検索時間)にあります。

## 施設都合の取消

[#258](https://github.com/sauna-studio/sauna-api/issues/258) の操作です。[ADR-0059](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0059-facility-cancellation.md) に沿って、利用開始前の支払い済みの予約を施設から取り消します。パスの先頭は `/staff/facilities/{facilityID}/reservation-cancellations` で、3つとも `POST` です。スタッフ用の Origin、セッション、`X-Sauna-CSRF` が必要です。予約 ID は URL ではなく本文で送ります。

| パス | できる人 | 内容 |
| --- | --- | --- |
| `/preview` | owner、manager、staff | 予約の状態と支払額を返します。何も変更しません |
| （なし） | owner、manager | 理由と、画面で確認した通貨と返金額を受け取り、取消を受理します。`Idempotency-Key` に UUID v4 を1つ送ります |
| `/receipt` | owner、manager、staff | 申請 ID から、施設都合の受理を照会します |

- 返金額は常に支払額の全額です。担当者は金額を選べません。送った金額が支払額と違えば409を返し、何も変更しません。
- 自分の予約、利用開始後の予約、個別対応が必要な予約は、受理せず409を返します。先に `/preview` の `state` で確かめてください。
- 受理は返金の完了ではありません。送金と在庫の解放は、利用者の取消と同じ処理が後から行います。
- `uncoveredAllocations` が0でなければ、登録された停止を合わせても利用期間の全体が覆われない割当があります。返金の後に、その時間が再び売り出されます。先に[停止を登録](#設備停止と影響する予約)してください。
- 応答が届かなかったときは、同じ申請 ID で `/receipt` を照会します。404と409は、前の申請が失敗したことの証明ではありません。同じ人が同じ内容と申請 ID で送り直せば、利用開始や返金の後でも元の受理を返します。ただし、その人が owner か manager でなくなっていれば404です。照会は staff でもできます。
- 所属がない場合と役割が足りない場合は404を返します。存在しない予約と別施設の予約は、確認と照会では404、取消では409です。

### 返金の状況

`GET /staff/facilities/{facilityID}/reservation-cancellations` は、受理した取消と返金の状況を新しい順に返します。owner、manager、staff が使え、CSRF は不要です。

- `attention=true` で、人の確認が必要なものだけに絞ります。理由の意味は[関数の説明](LOCAL_MIGRATIONS.md#取消した予約の返金の状況)にあります。
- 続きは、`next` の2つの値を `after` と `afterAcceptedAt` に渡して読みます。片方だけの指定は400です。
- `refundStatus` が `succeeded` でも、`attention` があれば完了とは案内しないでください。
- `problems` は、分かっている問題のすべてです。`attention` はその中で最も急ぐ理由で、対応を記録しても残ります。
- `resolution` は、担当者が残した最後の記録です。`covered` は、いまの問題がすべてその記録に含まれるかを表します。偽なら、記録の後に別の問題が見つかっています。
- `paidAt` は入金の時刻です。金額と合わせて決済サービスで支払いを探せますが、同じ金額の別の支払いがあり得ます。
- 利用者、判断した人、申請 ID、決済と返金の識別子は返しません。

### 手作業で対応した返金を記録する

`POST /staff/facilities/{facilityID}/reservation-cancellations/resolution` で、owner と manager が結果を記録します。`X-Sauna-CSRF` が必要で、`Idempotency-Key` は使いません。

| `outcome` | 意味 |
| --- | --- |
| `refunded_in_stripe` | Stripe で返金した、または返金が済んでいることを確認した |
| `refunded_otherwise` | 銀行振込など、別の方法で返金する、または返金した |
| `not_needed` | 返金は不要だった |
| `reopened` | 前の記録を取り消す |

- 一覧で見た `revision` を `expectedRevision` に、`problems` をそのまま送ります。どちらかが変わっていれば409で、何も記録しません。一覧を読み直してください。
- `problems` が空のときは、`reopened` と、自動の返金が成功した後の `refunded_otherwise` だけを記録できます。
- 別の方法で返金するときは、先に `refunded_otherwise` を記録し、成功を確かめてから返金します。記録するまでは、自動の返金が動くことがあります。
- 応答が届かなかったときも、一覧を読み直して確かめます。同じ番号では二度記録されません。
- 記録は担当者の申告です。返金の送信、停止の解除、予約枠の解放は行いません。枠を空けるには、[別の操作](#予約枠を空ける)が必要です。
- 記録がある間は、自動の返金を新しく始めません。すでに送信した返金は後から届くことがあります。記録を取り消すと、自動の返金が再び始まることがあります。

### 予約枠を空ける

`POST /staff/facilities/{facilityID}/reservation-cancellations/seat-release` で、owner と manager が、手作業で対応した取消の枠を空けると決めます。`X-Sauna-CSRF` が必要で、`Idempotency-Key` は使いません。

- 一覧で見た `revision` を `expectedRevision` に送ります。`seats` が `held` で、`resolution.covered` が真か、返金が不要または成功済みで問題がない取消だけを受け付けます。それ以外は409です。後者は、自動の解放が進まなかったまれな場合のためのものです。
- 応答は決定を記録したことを示します。枠は、[解放の定期実行](LOCAL_DEVELOPMENT.md#取消した予約の枠を解放する)が数秒後に空けます。設定していなければ `releasing` のまま残ります。
- 決定は取り消せません。空いた時間は、停止や休業を登録していなければ、すぐに予約できるようになります。
- 決定の後は、対応の記録を取り消しても自動の返金は始まりません。

予約の内容は、利用者の取消と同じ[施設別の専用接続](LOCAL_MIGRATIONS.md#施設都合の取消の受理)だけで読み書きします。通常接続で所属と役割を確かめ、その接続を返してから、専用接続の関数が同じ条件を再検査します。その施設の専用接続がなければ、所属を確かめた後に503を返します。実行ファイルは、[使い捨て DB での設定](LOCAL_DEVELOPMENT.md#取消の受付を試す)がなければ専用接続を渡さないため、どの操作も503になります。

専用接続を使う試験は `python3 scripts/local_integration_db.py --cancellation-worker` で行います。返金の送信は含みません。
