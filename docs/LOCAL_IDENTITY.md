# ローカル施設アクセス・Passkey認証

## 実装範囲と境界

`SaunaAPIIdentity`にPasskey登録、署名・User Verification検証、DB challengeとsession管理を実装している。`VerifiedSubject`は外部moduleから生成・JSON decodeできず、認証サービスだけが検証済み利用者を生成する。この文書はローカル認証とcredential管理を対象とする。施設、予約、決済の対応状況は [README](../README.md) を参照する。

`FacilityStore`はproduct一覧・詳細・名称更新ごとに、要求facility_id、subject user_id、有効membership、許可roleを同じSQLで再検査する。staffは閲覧、manager/ownerは更新できる。権限不足と不存在は同じ固定エラーになる。施設/roleをcontextへキャッシュせず、失効や降格は反映後の次のREAD COMMITTED statementで拒否する。実行中statementと失効処理の厳密な直列化は保証しない。raw SQL app roleは全施設行のDML権限を持つため、任意userIDをtrusted subjectへ変換してはならない。

## 登録・ログイン

RPは`localhost`、originはcustomer=`http://localhost:5173` / staff=`http://localhost:5174`に固定する。Webはlocalhostで開き、APIの接続先だけをloopback `127.0.0.1:8080`にする。production RP/originは未対応である。

HTTP は Origin をこの2値とバイト単位で照合する。選んだプロファイルから Cookie 名を決め、同じ RP ID と origin の組をチャレンジの発行・消費、WebAuthn のオプション生成、登録と署名の検証に使う。RP ID を共有する2つのサイトでも、もう一方の origin での応答は拒否する。スタッフ用サイトでの署名は、社員の所属や施設権限を証明しない。

[#137](https://github.com/sauna-studio/sauna-api/issues/137) の内部検証では、合成 RP `sauna.test`、顧客用 `https://book.sauna.test`、スタッフ用 `https://staff.sauna.test` を使用する。候補の構文は小文字 ASCII のホストとポートを省いた HTTPS に限定し、2つの origin は互いに異なり、ホストが RP ID と同じかそのサブドメインであることを求める。要求の origin をサブドメインの前方・後方一致で許可しない。

これは [WebAuthn の RP ID 要件](https://www.w3.org/TR/webauthn-3/#rp-id) と [origin の検査](https://www.w3.org/TR/webauthn-3/#sctn-validating-origin) のうち、構文と値の対応を検証する範囲である。公開サフィックスの判定、ドメインの所有確認、実端末での登録は含まない。候補を環境変数や HTTP から指定する手段はなく、アカウント登録、セッション発行、鍵管理の対象も広げない。実環境への適用条件は [#10](https://github.com/sauna-studio/sauna-api/issues/10) に残る。

- 登録optionsはdiscoverable credentialとUVを必須とし、ES256/P-256、attestation noneのみを受け付ける。
- userIDと32-byte userHandleをserverで生成し、登録intentへ対応付ける。登録は新規accountのみを作り、sessionを発行しない。既存accountへのcredential追加は、後述する再認証付き管理経路だけで受け付ける。
- 登録ではcanonical id/rawId、attested credential ID、COSE key、RP hash、UP/UV、backup flags、clientData type/challenge/originを検査する。assertionは保存済み公開鍵による署名、userHandle、counter、backup eligibilityを検査する。
- crossOrigin=trueや型不正・null、topOriginの存在、重複JSON property、対応外extension、CBOR trailing bytesを拒否する。CBORはlibraryへ渡す前にbyte数・深さ・container種類を制限する。
- 認証ではcredential rowをlockし、counter更新とsession発行を同じtransactionで行う。sessionを作るには登録後に署名付きUV assertionが必要である。

clientDataの未知propertyは[WebAuthn Level 3 CollectedClientData](https://www.w3.org/TR/webauthn-3/#dictdef-collectedclientdata)に従って許容する。既知security fieldは厳格に検査し、署名検証には未知propertyも含む元のclientDataJSON byte列を使用する。再serializationや未知propertyの除去は行わない。

外部libraryは最新ユーザー指示に従い、[上流WebAuthn PR128](https://github.com/brokenhandsio/swift-webauthn/pull/128/)のマージcommitを直接固定し、SQL packagesを採用する。直接のCBOR利用もbrokenhandsio/swift-cborのproduct `CBOR`、安定tag0.3.0へ統一する。入力全体を消費するdecoderへmaximumDepth16と重複map key拒否を明示し、既存の狭いframing制限も維持する。旧SwiftCBOR/上流PR120由来forkの検証は履歴として保持し、新グラフの検証に流用しない。PostgresNIOのclosed-channel query promise修正は[専用fork PR1](https://github.com/sauna-studio/postgres-nio/pull/1)で検証・merge済みで、[上流DRAFT PR698](https://github.com/vapor/postgres-nio/pull/698)へ最小差分を提出している。上流での採用済み修正とは表現しない。最終的な依存revisionの根拠はPackage.swift / Package.resolvedとADRに記録する。[以前の隔離評価](WEBAUTHN_EVALUATION.md)はその時点の履歴であり、最終依存による検証の代替にしない。

## Passkey の保存とアプリの DB 権限

[#184](https://github.com/sauna-studio/sauna-api/issues/184) では初回登録と再認証後の追加について、P-256 公開鍵の種類・アルゴリズム・曲線・2座標だけを受け付ける境界を検査する。[WebAuthn の公開鍵形式](https://www.w3.org/TR/webauthn-3/#sctn-attested-credential-data) と [COSE の EC2](https://www.rfc-editor.org/rfc/rfc9053.html#section-7.1.1) に従い、秘密鍵用の項目 `d`（ラベル `-4`）が混ざった場合は保存しない。拒否試験では仮想認証器の公開鍵にゼロ埋めの合成項目を追加し、秘密鍵は取り出さない。拒否時もチャレンジを再利用できない。

本人が `GET /auth/passkeys` で確認できるのは未失効の認証情報の ID、作成時刻、利用歴があれば最終利用時刻、現在のセッションで利用したかの区分である。公開鍵本体や利用者ハンドルを返さない。

[#145](https://github.com/sauna-studio/sauna-api/issues/145) では、[認証 SQL](../db/queries/auth.sql) が使用する列に合わせて、ローカルのアプリ用ロール `sauna_app` に参照・追加・更新を許可する。秘密鍵はサーバーに渡さない。署名検証のために取得する公開鍵は認証処理の内部で使い、認証情報の一覧には含めない。

| テーブル | 参照 | 追加 | 更新 |
| --- | --- | --- | --- |
| `webauthn_challenges` | 現行の9列 | 消費時刻以外の8列 | 消費時刻のみ |
| `passkey_credentials` | `public_key_cose` と `is_backed_up` を除く8列 | ID、所有者、利用者ハンドル、公開鍵、署名カウンター、バックアップ関連の2列 | カウンター、バックアップ状態、最終利用時刻、失効時刻 |

公開鍵と所有者、バックアップ適格性、チャレンジの内容、RP・origin、用途、期限は更新できない。どちらのテーブルも通常のロールに削除を許可しない。保持試験と後片付けが必要な [使い捨て VM](LOCAL_MIGRATIONS.md) でのみ削除を追加する。

この制限は列単位で、同じ DB ロールを使う処理同士の読み取りを分離しない。直接 SQL を発行できる主体による別の行の追加、許可列の値の巻き戻しも防げない。発行と一度だけの消費、署名・UV、所有者、カウンターの単調性、管理操作の再認証は引き続き認証サービスと条件付きの SQL で検査する。

### 署名の検証と専用接続

[#223](https://github.com/sauna-studio/sauna-api/issues/223) で検証した [ADR-0052](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0052-passkey-assertion-roles.md) の権限を、[#225](https://github.com/sauna-studio/sauna-api/issues/225) で Swift の認証処理と[使い捨て VM](LOCAL_MIGRATIONS.md#署名検証用の接続と公開鍵の権限)に適用する。上の表は切替後の通常接続に対する権限を示す。既存の DB には適用していない。

1. 通常接続は初回登録と、追加認可後の新しい鍵の登録を行う。公開鍵を登録できるが読み出せない。
2. ログイン完了、既存の鍵での追加認可、失効では、専用接続の設定と通常接続との組み合わせを先に検査する。設定がなければチャレンジや管理用の要求を消費せず、HTTP は 503 を返す。設定がある場合、通常接続で消費を独立して確定する。
3. `sauna_assertion` の取引で接続先の DB、ロールと権限を照合し、アカウント、認証情報の順にロックする。所有者が一致する未失効の鍵だけを専用関数で取得する。署名・UV の検証とカウンター、セッションまたは管理操作の更新を同じ取引で行う。失敗しても先に確定した消費は戻らず、通常接続での代行や自動再試行は行わない。

専用接続では認証情報と所有者の ID を読み、有効な公開鍵を一件ずつ取得できる。両接続にセッションの発行やカウンター・失効時刻の更新権限がある。接続の分離だけで、不正なセッション発行やカウンターの巻き戻しは防げない。署名・UV 検証と、検証した結果の記録は同一の取引で行う必要がある。

## Challenge・session lifecycle

CSPRNGで32-byte公開nonceと独立した32-byte browser-flow bindingを生成する。bindingはcanonical base64url、DBにはSHA-256 digestのみを保存する。purpose、RP/origin、binding digest、未消費状態、DB時刻の期限を同一statementで検査する。row lock取得後にclock_timestamp()を取得し、lock待機による期限超過も拒否する。TTLは1ms〜5分。チャレンジの消費は検証前に通常接続で独立して確定する。初回登録は単独の文で、ログインは接続の検査と消費を同じ取引で確定し、検証失敗時にも再利用を許さない。

session tokenは独立した32-byte乱数で、DBにはdigestのみを保存する。sessionのorigin、期限、失効、対応credentialの有効性を照合し、CSRF tokenはsession tokenからHMACで導出する。既定期限は8時間、最大1日。logoutと全session失効はCSRF検証が必須である。cookieはcustomer/staffごとの`__Host-sauna-…`名、Secure / HttpOnly / SameSite=Strict / Path=/を使い、Domainを設定しない。生のセッショントークンや秘密鍵を保存・表示しない。

HTTPはexact Origin、重複cookie、JSON形式、128KiB body上限を検査し、originごとに240要求/分のローカル制限を持つ。responseはno-store、固定エラーで内部情報を返さない。SvelteKitの同一origin BFFを通す構成で、直接cross-origin CORSは公開しない。

DB操作には10秒のoperation deadlineを設け、取消対象のleased connectionを閉じてからpoolへ返す。共有poolのrun taskをrequestごとに取り消さない。timeout・取消後のpool回復は実DB回帰で確認する。`LocalDatabase.withClient`の診断用lifetimeと、常駐HTTP serverのpool lifetimeは分けている。

[#196](https://github.com/sauna-studio/sauna-api/issues/196) では、要求の取消がない切断も扱う。通信エラーを受け取った時点で接続が非アクティブでも、プールはまだ切断を検知していない場合がある。すでに閉じた接続への `close()` は直ちに完了し得るため、同じ接続の `closeFuture` を待ってから返す。正常な接続は閉じない。これはクライアント側の切断完了だけを示す。COMMIT の応答が失われたら、書き込みを自動再送せず、対象の処理で保存結果を照会する。

## 複数サーバーでの試行回数の共有

[#150](https://github.com/sauna-studio/sauna-api/issues/150) では、認証を有効にした API が同じ PostgreSQL を使う場合、初回登録とログインの開始・完了を合算して制限する。許可済み origin を確認し、従来のプロセス単位の上限を適用した後で、顧客用とスタッフ用に分けた共有枠を調べる。セッションの確認、Passkey 管理、公開商品、決済通知にはこの共有枠を使わない。

- `passkey_request_windows` には `customer` と `staff` の2種類だけを認める。IP、origin の入力値、利用者や認証情報は保存しない。各枠の最初の試行から60秒に240回まで許可する。境界を過ぎた後の最初の試行で新しい期間を開始する。
- 先に行を用意してロックし、取得後の文で DB 時刻を1回だけ読み取る。上限に達した場合は開始時刻・回数を変更せず 429。ロック取得に1秒以上かかった場合など、判定ができないときは 503 とし、認証には進めない。独立した取引で加算を確定してから Cookie・本文や署名を調べるため、検証失敗でも計数は残る。
- アプリ権限は3列の参照、種類だけを指定する追加、開始時刻・回数だけの更新に絞る。行削除や種類の上書きはできない。直接 SQL を実行できる主体による開始時刻・回数の改変を防ぐ仕組みは含まない。
- 利用者同士で同じ枠を共有するため、他の利用者の試行が集中すると正当な要求も拒否される。固定期間の境界付近の集中、実運用での個別制限や負荷試験は [#12](https://github.com/sauna-studio/sauna-api/issues/12) に残る。

試験には `.venv/bin/python scripts/local_integration_db.py --filter AuthenticationHTTPTests` を使う。固定した試行数を設定する前に、使い捨て DB の目印、DB 名、ロールを同じ取引で検査する。既存 DB に新テーブルを導入する操作は含まない。古いスキーマで共有判定ができない場合は 503 になる。

## 初回登録・ログインのチャレンジを削除する条件

[ADR 0035](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0035-passkey-challenge-retention.md) に従い、チャレンジの利用期限は最大5分のままとし、利用期限から24時間保持する。消費の有無は削除条件に使わない。判定は PostgreSQL のトランザクション開始時刻を基準とする。削除時にも DB 時刻で24時間の経過を確認する。

`PasskeyChallengeRetention.removeBatch()` は古い順に最大32件を選び、同じトランザクションで未完了の初回登録情報、チャレンジの順に削除する。処理中のチャレンジや登録情報は飛ばす。途中で失敗すると両方を元に戻す。返り値は今回削除したチャレンジの件数で、0件でもロック中の行が残り得る。会員、登録済みの鍵、鍵の追加・失効に使う情報、セッションは対象外とする。

通常起動時、認証時、定期処理からは呼び出さない。検証は `.venv/bin/python scripts/local_integration_db.py --filter PasskeyChallengeRetentionTests` で実行する。テストはループバックの専用ポート55433、検証用の DB 名とロール、使い捨て VM に設定した目印を確認する。削除処理も同じトランザクションの先頭でこの目印を検査し、確認できないときは処理を中止する。この目印は誤接続を防ぐためのもので、アクセス権を与えるものではない。

## 複数Passkeyの管理

有効なsession本人のcredential一覧を返すが、COSE公開鍵や秘密鍵、他user情報は返さない。有効credential上限は10件。同期Passkeyのコピー数や物理端末数をcredential数から判断しない。

- 追加は`addition/authorization/options`→既存keyの新しい署名・UVを`authorization/finish`で検証→別nonceのcreation options→新keyを`addition/finish`で検証する。2段階のchallengeと消費状態は独立し、同じaccountの既存userHandleを維持する。
- 失効は`revocation/options`でtargetを固定し、`revocation/finish`でそのtargetとは異なる有効keyの署名・UVを要求する。最後の有効keyは失効できない。物理削除せずrevoked_atを保存する。
- discoverable loginはuserHandleを必須とする。一方、管理assertionはserverがsessionとcredential所属からaccountを特定済みでallowCredentialsを指定するため、userHandleのnull/省略を許容する。返却されたhandleは保存済みhandleと一致が必須であり、署名・UV・RP/origin・nonce・counter等の検査は変えない。
- すべての書込みは現在のsessionとCSRFを要求する。専用intentをuser/session digest/RP/origin/action/target/5分期限へ束縛し、匿名登録・login・別session・別操作へ転用できない。署名や新keyの検証前に独立transactionでnonceを消費・commitし、後続の失敗・取消でも復活させない。
- account rowを最初のserialization pointにし、管理・login session発行・全session失効を直列化する。管理ではsession/proof key/target等の必要なlockを取得後のDB時刻で期限・失効を再検証する。global credential IDのINSERT待機後も検査し、期限切れなら追加をrollbackする。取消は共有poolを止めず所有leaseだけを破棄する。
- 管理変更が成功するとaccountの全sessionを失効し、現在のcookieも削除する。新しい有効keyで再loginする。追加の認可成功だけではsessionを失効しないが、後段で元session・認可keyの有効性を再確認する。

allowCredentials/excludeCredentialsはbrowser hintでありserver認可の代替ではない。request optionsはlibraryのtyped allowCredentialsを使う。creation modelに無いexcludeCredentialsだけをtyped Encodable wrapperで補い、上流採用後の削除を[Issue49](https://github.com/sauna-studio/sauna-api/issues/49)で追跡する。独自transaction取消helperは[Issue50](https://github.com/sauna-studio/sauna-api/issues/50)、cookie transportは[Issue51](https://github.com/sauna-studio/sauna-api/issues/51)で再評価する。設計はsauna-docsのADR0014に記録している。

全credentialを失った本人の回復、Google/メールによる代替login、スタッフの権限だけでのkey追加は実装しない。同期Passkeyと別credentialの事前登録による備えを区別し、本人回復を含むIssue13全体は未完了として残す。Apple保存契約とlocal session client基盤はsauna-docs ADR0015/0017とsauna-appで実装済みであり、所有RP/Apple設定を伴う実ネイティブPasskey検証とは区別する。

## Workspace 紐付け開始前の再認証

[ADR-0053](https://github.com/sauna-studio/sauna-docs/blob/main/docs/adr/0053-workspace-link-authorization.md) に沿って、[WorkspaceLinkService](../Sources/SaunaAPIIdentity/WorkspaceLinkService.swift) がパッケージ内で紐付け開始前の本人確認を行う。[履歴と権限](LOCAL_MIGRATIONS.md#workspace-紐付け開始前の再認証)の4段階は、すべて同じスタッフ用セッションと CSRF を必要とする。ローカルの RP ID は `localhost`、利用元は `http://localhost:5174` のみとする。

1. 通常接続でセッションと有効な鍵を照合し、本人の鍵だけを選べる署名要求を返す。ログインや鍵管理の要求とは別の申請 ID とチャレンジを使う。期限は発行から5分で延長しない。
2. 通常接続で申請を一度だけ消費してコミットする。署名用接続の未指定・ペアの不一致はサービスの初期化時に拒否する。消費後に入力が壊れていた場合や署名用接続のロールが違う場合も消費を戻さない。
3. 署名検証用の接続で本人と鍵を再照合し、管理操作と共通の署名・UV 検証を行う。認可には本人の有効な鍵を使う。ログイン鍵と異なってもよい。署名鍵のカウンターと最終利用時刻、認可の記録を一つの取引で保存する。
4. 通常接続で、元の申請に対応する認可を一度だけ後続処理に引き渡す。取引を確定できた場合だけ本人と申請の ID を返す。確定の応答を失った場合に自動再送しない。

各取引でアカウント、セッション、鍵の順にロックする。鍵が2本なら ID 順とし、どちらかが失効していれば拒否する。同じ主キーの書き込み待ちもあるため、各挿入後に新しい SQL 文で申請とセッションの期限、セッションと両方の鍵の失効状態を再確認する。DB で採った書き込み時刻を整数のマイクロ秒で比較し、時計の逆転や期限と同時刻の処理も拒否する。

[試験](../Tests/SaunaAPIIdentityTests/WorkspaceLinkTests.swift) は `python3 scripts/local_integration_db.py --filter WorkspaceLinkTests` で使い捨て PostgreSQL 18 に対して行う。物理削除できない申請履歴を含む試験データは VM と一緒に破棄する。署名鍵と主キーの待機は PostgreSQL のブロック関係で確認する。時計後退の負例は将来の書き込み時刻を検査 SQL に渡して再現し、ホストや VM の時計を変更しない。

公開 HTTP や Google の手続きは開始しない。引き渡し結果はログイン、所属や施設権限の証明には使えない。Google 側の本人照合、社員の一意な紐付け、解除と失効の監査は [#4](https://github.com/sauna-studio/sauna-api/issues/4) に残る。

## ローカル起動と検証

DBはApple containerを使う。既存の承認済みprivate credentialを表示・上書きせず再利用する。別のAPI keyや本番鍵が必要になればユーザー確認まで依存作業を止める。

```sh
swift build --force-resolved-versions
env -u PGPASSWORD_FILE swift test --force-resolved-versions
.venv/bin/python scripts/local_integration_db.py
.venv/bin/python scripts/local_integration_db.py --restrict-employment-audit
.venv/bin/python scripts/validate_identity_boundary.py
.venv/bin/python scripts/validate_openapi.py
.venv/bin/python -m unittest discover -s scripts -p 'test_*.py'
```

DB を使う試験は [隔離 VM の手順](LOCAL_MIGRATIONS.md) で実行する。認証の統合試験にはループバックの専用ポート 55433 に新しい `sauna_atlas_replay` を用意し、試験データの後始末に必要な削除権限を追加する。監査試験用の `sauna_employment_worker_test` は別の VM で起動する。既存の 55432 や共有 DB へ試験データを投入しない。`.build` を共有するコマンドは順番に実行する。

### 認証 API の単独起動

既に許可されたローカル開発 DB が必要な場合に限り、対象のスキーマと稼働状況を確認して起動する。単独起動の接続設定を試験へ引き継がない。以下は通常接続だけを使う例で、ログイン完了、追加認可、失効の3操作は 503 になる。

```sh
# Apple containerのDBへ、hostで認証APIを明示的に起動
env -u SAUNA_ASSERTION_PASSWORD_FILE -u SAUNA_ASSERTION_RUN_ID \
  -u SAUNA_LOCAL_EXPIRY_FACILITY_ID -u SAUNA_LOCAL_EMPLOYMENT_RECHECK \
  -u SAUNA_HISTORY_PASSWORD_FILE -u SAUNA_HISTORY_FACILITY_ID -u SAUNA_HISTORY_RUN_ID \
  -u SAUNA_LOCAL_CANCELLATION -u SAUNA_RELEASE_PASSWORD_FILE \
  SAUNA_LOCAL_AUTH=1 BIND_HOST=127.0.0.1 PORT=8080 \
  PGHOST=127.0.0.1 PGPORT=55432 PGUSER=sauna_app PGDATABASE=sauna_atlas_replay \
  PGPASSWORD_FILE="$PWD/.local/secrets/postgres-app-password" \
  swift run --skip-build SaunaAPI
```

単独起動で署名検証を使うには、別途許可された `sauna_local`（loopback の 55432）への[権限の切替](LOCAL_MIGRATIONS.md#署名検証用の接続と公開鍵の権限)が前提となる。通常接続は `PGPASSWORD_FILE`、専用接続は `SAUNA_ASSERTION_PASSWORD_FILE` で指定する。後者は実行者所有の専用ディレクトリ（0700）直下の通常ファイル `assertion-password`（0600）への絶対パスとする。`.local/secrets` にファイルを追加しない。最終ディレクトリとファイルのシンボリックリンク、複数のハードリンク、通常接続と同じ値を拒む。内容は ASCII の英数字と `-`、`_` からなる48バイトで改行を含めない。永続環境の専用ファイルは作成していない。

専用接続を設定したときは HTTP とスケジューラの開始前に、両接続の検査に合計10秒の期限を設ける。期限に達した場合は処理を中断し、接続の終了を待つ。PostgreSQL 18、接続先 DB 名とロール、書き込み可能な Read Committed、公開鍵の直接参照禁止、専用関数へのアクセスを確認する。隔離 VM ではさらに実行 ID を確認する。`SAUNA_ASSERTION_RUN_ID` と一時ディレクトリ名の接頭辞 `sauna-integration-db-` は試験用に予約する。専用接続なしでも利用できる処理について、起動時の接続検査を保証するものではない。

既存の8080サービスと同時起動しない。認証有効時はloopback bindのみ許可する。`SAUNA_LOCAL_AUTH`未指定の通常serverは認証DBを接続せず、認証操作に固定503を返す。旧Containerfileによる認証経路は検証していない。

Webは各repositoryのBun lockfileを使い、`bun run build`後`bun run start`でそれぞれ5173/5174へloopback bindする。`/auth`をlocalhostで開く。`bun run test:auth`は別設定のPlaywright仮想認証器テストで、実API/DBが必要であり、trace/video/screenshot/HAR/storageStateを保存しない。実行結果は[検証記録](LOCAL_VALIDATION.md)を確認する。

ローカル DB 設定は `sauna_local`、`sauna_atlas_replay`、`sauna_employment_worker_test` を許可する。利用中の DB を試験や後始末のために初期化しない。

## 残る制限

全credential喪失時の本人回復、所有RP/Apple設定を伴う実ネイティブPasskey接続、既存DBでの期限切れ行の自動削除、Workspace社員確認、Workspace検証を伴う本番の施設HTTP認可、本番設定、実環境の負荷に合わせた試行制限は未実装。staff originで認証できることは社員・施設管理者の認可を意味せず、本番の管理操作は公開していない。ローカルのsynthetic membershipによる施設HTTP境界は[LOCAL_FACILITY_HTTP.md](LOCAL_FACILITY_HTTP.md)を参照する。本番の RP ID と origin の確認は [Issue #10](https://github.com/sauna-studio/sauna-api/issues/10) に残る。

ユーザーはローカル仮想認証器の一時鍵とローカルsession token生成を承認済み。実アカウント・実顧客データは使用しない。TablePro/Safari MCPは接続できておらず、実DBはPostgresNIO/psql/Atlas、build/testはSwift CLI、DBはApple containerを用いる。実Safari/iOS Passkeyは未検証。最終依存でのfull tests、ブラウザー結合、Linux/CI、GitHub Codex最新HEADの成否は別々に記録し、未実行・skip・未着を成功扱いしない。
