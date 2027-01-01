# Gargantua Core

全端末のブラウザ状態を管理する Rust ワークスペースです。1 つのデータディレクトリにつき 1 つのランタイムが更新を確定します。描画、Cookie、OS のファイル選択、カメラなどの実デバイスはランタイムの外側にあります。

| クレート | 責務 | 最初に読むファイル |
|---|---|---|
| `gargantua-contracts` | バージョン、要求・応答、識別子、エラー | [lib.rs](contracts/src/lib.rs)・[model.rs](contracts/src/model.rs) |
| `gargantua-domain` | URL 入力・振り分け、タブの再開と切り替え、権限の判定 | [routing.rs](domain/src/routing.rs)・[tabs.rs](domain/src/tabs.rs)・[policy.rs](domain/src/policy.rs) |
| `gargantua-store` | SQLite の所有、制約、冪等性、削除 | [lib.rs](store/src/lib.rs)・[schema.sql](store/src/schema.sql) |
| `gargantua-runtime` | 接続ごとの状態、操作の順序、保存と失効の調停 | [lib.rs](runtime/src/lib.rs)・[セッション](runtime/src/sessions.rs)・[メディア](runtime/src/media.rs) |
| `gargantua-peers` | LAN・VPN の端末認証、許可したフォルダの読み書き、PC 上のエージェント連携 | [セッション](peers/src/lib.rs)・[通信](peers/src/wire.rs)・[PC の許可](peers/src/host/folder.rs) |
| `gargantua-bridge` | モバイル向け C ABI と macOS 向けサービス | [C ヘッダー](bridge/include/gargantua_core.h)・[フレーム](bridge/src/transport.rs) |

Windows と Linux では [Rust の親プロセス](../desktop/supervisor/src/core.rs) がランタイムを直接所有し、子ホストごとに操作と参照範囲を絞ります。CEF の子ホストや Web コンテンツにコアの全メソッドを公開しないでください。

## ビルドとテスト

Rust 1.90 以上の stable、Cargo、ホストの C コンパイラを用意し、リポジトリのルートで実行します。すべての OS で `rusqlite` の `bundled` 機能を使い、`Cargo.lock` で固定した SQLite をコアに静的リンクします。macOS と iOS のパッケージ検査は、実行ファイルにシステム SQLite への未解決参照がある場合に失敗します。

```sh
cargo build --locked -p gargantua-bridge
cargo fmt --all --check
cargo test --locked --workspace
cargo clippy --locked --workspace --all-targets -- -D warnings
```

各 OS の配布用ビルドは [共通のビルドスクリプト](build-release.py) から Cargo を実行します。Rust のエラー位置に残るホーム、Cargo の保存先、ソースツリーの絶対パスは `/build/` 以下の共通表記に置き換えます。利用者が実行時に選ぶ CLI や作業フォルダの場所は変更しません。

[入出力の比較テスト](bridge/tests/transport.rs) は同じ操作列を C ABI とサービスに流します。さらに、同じ DB を C ABI → 子プロセス → C ABI の順で開き、要求 ID を変えて再試行しても、履歴やブックマーク、プロフィールが増えないことを検査します。[結合テスト](runtime/tests/acceptance.rs) は通常・プライベートの分離、切り替え競合、遅れて届く通知、権限、障害復帰を検査します。[永続化テスト](store/tests/persistence.rs) は保存先の取り違えと同時起動も扱います。専用の一時ディレクトリかメモリを用い、利用中の DB に接続しません。

## 1 件の操作を追う

1. サービスは `gargantua-core --database 絶対パス` または `--memory` で起動します。親が所有する標準入出力に、4 バイトのビッグエンディアン長と UTF-8 の JSON を送ります。端末に直接書く用途や公開 HTTP サーバーとしては使えません。FFI では長さ付きバッファで JSON 本体だけを渡します。
2. `system.hello` でバージョン 1、毎回新しい `nonce`、必要な機能を合意します。応答の `nonce`、`connectionId` と上限を検査します。1 接続に 1 回です。コールドスタートで `runtime.recover` を実行し、現在のエンジンを `engine.register` で登録します。
3. `state.snapshot` から通常プロフィールを読みます。初回は `profile.create`、続いて `tab.open` で論理タブを作ります。外部 URL は `route.open` を通し、選択待ちになった場合だけ本人が決めます。
4. `session.bind` でタブとエンジンを結び、`session.begin` で遷移を開始します。`session.event` はセッション・表示面・遷移がすべて一致する場合だけ反映します。`state.changes` は変更された操作の一覧です。欠落時はスナップショットを読み直します。
5. 同じ更新を通信断のあとに照会するには `meta.idempotencyKey` に設定した UUID を `operation.get` の `operationId` に渡します。同じキーで要求内容を変えると競合します。保存済みの結果には最長 24 時間の有効期間があります。データ削除時には関連する結果を無効化します。`Unknown` は未実行の証明になりません。承認や `switch.commitLive` は再利用できません。

日付は Unix ミリ秒、コマンド引数は `profileId`、エンティティのフィールドは `profileID` です。`meta.requestId` は `id` と一致させ、`meta.traceId` もゼロ以外の UUID にします。最大フレームは 32 MiB、受付後の実行予算は要求期限までの残り時間と 30 秒の短い方です。[ブリッジの詳細](../docs/02-bridges/README.md) も参照してください。

`state.window` はウィンドウに保存した順でタブを返します。PC での [並び替え](../docs/01-core/02-tabs/README.md#ウィンドウ内の並び替え)には `tab.reorder` を使い、移動前の全 ID と挿入先を照合します。端末上の HTML と CSS は [共通 UI](../desktop/ui/) が管理します。

## データ境界

- ネイティブのアドレス欄は `address.resolve` で入力を `url` または `localPath` に分類します。Windows・Linux のホストでは `address.open` から同じ判定を呼びます。ファイルの読み取りと表示は端末側だけで行います。Web 専用の入力に使う `address.parse` はローカルパスを検索に変換せず拒否します。
- 新規 DB はスキーマ v4 です。アプリケーション ID、版、スキーマのチェックサムが異なる DB は開きません。旧版を自動変換・削除しません。
- SQLite の `main` に通常のレコードを置き、プライベートの同形テーブルをメモリ内に接続します。通常の DB と別に永続的なプライベート DB を作る処理はありません。
- `runtime.recover` は指定範囲の未完了ダウンロードを失敗にし、使えなくなった参照を破棄します。OS 側で保存済みか分からないファイルに対して自動で再書き込みしません。
- プロバイダの認証情報、セッションの Cookie、描画フレーム、OS ハンドルは渡しません。操作結果を丸ごとログに出さないでください。

## 任意のクラウド同期

Mac・iOS・Android のプロフィール編集では、`profile.update` に編集開始時の `original` と保存時の `value` を渡します。コアは書き込み時点のプロフィールを読み、変更した名前・外観・設定項目だけを同じトランザクション内で反映します。編集中に受信した別の項目は維持します。

[専用の内部操作](runtime/src/sync/mod.rs) は `sync.v1` と [端末登録](runtime/src/sync/pairing.rs)の `sync.pair.v2` を使います。信頼した親プロセス・アプリとコアの間だけで同期キーと共有データを扱います。`sync.*` には `meta.idempotencyKey` を指定できません。キー、本文、応答を操作結果のキャッシュに残さないためです。WebDAV の認証情報やクラウドのアカウントはこの経路を通りません。

| メソッド | 入力と結果 |
|---|---|
| `sync.key` | 管理 PC のみ。OS の乱数から端末内の登録情報を保護する 256 ビットのキー `P2-` を生成し、空の登録一覧を作成します。このキーでの送受信はできません。 |
| `sync.key.qr` | 管理 PC のみ。1 台の登録に使える有効期間 10 分の公開招待 `G2-` と描画用の QR 行列を返します。同じ未使用の招待を再表示しても有効期限は延長しません。 |
| `sync.key.validate` / `sync.key.join` | 前者は招待の形式と期限だけを検査します。後者は端末 ID とランダムな専用キー `M2-` を作り、[Noise N](https://noiseprotocol.org/noise.html) で招待先の PC だけが読める申請を作ります。 |
| `sync.pair.status` / `receive` | ローカルの登録状況と暗号化済みの送信用データを取得します。PC は招待に対応する最初の有効な申請だけを保留します。 |
| `sync.pair.approve` / `cancel` / `revoke` | PC で照合した申請の承認、招待や申請の取り消し、登録済みキーの削除を行います。同じアプリの再登録では古いキーと共有許可を置き換えます。キー削除時は端末カードと保存済みの許可も同じトランザクションで削除し、実行中の共有から該当端末を外します。 |
| `sync.pair.check` | 端末固有のキーで承認・拒否・削除の通知を検証します。`client.status` は `pending`、`approved`、`rejected`、`revoked`、`expired` のいずれかです。拒否・削除後に古い承認を受信しても同期は再開しません。 |
| `sync.identity` | 端末 ID と保存名を返します。管理 PC は承認済みの端末 ID を `link` に指定し、端末ごとに `prefix` と `fileName` を取得します。 |
| `sync.import` | `key`、`deviceName`、`sections`、`fileName`、`payload` を使って検証・統合を行い、`version` と通常データの変更有無 `changed` を返します。 |
| `sync.export` | 登録先ごとに `fileName`、`payload`、`version` を返します。毎回暗号文が変わるため、内容の一致判定には `version` を使います。 |
| `sync.library` | 端末・プロフィール別のタブ、ホームの概要、ほかの端末で削除したプロフィール ID を返します。 |
| `sync.home.stage` / `sync.home` | 選択したプロフィールに公開用の静的ファイルを登録します。取得はプロフィール ID と版が両方一致するときに限ります。適用後は `installedVersion` を付けて登録し、処理中に届いた新版を上書きしません。 |

[共有可能なデータ](runtime/src/sync/model.rs)と [URL の除外規則](domain/src/sync.rs)を検証し、[変更の抽出](runtime/src/sync/project.rs)と[統合](runtime/src/sync/merge.rs)をローカルのトランザクション内で行います。項目の版と削除の記録、別端末のタブとホームは暗号化した同期管理用データに保存します。通常のテーブルにある履歴は管理用データに本文を複製しません。各クラウドからの読み書きはトランザクションの外です。

[ファイル形式](runtime/src/sync/crypto.rs) は `GCS1.` に続く Base64URL の中に 24 バイトのランダムな nonce と暗号文を持ちます。JSON を zlib で圧縮し、[XChaCha20-Poly1305](https://docs.rs/chacha20poly1305/latest/chacha20poly1305/) で認証付き暗号化します。ファイル名全体を追加認証データにします。クラウド事業者からは登録と端末を区別するランダムな識別子、サイズ、更新時刻は見えます。管理 PC は `sync.identity`、`sync.import`、`sync.export`、`sync.files.exchange` の通信ごとに相手の ID を `link` で指定します。コアはその時点のローカル登録を検査し、相手ごとに専用キーで暗号化します。登録端末が 0 台のときはブラウザデータを送受信しません。PC に残す削除通知はすでに暗号化したものだけです。

[複数端末テスト](runtime/tests/sync.rs)は `cargo test --locked --test sync` で実行します。[利用手順と図](../docs/04-data/04-handoff/README.md)も参照してください。

## エージェントの操作

ハーネスの追加や仕様変更時には、[操作と入力項目の一覧](../docs/02-bridges/README.md#エージェントの操作)、[エージェントタブの使い方](../docs/05-integrations/04-agents/README.md)、[設定とモデル選択](../docs/05-integrations/04-agents/01-models/README.md)の該当箇所も更新します。

通常プロフィールのアプリ UI が [`harness.v1`](runtime/src/harness.rs) を使います。全プロフィールと接続中のモバイルが PC の [Hub](peers/src/harness/host.rs) を共有します。ハーネスを追加する際は [Provider と要求・応答の型](peers/src/harness.rs) と `Adapter` の実装、各 UI の選択肢を追加します。

| 操作 | 動作 |
|---|---|
| `harness.configure` | 初期状態ではすべてオフです。PC のネイティブ UI で確認した有効状態と実行ファイルを `harness.providers.v1` に保存します。ハーネスごとに PC 内の全プロフィールと接続端末に適用します。 |
| `harness.setup` | PC ローカルで `check`、`install`、`login`、`update` を実行し、チケットを返します。OpenCode の `login` と `disconnect` は `connection` で接続先を指定します。確認以外の操作は明示的な同意が必要です。[インストーラー](peers/src/harness/host/setup/installer.rs) は公式スクリプトのハッシュを検証します。Windows の OpenCode は WinGet を使います。 |
| `harness.project` | PC 上で選んだローカルディレクトリを追加します。アプリ内の全プロフィールから利用できます。 |
| `harness.visibility` | 接続先とハーネスごとに共通表示とプロフィール別の非表示集合を保持します。項目は `p-` から始まるプロジェクト ID と、`s-` を付けたセッション ID です。表示は権限判定に使いません。 |
| `harness.start` / `poll` / `cancel` | `provider`（`codex`、`grok`、`opencode`）と `action.kind` を持つ要求を開始し、同じ通常プロフィールからチケットを照会または破棄します。チケットの破棄で実行中のターンは停止しません。 |

- `list`、`read`、`send`、`interrupt`、`decide` を [Codex App Server](peers/src/harness/host/codex.rs) または [Grok Build・OpenCode の ACP](peers/src/harness/host/acp.rs) に変換し、専用の標準入出力で通信します。起動コマンドは `codex app-server --listen stdio://`、`grok agent --no-leader stdio`、`opencode acp` です。ログイン、履歴、モデル、ツールの実行は各 CLI が管理します。
- `provider` はハーネスの識別子です。[OpenCode の接続先とモデル一覧](peers/src/harness/host/setup/inventory.rs)は、この PC の CLI の `integration.list` と `model.list` から作ります。取得できない場合は `opencode models --standalone` でモデル ID を確認します。`list` ではモデルの表示名 `name`、提供元 `llmProvider` の ID と表示名、同一提供元で名前が重複したときの `namespace` を分けます。送信・既定値・表示設定は元の `id` を使います。`:free` などの末尾も ID に含め、料金による優先順位は設けません。推論設定は `model.list` の候補に従い、出力上限は OpenCode と提供元の設定を使います。提供元の変更でプロジェクトやセッションを分割しません。
- [OpenCode のキー管理](peers/src/harness/host/setup/keys.rs) は PC 専用です。`groq`・`openrouter`・`google` のほか、CLI がキー単体での認証に対応する接続先を扱えます。`confirmed` と `termsAccepted` がともに真の登録要求だけを受け付け、キーを OpenCode の標準入力に渡します。既存の別の登録は上書き・削除しません。認証情報や接続設定をモバイルのモデル一覧へ返しません。
- モバイルは `peer` と端末の同期キーを指定します。PC は同一公開鍵の有効な包括許可を照合します。既存のファイル用チャネルを使い、相手が任意の PC パスや CLI 引数を指定する操作は設けません。一時共有からの要求、ほかの端末で開始したターンの停止・承認、失効した許可を拒否します。ホスト PC は自端末上のターンを管理できます。
- 表示設定と追加フォルダのパスは端末内に保存します。メッセージ、会話一覧、承認情報はブラウザの操作履歴・クラウド同期に記録しません。Codex は会話をページ分割し、Grok Build と OpenCode は履歴の再生から直近のメッセージを表示します。長い出力には省略を明示します。アプリが扱わない確認要求を自動承認しません。

## 端末間のファイル共有

[端末の登録・交換](runtime/src/sync/files.rs) と [転送](peers/src/wire.rs) は `sync.files.v1` に含まれます。信頼したアプリだけがローカルの `sync.files.*` を呼び出します。端末間の TCP 54182 番では共有範囲内の一覧取得、ファイルの読み書き、フォルダ作成、名前変更・移動・コピー・ゴミ箱への移動を扱います。外部操作が許可された端末には、後述のエージェント用の要求も提供します。任意のブラウザ RPC、権限変更やシェル引数は受け付けません。

| 操作 | 動作 |
|---|---|
| `sync.files.state` / `configure` | `sync.identity` で確定した端末 ID に鍵ペアを登録します。秘密鍵は同期キーで暗号化したローカル設定に置きます。初回の有効化だけでは待ち受けを開始しません。無効化すると登録済みの許可も消去します。 |
| `sync.files.exchange` | 同じ接頭辞の `.gfd` を検証し、端末 ID と公開鍵の対応、版、接続先を更新します。自分のファイルに変更がなければ `payload` は null です。 |
| `sync.files.grant` | PC が相手と `path` を指定します。ホーム全体は `path` を省き `home: true` を明示します。`writable: true` の場合だけ書き込みを許可します。許可は端末の公開鍵とディレクトリのハンドルに結び付け、アプリの終了時に破棄します。 |
| `sync.files.trust` | PC で相手の確認コードを照合し、`home: true`、`writable: true`、`external: true` でホームの読み書きとエージェント操作の両方を明示的に許可します。共有 ID と相手の公開鍵を PC 内の `sync.external.trust.v3` に暗号化して保存し、登録が有効な端末に限り起動時に復元します。許可一覧は同期しません。 |
| `sync.files.revoke` / `forget` | 一つの共有 ID、または指定端末の全許可を失効させ、対応する未完了の書き込みも取り消します。 |
| `sync.files.start` / `poll` / `cancel` | 接続や転送は専用スレッドで実行します。共有 ID を省くと相手に許可されたルートと書き込み可否を返します。配下は 256 件または 1 MiB 単位で読み取り、続きは同じ版を指定します。 |
| `sync.files.pause` / `reset` | どちらも待ち受けと進行中の処理を止めます。`pause` は自分の端末の登録を保持し、`reset` は同期先やキーストアを待たずに保存済みの許可も消去します。 |

通信には `snow` の `Noise_IK_25519_ChaChaPoly_BLAKE2s` を使用します。登録済みの公開鍵で相手を照合し、ハンドシェイク完了後に要求を送ります。PC は要求ごとに相手の公開鍵と共有 ID に基づき操作を判定します。

[書き込み](peers/src/host/folder/write.rs) は `query.write.kind` で操作を区別します。新規フォルダには `createFolder`、ファイルの転送には `upload`、中止には `abort` を使います。アップロードでは転送 UUID と連続するオフセットを照合し、同じフォルダの一時ファイルに順次保存します。`last` で保存を確定し、元の版を指定した場合のみその版と一致するファイルを置き換えます。版がなければ新規作成に限定します。転送の総バイト数に固定の制限は設けず、PC の空き容量を毎回確認します。未完了の転送は最大 8 件で、120 秒間進まない場合は回収します。書き込み要求を送信後に応答を失った場合は自動で再送しません。[通信試験](../desktop/tests/device_files.py) は一時ホームと隔離したアドレスを使います。

[PC 内の操作](peers/src/host/folder/operation.rs) は `rename`、`move`、`copy`、`trash` です。一覧またはプレビューの版と転送 UUID を送り、`working` を受け取ったら返された `offset` から再開し、`written` で完了します。移動とコピーは同一 PC の相対パスと共有 ID で宛先を指定し、各回とも接続相手と両方の許可を照合します。コピーは PC 内の非公開の一時領域で進め、最後に既存項目を上書きしない名前変更で公開します。フォルダは[一階層ずつ走査](peers/src/host/folder/operation/tree.rs)し、コピーでは共有対象外を除き、移動やゴミ箱への移動では対象外の内容に影響する操作を拒否します。別ドライブへの移動はコピーの確定後に移動元をゴミ箱へ移します。最後の手順を完了できなければ `PeerCopiedOnly` を返し、コピーを残します。削除には PC のゴミ箱だけを使用し、利用できない場合は `PeerTrashUnavailable` を返します。
