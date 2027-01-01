# ブリッジ設計

ブリッジは両側の型と実行環境を変換します。誰に許可するか、どの状態を確定するかは共通コアが決めます。同じ操作は、どの端末から呼んでも同じ結果とエラーの意味を持ちます。

## アーキテクチャ図

![「操作・表示・OS 権限をつなぐ境界」のアーキテクチャ図](architecture.svg)

[UI ブリッジ](03-ui/README.md)が扱うのは操作と状態です。[描画ブリッジ](05-surface/README.md)を流れるフレームはコアを経由しません。ランタイムは[エンジン制御](04-engine/README.md)と[OS 操作](06-platform/README.md)を別々に依頼します。

## シーケンス図

![「エンジン切り替えを確定する」のシーケンス図](switch.svg)

macOS の通常タブの例です。元の版 38 を準備時に記録し、候補の読み込み後にエンジンとドキュメントを一緒に確定します。[準備中の競合](../01-core/02-tabs/README.md)があれば候補だけを破棄します。

## 接続の全体像

| 境界 | 呼び出し方向 | 返るもの | 管理する資源 |
|---|---|---|---|
| [UI](03-ui/README.md) | シェル → コア | 現在状態、差分、確認要求 | 画面が最後に確認した版 |
| [エンジン制御](04-engine/README.md) | ランタイム → アダプター | 機能、遷移、終了、許可要求 | 閲覧セッション |
| [描画と入力](05-surface/README.md) | UI ↔ エンジン | 表示面、入力処理結果 | ビュー、合成用の領域 |
| [OS 操作](06-platform/README.md) | ランタイム → OS ブローカー | 期限付き参照、完了、取消 | ファイルや鍵への OS 権限 |

各境界の接続方法は [同一プロセスの FFI](01-ffi/README.md) と [別プロセスの IPC](02-ipc/README.md) から選びます。スクロールやフレーム転送をコアへの RPC に変換しません。

## 共通メッセージ

`core/contracts/src/lib.rs` が JSON-RPC 要求・応答とエラーの定義元です。`core/contracts/src/model.rs` が主なエンティティを定義し、`core/runtime/src/` がメソッドごとの入力を検査します。ここで扱うのはネイティブシェル専用の内部 API です。外部向けの [Automation API](../05-integrations/03-automation/README.md) には別の認証・認可があります。

| 項目 | 意味と制約 |
|---|---|
| `protocolVersion` | 接続時に合意した制御仕様の版。エンジンの製品版、C ABI、DB の版と分ける |
| `requestId` / `traceId` | 1 回の要求と、一連の操作全体を区別。再要求では requestId を更新 |
| `idempotencyKey` | 再送に備えて更新時に付ける UUID。メソッドと引数のダイジェストも照合 |
| `profileId` / `tabId` | 作用する対象。識別子を知っていることは権限の根拠にならない |
| `expectedRevision` | 呼び出し元が確認した対象の版。古い変更は `Conflict` で拒否 |
| `expectedStateRevision` | ランタイム全体の版が一致するときだけ実行 |
| `sessionId` / `generation` | 現在のセッションを特定し、置換前の通知を拒否 |
| `surfaceGeneration` / `navigationId` / `eventSequence` | 表示面の再接続、文書の置換と同じ通知の重複を区別 |
| `deadlineUnixMs` | UTC ミリ秒。受付時に残時間を制限し、以後は単調時計で管理 |

要求・操作・タブの ID は UUID 文字列、エンジンの実装は固定の名前、時刻は UTC ミリ秒、URL は正規化した文字列で表します。JSON-RPC の `id` は `meta.requestId` と一致させます。時刻とイベント連番は整数で安全に扱える範囲を検査します。要求のキーは `profileId`、保存された値のフィールドは `profileID` のように区別します。

## 同期ブリッジ

[クラウド同期](../04-data/04-handoff/README.md)は接続時に `sync.v1` と端末登録用の `sync.pair.v2` を要求します。OS 側が明示的な送受信範囲と鍵を管理し、信頼された内部接続だけで `sync.identity`、`sync.import`、`sync.export`、`sync.library` を呼びます。OS の同期先パスや WebDAV パスワードはコアに渡しません。同期キーはこの専用操作の実行中だけ扱い、操作結果の永続化とログへの出力を禁止します。ページ、拡張機能、外部の自動操作 API は呼び出せません。

Windows と Linux の `cloud.*` はホストから親プロセスへの要求です。ホストは同期キーや書き込みパスを指定できません。本人確認と場所の選択はネイティブの別プロセスが担当します。取得できるタブは自プロフィール、ホームは確認済みの版に限ります。

## PC の共通 UI

[PC 版 UI の共通化規約](03-ui/README.md#pc-版-ui-の共通化規約)で、部品の命名、表示の 3 層、共通処理と OS 固有処理の分担を定めます。WebView ごとに受け取れるコマンドを制限します。外枠は操作ボタンのためにホストが確保した余白を使い、表示領域を通知します。Rust が重なりを確認し、各 OS がネイティブビューを配置します。閲覧ページにはこのコマンド経路を公開しません。

[設定タブの管理ページ](03-ui/README.md#設定タブ内の移動)では外枠を表示したまま、同じ Settings WebView に選択したページの項目と操作を配信します。ホストが保持する処理を操作 ID と対応させ、Rust がページの版、操作の種類と入力を照合します。ページを切り替えると操作の世代も切り替わり、直前の画面に対するコマンドは無効になります。

## エージェントの操作

[エージェントタブ](../05-integrations/04-agents/README.md)は通常プロフィールのホストから `harness.v1` を使います。操作には `profileId` が必要です。Web ページや自動操作 API には公開しません。要求と応答を再送用の記録に残さないため、`idempotencyKey` を指定した要求は拒否します。

| 内部メソッド | 実行できる場所 | 動作 |
|---|---|---|
| `harness.configure` | PC | 確認済みの起動設定またはモデル設定をハーネスごとに保存 |
| `harness.setup` | PC | `check` で状態確認。`install`、`login`、`update`、`disconnect` は本人の同意後に行う。OpenCode のキー登録と解除は接続先も指定 |
| `harness.project` | PC | 存在するローカルフォルダを追加し、プロジェクト ID を返す |
| `harness.visibility` | 各端末 | 接続先とハーネスごとに共通・プロフィール別の表示設定を取得または変更 |
| `harness.start` | 各端末 | プロジェクトや会話に対する要求を開始し、チケットを返す |
| `harness.poll` | 開始したプロフィール | 未完了なら `result: null`、完了時は結果を返しチケットを廃棄 |
| `harness.cancel` | 開始したプロフィール | 結果の受け取りを取り消す。会話の実行を止めるには `interrupt` を使う |

すべてのハーネスは初期状態でオフです。PC で `harness.configure` の `options.enabled` を有効にするまで、`check` は CLI を探索・起動せず、モデルやアカウントを取得しません。モデル設定の保存だけでは有効になりません。オフの間は PC と接続端末のどちらからの操作にも `disabled` を返します。

OpenCode の `harness.setup` で `login` を行うときは、PC 上で本人が内容を確認した `confirmed: true` と、登録ごとの `termsAccepted: true` が必要です。`connection` は提供元の ID（Google AI Studio では `google`）、`expectedPath` は確認した CLI の絶対パスです。`disconnect` はこの PC の Gargantua が登録したキーに限ります。

PC の状態確認結果にある `integrations` は接続先の `id`、`name`、キー単体で登録できるかを示す `acceptsKey`、CLI の認証方法があるかを示す `cliLogin` を持ちます。`connections` は登録元を `managed` または `external` で示します。この 2 項目と認証情報はモバイルには送りません。

`harness.start` の `request.provider` はハーネスの識別子です。PC は設定した実行ファイルを起動し、プロセスごとに専用の標準入出力で通信します。

| ハーネス | 識別子 | 標準の起動コマンド |
|---|---|---|
| [Codex](../05-integrations/04-agents/01-models/README.md#codex) | `codex` | `codex app-server --listen stdio://` |
| [Grok Build](../05-integrations/04-agents/01-models/README.md#grok-build) | `grok` | `grok agent --no-leader stdio` |
| [OpenCode](../05-integrations/04-agents/01-models/README.md#opencode) | `opencode` | `opencode acp` |

モバイルでは登録した PC を指定します。PC は包括許可を検証し、次の操作だけを受け付けます。

| `request.action.kind` | 主な入力 | 意味 |
|---|---|---|
| `list` | 必要なら `cursor` | プロジェクト、セッション、選択可能なモデルと既定値を取得 |
| `read` | `session`、必要なら `before` | 会話、実行状態、応答可能な確認を取得。ほかの端末が開始した実行の閲覧時は `observing` を返す |
| `send` | `project`、`text`、必要なら `session` と `model` | 新規または既存セッションに送信。本文は空白のみ・NUL を拒否し、UTF-8 で最大 64 KiB |
| `decide` | `session`、`approval`、`accept` | 指定した確認に一度だけ回答 |
| `interrupt` | `session`、`turn` | 対象の実行に停止を要求 |

`list` の [モデル候補](../05-integrations/04-agents/01-models/README.md#シーケンス図)では、送信用の `id` を表示名 `name`、提供元 `llmProvider`、重複時の補足 `namespace` と分けます。`send` の `model` には選択した ID をそのまま渡します。端末から実行ファイルや任意の RPC、作業ディレクトリのパスを送ることはできません。

要求と応答の型は `core/peers/src/harness.rs`、チケットの管理は `core/runtime/src/harness.rs` にあります。モデルが無効なときは `invalidModel` として再選択を求めます。変更を伴う要求の結果が不明なときは `unconfirmed` として、実行状況を再取得します。

## エンジン切り替えの例

以下は実際にメモリ上の Rust サービスに送った要求と応答です。ID と時刻はこの試験の値です。実行時には接続・タブごとの ID と未来の期限を使い、`system.hello` と両エンジンの登録を済ませてください。

### 1. 元のタブを固定する

`switch.prepare` は安全に再取得できる URL、利用可能なエンジン、進行中のダウンロード、元タブの版を確認します。準備結果には `expectedRevision` と元の URL が含まれます。元タブはこの段階で操作できます。

```json
{
  "jsonrpc": "2.0",
  "id": "736ba84d-366c-4a7f-a806-39498a4ae8fc",
  "method": "switch.prepare",
  "params": {
    "tabId": "0b3bc22f-cd1a-464d-b876-0140b99bb585",
    "expectedRevision": 38,
    "targetEngineId": "org.gargantua.engine.chromium"
  },
  "meta": {
    "protocolVersion": 1,
    "requestId": "736ba84d-366c-4a7f-a806-39498a4ae8fc",
    "traceId": "5e2cd6ab-b7ec-48f5-a688-71074d8a9d75",
    "deadlineUnixMs": 1798352812141
  }
}
```

### 2. 新しい表示を確定する

ネイティブ側で候補を準備し、元と同じ URL で読込完了を確認します。前段の `result` 全体を `plan` に入れ、確定した URL、タイトル、新しく割り当てた遷移 ID を送ります。`switch.commitLive` はエンジン切り替えと表示面の登録、ドキュメントの確定を一度のトランザクションで処理します。同じページの訪問は増やしません。

```json
{
  "jsonrpc": "2.0",
  "id": "9f2abd0b-0ee5-4add-bb2e-eabdfd629f98",
  "method": "switch.commitLive",
  "params": {
    "plan": {
      "createdAt": 1798352782141.0,
      "expectedRevision": 38,
      "id": "4b0b7a0e-e36b-4c12-83a3-3fb4284051a1",
      "profileID": "eb63710b-837f-4248-a606-058e160a813c",
      "replaySafety": "safeGET",
      "sharedResources": [],
      "sourceEngineID": "org.gargantua.engine.webkit",
      "tabID": "0b3bc22f-cd1a-464d-b876-0140b99bb585",
      "tabRevision": 1798352782141.0,
      "targetEngineID": "org.gargantua.engine.chromium",
      "url": "https://example.org/guide"
    },
    "url": "https://example.org/guide",
    "title": "Guide",
    "navigationId": "7f183d5c-8792-4ab9-90c8-bd500febdbf9",
    "replaySafety": "safeGET"
  },
  "meta": {
    "protocolVersion": 1,
    "requestId": "9f2abd0b-0ee5-4add-bb2e-eabdfd629f98",
    "traceId": "5e2cd6ab-b7ec-48f5-a688-71074d8a9d75",
    "deadlineUnixMs": 1798352812142
  }
}
```

応答には新しいセッションと表示面の世代が含まれます。これを受け取ってから表示を切り替え、旧セッションを解放します。失敗時は候補を閉じ、`switch.cancel` で不要な計画を破棄します。

```json
{
  "id": "9f2abd0b-0ee5-4add-bb2e-eabdfd629f98",
  "jsonrpc": "2.0",
  "meta": {
    "connectionId": "01c80ced-e8a0-4101-9a6b-630d9891edd0",
    "revision": 41
  },
  "result": {
    "attached": true,
    "engineId": "org.gargantua.engine.chromium",
    "eventSequence": 2,
    "generation": 1,
    "navigationId": "7f183d5c-8792-4ab9-90c8-bd500febdbf9",
    "profileId": "eb63710b-837f-4248-a606-058e160a813c",
    "sessionId": "8efbcfea-9ca9-4946-b0a6-07121f467a79",
    "surfaceGeneration": 1,
    "tabId": "0b3bc22f-cd1a-464d-b876-0140b99bb585"
  }
}
```

### 3. 変更の有無を照合する

この例では元タブの `revision` が 38、エンジン切り替えと読み込み完了の反映後は 40 です。`plan.tabRevision` は準備時点の最終更新時刻で、楽観的排他制御には整数の `expectedRevision` を使います。途中の版は外部には公開しません。

この接続全体の版は 40 から 41 に 1 回だけ進みました。`state.changes` に `{"since":40}` を渡すと、変更した要求 ID が返ります。

```json
{
  "id": "04822908-f70f-4e4f-be87-6faa70e8f47e",
  "jsonrpc": "2.0",
  "meta": {
    "connectionId": "01c80ced-e8a0-4101-9a6b-630d9891edd0",
    "revision": 41
  },
  "result": {
    "changes": [
      {
        "method": "switch.commitLive",
        "requestId": "9f2abd0b-0ee5-4add-bb2e-eabdfd629f98",
        "revision": 41
      }
    ],
    "revision": 41
  }
}
```

変更の一覧は直近 128 件です。新しい値は `state.window` または `state.snapshot` で読みます。接続が切り替わった場合や `ResyncRequired` を受け取った場合は全体を読み直します。`switch.commitLive` とメディア許可はセッションに紐付くため、再送用の結果を保存しません。

## 失敗の共通表現

JSON-RPC の `error.data` に `kind`、`requestId`、`retryable`、必要な場合だけ `currentRevision` を持たせます。権限がない相手に対象の有無を開示しません。

| 結果 | 呼び出し側の扱い |
|---|---|
| `Denied` / `StaleContext` | 操作を停止。自動で権限を増やさない |
| `Unavailable` / `Incompatible` | 使えない機能を明示。選択中の設定は維持 |
| `Conflict` / `ResyncRequired` | 最新状態を取得。本人の古い意思を自動で再適用しない |
| `Busy` / `DeadlineExceeded` | 受付前の拒否と、実行結果未確認を区別。後者は結果を照会 |
| `StaleEngineSwitch` / `UnsafeNavigationReplay` | 新しい候補を破棄。元の画面を残し自動再送しない |
| `StorageFull` / `RootBusy` | 永続化の成否と対象セッションの生存を別々に確認 |

未知の追加フィールドは互換範囲で無視し、未知の必須機能、権限、状態変更の命令は拒否します。
