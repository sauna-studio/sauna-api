# 予約ごとの会話

[#29](https://github.com/sauna-studio/sauna-api/issues/29) と [ADR-0061](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0061-booking-messages.md) に沿った、利用者と施設のスタッフの会話です。内部のサービスは `BookingMessageService` で、[HTTP](#http) から使います。画面はまだありません。

| 操作 | 実行できる人 |
| --- | --- |
| `messages` 会話を読む、`send` 送る | 予約した本人（利用者用のセッション） |
| `conversations` 会話の一覧、`staffMessages` 会話を読む | 施設の owner、manager、staff |
| `reply` 返信する、`dismiss` 返信不要にする | 施設の owner、manager、staff |

利用者用とスタッフ用のどちらのセッションかで、送る側が決まります。スタッフが自分の予約を持つ場合も同じです。仮押さえのない旧下書きには会話がありません。

## 見える範囲

利用者には、送信者を「本人か施設か」だけで返します。施設の側には、返信した人の ID と表示名を返し、利用者の ID、金額、決済の情報は返しません。どちらも SQL の中で除きます。

予約の状態には、次の2つの注意があります。

- `confirmed` には、取消を受理して処理が終わっていない予約も含みます。来店の案内の根拠にしないでください。
- 決済を始めた予約は、期限を過ぎても `pendingPayment` のままです。期限の前に入金されていることがあるためです。

## 送信

- 要求 ID を1つ作り、送り直しでも同じものを使います。同じ人が同じ本文で送り直すと、保存済みの番号を返します。違う本文や別の人なら `conflict` です。
- 利用者は、同じ施設へ1時間に30件まで送れます。超えると `BookingMessageLimitReached` です。送り直しは数えません。
- `reply` には、画面で見た最後の番号 `seen` を渡します。書いている間に届いたメッセージは、返信待ちのまま残ります。
- `dismiss` は `seen` までを返信不要にします。小さい番号に戻すことはありません。

利用者の送信は、施設と利用者の組の助言ロックと、会話の行のロックで1つずつ進みます。施設からの返信は、会話の行だけをロックします。待った後と書き込んだ後に、権限を新しい文で確かめます。

## 読み取り

`latest` と `before` は番号の大きい順、`after` は小さい順に返します。新しく届いた分は `after` に最後の番号を渡して読みます。

一覧は最後のメッセージが新しい順です。続きの位置 `StaffConversationCursor` はマイクロ秒の整数で持ちます。`Date` では端数を失うことがあるためです。読む途中でメッセージが届いた会話は先頭へ移ります。

本文は個人情報です。ログに書かず、画面では文字のまま示し、URL もリンクにしません。

## HTTP

項目の定義は[契約](../Sources/SaunaAPIContract/openapi.yaml)にあります。書き込みには `X-Sauna-CSRF` が必要です。

| 操作 | 実行できる人 | 送るもの |
| --- | --- | --- |
| `GET /facilities/{facilityID}/reservations/{reservationID}/messages` | 予約した本人 | `before` か `after`、`limit`（50まで） |
| `POST` 同じパス | 予約した本人 | `text` と `Idempotency-Key` |
| `GET /staff/facilities/{facilityID}/conversations` | owner、manager、staff | `waiting`、`limit`、続きの `after` と `afterMessageAt` |
| `GET /staff/facilities/{facilityID}/reservations/{reservationID}/messages` | owner、manager、staff | `before` か `after`、`limit` |
| `POST` 同じパス | owner、manager、staff | `text`、画面で見た `seenNumber`、`Idempotency-Key` |
| `POST` 同じパスに `/dismiss` | owner、manager、staff | `seenNumber` |

- 送信の応答は、保存したメッセージの番号だけです。応答を失ったら、同じキーと本文で送り直してください。
- `409` は、同じキーを別の本文か別の人が使った場合です。
- `429` は、利用者の1時間の上限か、API 全体の短い時間の上限です。どちらも時間を空けて送り直します。
- `dismiss` は番号を戻さないため、同じ内容で送り直しても安全です。
