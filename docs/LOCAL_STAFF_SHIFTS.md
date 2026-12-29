# スタッフの勤務予定と休暇

[#32](https://github.com/sauna-studio/sauna-api/issues/32) と [ADR-0060](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0060-staff-shifts.md) に沿った、スタッフ用の機能です。内部のサービスは `InventoryService` にあり、[HTTP](#スタッフ用の-http) から使います。画面はまだありません。

| 操作 | 実行できる人 |
| --- | --- |
| `staffShifts` 期間に重なる予定の一覧 | owner、manager、staff |
| `registerStaffShift`、`changeStaffShift`、`cancelStaffShift` | owner、manager |
| `staffShiftChanges` 予定の変更の履歴 | owner、manager |
| `staffMembers` 所属する人の一覧、`setStaffName` 表示名の設定 | owner、manager |

## 見える範囲

staff には、同じ施設に今も所属する人の予定だけを返します。ほかの人の休暇は、区分を空にして返します。区分を除くのは SQL の中なので、サービスの呼び出し側に渡ることはありません。owner と manager には、所属が終わった人の予定も `isMember` を偽にして返します。変更の番号 `revision` と変更の履歴は owner と manager だけに返します。番号が増えると、ほかの人の休暇の区分が変わったことが分かるためです。

続きを読む位置は、最後の予定の開始時刻と ID の組です。読む途中でその予定が動いても、残りは抜けません。ただし、一覧全体を同じ時点でそろえるものではありません。

## 登録と変更

- 登録では要求 ID を1つ作り、送り直しでも同じものを使います。同じ人が同じ内容で送り直すと、その後に変更や取消があっても、その予定のいまの状態を返します。内容か登録者が違えば `conflict` です。終了が過ぎた期間の登録と、過ぎた終了への変更は `invalidInput` です。
- 変更と取消では、画面で見た `revision` を送ります。先に別の変更が入っていれば `conflict` です。
- 終わった予定は変更も取消もできません。始まった予定は、開始を変えられません。所属が終わった人の予定は、取消だけができます。いずれも `conflict` です。
- 人と種類（勤務か休暇か）は変えられません。取り消してから登録し直します。
- 同じ施設で同じ人の予定が重なる登録と変更は `conflict` です。別の施設の予定とは照合しません。

同じ人の予定を書き込む取引は、施設と人の組の助言ロックで1つずつ進みます。待った後と書き込んだ後に、操作する人の権限を新しい文で確かめます。施設の行はロックしないため、仮押さえを待たせず、仮押さえにも待たされません。

## 表示名

`StaffName` は前後の空白を除き、1〜40文字に限ります。改行、制御文字、文字の向きを変える記号、見えない文字を拒否します。漢字の字形を選ぶ異体字セレクターは、文字の直後にあるときだけ認めます。本名である必要はありません。以前の名前は残しません。

## スタッフ用の HTTP

パスの先頭は `/staff/facilities/{facilityID}` です。スタッフ用の Origin とセッションが必要で、書き込みには `X-Sauna-CSRF` も必要です。項目の定義は[契約](../Sources/SaunaAPIContract/openapi.yaml)にあります。

| 操作 | 実行できる人 | 送るもの |
| --- | --- | --- |
| `GET /shifts` | owner、manager、staff | `startsAt` と `endsAt`（62日まで） |
| `POST /shifts` | owner、manager | 予定の内容と `Idempotency-Key` |
| `PUT /shifts/{shiftID}` | owner、manager | 新しい期間、休暇の区分、`expectedRevision` |
| `POST /shifts/{shiftID}/cancel` | owner、manager | `expectedRevision` |
| `GET /shifts/{shiftID}/changes` | owner、manager | なし |
| `GET /members` | owner、manager | なし |
| `PUT /members/{personID}/name` | owner、manager | 表示名と `expectedRevision`（未登録なら0） |

- `/shifts` の続きは、応答の `next` にある `after` と `afterStartsAt` を両方送って読みます。片方だけなら400です。`/members` の `next` は `after`、`/changes` の `next` は `before` として送ります。
- 権限がない場合、別施設の場合、存在しない場合は、同じ404を返します。
- 重なり、古い版、変更できない予定は、どれも409です。理由は区別しないため、一覧を読み直して確かめます。過ぎた終了への変更は400です。
- `leaveCategory` は休暇で必須、勤務では拒否します。`null` は省略とみなさず、400にします。
- 登録の応答を失ったら、同じ `Idempotency-Key` と内容で送り直せます。変更と取消の応答を失ったら、送り直さずに `/changes` で確かめます。`/shifts` には、取り消した予定と期間の外の予定が出ないため、一覧にないことは取消の証明になりません。表示名は `/members` で確かめます。

## 検証

```sh
python3 scripts/local_integration_db.py --filter 'StaffShiftTests|StaffShiftHTTPTests'
```

使い捨ての PostgreSQL 18 で、2施設の役割と見える範囲、同時の登録、待機中の権限の失効、施設の行がロックされている間の書き込み、送り直し、所属が終わった人の予定を確かめます。
