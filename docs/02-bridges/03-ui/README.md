# UI ブリッジ

`shell-bridge` はユーザーの操作をコマンドに変換し、確定済みの状態を各ウィンドウへ配信します。PC 版は Tauri 2 で外枠と内部画面を共有します。iOS と Android は各端末の UI を使います。

## アーキテクチャ図

![「ウィンドウごとの操作と状態」のアーキテクチャ図](architecture.svg)

OS 固有の操作は共通のコマンドに変換します。[IPC](../02-ipc/README.md) と [FFI](../01-ffi/README.md) のどちらを通っても、購読の開始版と終了版を同じ規則で検査します。

## シーケンス図

![「配信の欠落を検出して画面を復旧する」のシーケンス図](sequence.svg)

最後に確認した版が 103 で、その後の変更をすべて取得できない場合は、最新のスナップショットを読み直します。接続や画面の世代が変わった後に届く旧応答は破棄します。

## 公開する操作

| 操作 | 入力 | 結果 |
|---|---|---|
| `state.snapshot` / `state.window` | 取得上限。後者はプロフィール ID も指定 | 全体の状態、またはプロフィールに絞った状態 |
| `state.changes` | 最後に適用した版 `since` | その後の要求 ID・メソッド・版、または `ResyncRequired` |
| `tab.open` / `tab.select` / `tab.close` | 対象のプロフィールやタブ、必要に応じて期待する版 | タブの追加・選択・削除を保存 |
| `tab.reorder` | `tabId`、移動前の `expectedOrder`、挿入先の `beforeTabId` | 同じウィンドウの保存順のみを変更。挿入先の省略で末尾へ移動 |
| `route.open` / `route.choose` | 外部 URL、選択 ID、本人が選んだ対象 | 新しいタブまたは選択待ち |
| `switch.prepare` / `switch.commitLive` | タブ、候補と期待する版、読込結果 | 計画と、確定した新しい表示面 |
| `session.media.request` / `resolve` / `consume` | 現在の文書、オリジン、権限、確認 ID | 今回の文書で一度だけ利用できる決定 |

## 表示の正本

コアが選択タブ、確定 URL、タイトル、読み込み状態、操作可能な機能と無効理由を配信します。アドレス欄の編集中テキスト、選択範囲、スクロール位置、ツールバーの配置、メニューの開閉は画面に残します。読み込み中の入力と実際のサイトの身元表示を混同しません。

各画面は操作の完了後に確定状態を読み直します。Windows・Linux 側の `window.changed` は再取得の合図です。コアの `state.changes` で取得できる変更一覧にはページの内容や描画データを持たせません。スナップショットと変更一覧は同じ `connectionId` の範囲で使います。

## PC 版 UI の共通化規約

macOS・Windows・Linux の画面を追加・変更するときは、**ユーザーが部品を組み替えても、同じ対象に同じ操作ができること**を前提にします。外枠、エージェント、ディレクトリ、設定の一覧と遷移先に適用します。標準の縦タブやアドレス欄の位置は初期配置です。

### 役割と見た目の分離

- モジュール、コンポーネント、公開する部品や配色の名前は役割で決めます。タブ一覧は `tabCollection`、タブを閉じる操作は `close`、強調色は `--accent` とします。`leftTabs`、`redButton` のように位置、向き、形、色を名前に含めません。
- ユーザーは [HTML と CSS](#編集できる部品)で、用意された部品の組み合わせ、配置、配色、装飾、公開された状態に応じた表示条件を変更できます。`data-ui` は部品の役割、`data-part` は部品内の要素を識別します。標準デザインをもとに編集できるようにし、タブやウィンドウの配置を別の選択式設定や独自のレイアウト定義に重ねて保存しません。
- 操作の種類と対象はコマンドと ID で特定します。タブを左から上へ移しても、選択と閉じる操作は同じタブ ID を使います。座標はドラッグ先や表示領域の計測に使い、表示順、文言、CSS クラスから操作や権限を決めません。
- 公開済みの部品名は保存・共有したデザインからも参照されます。追加時は旧 HTML に部品がない場合の動作を決めます。例えば設定の詳細ページでは不足する部品を補い、ユーザーのファイルを保ちます。変更・廃止時は既存デザインの扱いと[復旧方法](#保存と復旧)を確認します。

### 表示の3層構造

ウィンドウ内の表示を前面から順に 3 層に分けます。タブを縦や横に並べ替えても、この前後関係は維持します。

| 層 | 表示するもの |
|---|---|
| **Overlay** | 通知、メッセージ、展開中のメニュー、確認ダイアログ |
| **Controls** | タブ、アドレス欄、ナビゲーション、常設メニューとその起動ボタン |
| **Content** | ブラウザ、エージェント、ディレクトリ、設定画面とその遷移先 |

例えば外枠の「設定」ボタンは Controls、開いた設定ページとその中の「設定に戻る」は Content、そこから表示する削除確認は Overlay です。ネイティブのアドレス入力欄も、ウィンドウ共通の操作を担うため Controls に属します。

層と WebView は一対一には対応しません。外枠の `shell` は通知用の `status`、タブ一覧の `tabCollection`、選択中のタブを置く `content` の各領域を持ちます。CSS の `z-index` が効く範囲は各 WebView 内に限られます。複数の表示面にまたがるメニューや確認はホストが表示と入力先を管理します。権限の確認、秘密情報の入力、デザインの適用確認にはカスタム CSS が届かない画面を使います。

### 共通処理と OS 固有処理

| 変更するもの | 実装先と責務 |
|---|---|
| 利用者が編集できる構造と見た目 | `desktop/ui/templates` の共通 HTML・CSS。OS 固有項目も同じ部品に組み込みます。 |
| 共通の描画と入力の受け渡し | `desktop/ui/web`。同梱の JavaScript は DOM の更新、操作の通知、計測など表示に必要な処理を担います。ユーザーのデザインからスクリプトやイベント処理を追加できないようにします。 |
| 操作の検査と状態の管理 | `desktop/ui/src/protocol.rs` が画面ごとの操作、対象、世代、レイアウトを検査します。プロフィールやタブの状態、保存、権限の共通規則は [Rust コア](../../01-core/README.md)に置きます。 |
| OS・エンジンへの接続 | `desktop/ui/src/host` と各 OS のホストが、ネイティブビュー、IME、ファイル選択、保護された確認を扱います。macOS は Swift、Windows・Linux は C++ のホストから共通画面へ、必要な状態と許可した操作だけを渡します。 |

OS ごとに同じ画面を作り直さず、ホストが提示する機能と状態に応じて共通 UI の項目を表示・無効化します。例えば閲覧エンジンの切り替えは候補が複数あるときだけ表示し、実行時にも表示名と独立したエンジン ID を照合します。フォルダを開くクリック数、標準のウィンドウボタン、ホームへの配色反映といった挙動はホストが伝える機能に従います。`data-platform` は装飾や表示条件に使えます。非表示にするだけでは[権限の検査](../../01-core/03-permissions/README.md#pc-のデザインと権限)を満たしません。

## PC 版の共通画面

| OS | 外枠と内部画面 | Web ページ | 表示領域 |
|---|---|---|---|
| macOS | Tauri と WKWebView | WebKit または Chromium（CEF） | AppKit の子ビュー |
| Windows | Tauri と WebView2 Runtime | Chromium（CEF） | 子 HWND |
| Linux | Tauri と WebKitGTK 4.1 | Chromium（CEF） | GTK と X11 の子ウィンドウ。XWayland も X11 の親が必要 |

ページを読み込む前に、利用可能な閲覧エンジンをホストが判定します。選択肢が複数あるときだけ切り替えを表示します。閲覧タブには Tauri の操作権限を与えません。外枠とエージェント・フォルダ・設定には別々の WebView を使い、表示する役割のデータだけを渡します。内部画面に移っても元のタブと閲覧セッションは保持します。

1 つのウィンドウに複数の WebView を置くため、Tauri 2 の `unstable` 機能で `Window::add_child` を使います。依存バージョンは `desktop/ui/Cargo.lock` で固定しています。更新時は [PC の共通 UI の検査](../../06-verification/README.md#pc-の共通-ui) で、各画面の権限、表示位置、入力対象と終了処理を確認します。

アドレス欄とコンテンツの配置は [3 層の役割](#表示の3層構造)に沿って決めます。CSS が決めた矩形を同梱の JavaScript が計測し、Rust がウィンドウの寸法、重複、最低サイズを確認します。表示中の通知や任意の操作ボタンと、ネイティブのアドレス欄やコンテンツが重なる配置はプレビューで適用できません。適用後にウィンドウ幅の変更などで重なった場合は、保存データを保ったまま標準表示へ一時的に戻します。ホストが拡大率と座標系を合わせて[ネイティブビューを配置](../05-surface/README.md)します。本人の確認、ファイルやフォルダの選択、エージェントへの実行許可、外部アプリで開く選択もホストが担当します。

アドレス欄では、ホストが表示中の場所と入力中の文字列を分けて扱います。設定の再読み込みなどで同じ場所の情報が届いても、編集中の内容を上書きしません。確定せずに設定本文へフォーカスを移すと、表示中のページのアドレスに戻ります。

### 設定タブ内の移動

通常プロフィールで「新しいタブ」の隣の「設定」を押すと、設定一覧（`gargantua://settings`）を開きます。「管理」の項目を選ぶと、同じタブの中でタイトル、アドレス欄、本文が切り替わります。設定一覧、各管理ページ、そこから開く設定は 1 つの Tauri の Settings WebView を使い、同じ HTML と CSS で配置や配色を変更できます。アドレス欄からも次のページへ移動できます。

| 管理カードの項目 | macOS | Windows・Linux |
|---|---|---|
| ブラウザ | `/browser` | — |
| ブックマーク | `/bookmarks` | `/bookmarks` |
| お気に入り | — | `/favorites` |
| 履歴とダウンロード | `/activity` に両方を表示 | 履歴は `/activity`、ダウンロードは `/downloads` |
| 権限 | `/permissions` | — |
| クラウド同期 | `/sync` | `/sync` |
| エージェントハーネス | `/providers` | `/providers` |
| 拡張機能 | `/extensions` | — |
| ワークスペース | `/workspace` | — |
| URL の振り分け | `/routing` | `/routing` |

例えば `gargantua://settings/bookmarks` でブックマークを開けます。表の「—」はその OS の管理カードに項目がないことを示します。ハーネスの設定を開くだけでは会話タブは増えません。プライベート閲覧の「設定」では、端末共通の「隠しファイルを表示」と「設定を閉じる」だけを標準デザインで表示します。管理ページや通常プロフィールのデザインは読み込みません。

「設定に戻る」は一覧へ移動します。ツールバーの「戻る」「進む」は設定タブ内の移動をたどります。別のタブへ移ってからタブ一覧で「設定」を選び直すと、開いていた管理ページに戻ります。ホストは一覧を起点に直近 64 ページまでをメモリに保持し、タブを閉じると破棄します。閲覧履歴、同期、セッション復元の対象には含めません。

全 PC 版の「ブラウザ」→「詳細設定」は `/browser` を開きます。ヘッダーのプロフィール名または「ほかの設定」から `/profile` を開きます。ここでプロフィールを切り替えたり作成したりできます。プライベート閲覧から通常プロフィールに戻る選択画面と、外部リンクの送信先を決める画面はホストが表示します。macOS は `/design`、`/launcher`、`/database`、`/files`、`/automation` も選べます。データベースは定義と件数を読み取り専用で表示し、ER図のテーブル選択、列の切り替え、拡大縮小とテキスト表示に対応します。Windows と Linux のクラウド同期では、利用状況に応じて `/sync/categories`（同期する項目）、`/sync/tabs`（ほかの端末のタブ）、`/sync/devices`（外部操作）も同じタブで開きます。

一覧と各ページでスクロール位置を保持します。行が 8 件以上あるページでは「項目を絞り込む」で、表示中のグループ名や項目を検索できます。モデルや接続先の専用検索欄がある場合は、各欄で絞り込みます。表示内容、操作と保存先はホストが決めます。macOS は `DesktopSettings` と `DesktopSettingsDocument`、Windows と Linux は `SettingsDocument` が、開いたページの項目と有効な操作だけを組み立てます。デザインに履歴、接続先、操作のコードやプロフィールの設定値を書き出すことはありません。

`section` で選べるのはホストが提示した移動先だけです。`overview` で一覧へ戻ります。`setting` は開いているページの版と操作 ID を照合し、入力欄の個数、型、選択肢、UTF-8 のバイト数の上限を Rust で検査します。対象や版が変わった操作は破棄します。未対応の設定 URL を入力すると通知し、現在のページを保ちます。パスワードや登録キーの入力、QR コードの提示、実行許可や削除の確認にはカスタム CSS が届かない画面を使います。設定画面の HTML や CSS を変えた場合、設定の書き換え時に OS 側でも操作を確認します。標準画面の「配色」で色だけを変えた場合は追加の確認はありません。

### タブとウィンドウの配置

macOS・Windows・Linux の共通 UI は、最上段にアドレス欄とウィンドウ操作ボタンをまとめ、下の左側に縦タブを置きます。標準の上段は 48 CSS px、タブ一覧の幅はウィンドウ幅の 18%（最小 176px、最大 248px）です。タブが増えると一覧の中をスクロールでき、開く対象のボタンは一覧の外に残ります。

「新しいタブ」「エージェント」「フォルダを開く」「設定」をこの順に並べます。幅が狭いときはアイコンのみを表示し、ボタン名は読み上げとツールチップで確認できます。エージェントと設定は、すでに開いていればそのタブを選びます。[フォルダ](../../04-data/02-files/README.md#pc-のフォルダ表示) は OS での選択を確定してから別のタブで開きます。プライベート閲覧など、利用できないエージェントは表示しません。

最上段の余白でウィンドウを移動できます。タブのドラッグは縦・横の配置と逆順の指定に従います。タブにフォーカスがあるときは並びに沿った矢印キーで対象を移動し、Enter またはスペースで選択します。macOS は左端の AppKit 標準ボタンを保持します。Windows と Linux は右端に固定のメニュー・最小化・最大化と復元・閉じるボタンを置き、メニューから「ブラウザ」「編集」「デザイン」「ウインドウ」を開けます。端や角でサイズを変更できます。ページ全画面表示中はページが表示領域全体を使います。

標準の配置は 1 つです。タブの位置や並べ方を変えるときは「設定」→「デザイン」→「編集用フォルダ」を開きます。`shell/layout.html` で部品を組み替え、`shell/style.css` で位置や幅を調整できます。[縦タブを右に移す例](#編集できる部品) も参照してください。

以前のバージョンで選んだ配置は `palette.css` に残り、引き続きそのまま表示されます。配色を変えても配置の CSS は維持されます。以前の配置を変える場合は、`palette.css` の `html[data-role="shell"]` で始まる指定も確認してください。

### 表示モードと配色

通常プロフィールで「設定」→「配色」を開きます。表示モードの選択はその場で反映され、次回起動時に復元されます。

| 表示モード | 動作 |
|---|---|
| システム（初期値） | `prefers-color-scheme` に従い、OS の外観が変わると表示中の配色を切り替える |
| ナイトモード | OS の外観にかかわらずナイトの配色を使う |
| ライトモード | OS の外観にかかわらずライトの配色を使う |

ライト・ナイトの「アクセント」「背景」「文字」を別々に設定できます。「色を確認」を押すと、最後に編集した配色でサンプルを開きます。確認バーの太陽・月でプレビューの配色を切り替えられます。ここでの切り替えは保存済みの表示モードに影響しません。「適用…」と OS の確認を経て両方の配色が保存されます。「配色の上書きを解除」を選ぶと、設定で追加した色だけを外せます。

共通の `palette.css` に、次のように両方の配色を記述できます。例の色は標準の初期値です。`data-theme` は実際に表示する配色、`data-appearance` は表示モードの選択（`system`、`dark`、`light`）を表します。`data-palette` は設定画面の編集対象です。外枠、エージェント、フォルダ、設定で共通の色を使い、各画面の `style.css` でも指定できます。

```css
:root[data-theme="light"] {
  --accent: #17665e;
  --surface: #f2f4f4;
  --text: #1c2a31;
}
:root[data-theme="dark"] {
  --accent: #77d4c1;
  --surface: #171b20;
  --text: #e9eef1;
}
```

macOS の未編集の標準ホームには、外枠で解決した不透明な 3 色と明暗だけを渡します。配信時に同梱の HTML、CSS、JavaScript と一致する場合だけ、標準の CSS にアプリの配色指定を追加します。表示中はスタイルシートだけを読み直し、検索欄の入力を保ちます。ホームの正本や独自ホーム、閲覧先の Web ページは変更しません。

## デザインを変更する

1. 通常プロフィールで「設定」→「デザイン」を開きます。色だけを変えるときは同じ画面の「[配色](#表示モードと配色)」を使えます。
2. 「編集用フォルダ」を開きます。初回は適用中の HTML と CSS を複製します。ファイルを編集して保存し、「プレビュー」を押します。作成済みの下書きは配色の変更、読み込み、標準への復帰でも上書きしません。
3. 共有された ZIP や CSS を試す場合は「読み込む」からプレビューを開きます。CSS 単体は標準テンプレートに適用します。外枠、エージェント、フォルダ、設定、管理を切り替えて確認できます。「管理」にはブックマークのサンプルを表示します。プレビューは操作できず、実際の設定値、会話、フォルダや Web ページは使いません。
4. 固定の確認バーで「適用」を選び、OS の確認でプロフィール名を照合します。取り消すと適用中のデザインに戻ります。「書き出す」は適用済みの 4 画面を 1 つの ZIP に保存します。共通 CSS だけを変更したときは `.css` を指定してそのまま渡せます。

### 編集できる部品

役割ごとのフォルダに `layout.html` と `style.css` を置き、共通の配色や配置指定をルートの `palette.css` に置きます。9 ファイルとも UTF-8 です。設定画面で色を変更すると、共通 CSS に配色用の変数宣言を追加します。アプリが書き出した宣言がそのまま残っていれば、その部分だけを更新します。各画面の CSS は共通 CSS の後に読み込みます。作業用フォルダで `layout.html` または `palette.css` を省略した場合は、同梱の標準を使います。

| フォルダ | 必須の `data-ui` | 任意の `data-ui` |
|---|---|---|
| `shell` | `tabCollection`、`address`、`content`、`settings` | `newTab`、`back`、`forward`、`reload`、`engine`、`agent`、`directory`、`profile`、`status` |
| `agent` | `thread`、`composer` | `conversations`、`agentTools`、`provider`、`model`、`activity` |
| `directory` | `entries`、`breadcrumbs` | `parent`、`location`、`filter`、`summary`、`filePreview` |
| `settings` | `designs`、`palette`、`recovery` | `profile`、`preferences`、`sections`、`about`、`pageNavigation`、`pageTitle`、`pageSummary`、`pageFilter`、`pageContent` |

HTML のグループには `main`、`div`、`section`、`article`、`nav`、`header`、`footer`、`aside`、`span` を使います。属性は `class` と `data-ui` です。タグは閉じ、部品の内側は空にします。部品名は同じ画面で一度だけ使えます。たとえば次のグループはタブ一覧と、開く対象を選ぶボタンをまとめます。

```html
<section class="collection">
  <div data-ui="tabCollection"></div>
  <div class="tabActions">
    <div data-ui="newTab"></div>
    <div data-ui="agent"></div>
    <div data-ui="directory"></div>
    <div data-ui="settings"></div>
  </div>
</section>
```

最上段の左右には `--window-left` と `--window-right` の余白を使います。アプリが OS ごとにボタンとドラッグ用の幅を渡します。最上段をタブ一覧にする場合は、アドレス欄からタブ一覧へこの余白を移します。標準の `shell/style.css` に次の指定を追加すると、上段を保ったまま縦タブを右側に移せます。

```css
.workspace {
  grid-template-areas: "navigation navigation" "content tabs";
  grid-template-columns: minmax(0, 1fr) 210px;
}
.collection {
  border-inline-end: none;
  border-inline-start: 1px solid var(--line);
}
```

リポジトリの `desktop/ui/examples/` にある CSS も「読み込む」で試せます。`horizontal.css` はタブを横に並べ、`compact.css` は幅 1100px 以上でタブとアドレス欄を同じ段に置きます。`classic.css` はタイトルを別の段に置きます。どのファイルも自由に編集できます。

標準の `--window-titlebar: auto` は最上段を統合します。追加した CSS でタブなどがウィンドウ操作ボタンに重なる場合は、タイトル専用の段を自動で確保します。`html[data-role="shell"] { --window-titlebar: separate; }` で常に段を分け、`unified` で常に統合できます。指定のない旧版の `shell/style.css` では独立したタイトルバーを使います。最終的に部品がウィンドウ操作領域と重なる配置はプレビューで適用できません。デザインから固定ボタンの機能や権限は変更できません。

`data-role`、`data-platform`（`macos`、`windows`、`linux`）、`data-mode`、`data-loading` などをセレクターに使えます。たとえば `html[data-mode="agent"] [data-ui="reload"] { display: none; }` はエージェント表示中の再読み込みボタンを隠します。色、文字、余白、Grid、Flexbox、メディアクエリなどの許可した CSS を扱います。端末にない機能の有効化や操作の追加、JavaScript の差し替えはアプリ本体の開発範囲です。

アドレス欄はネイティブの入力部品です。`[data-ui="address"]` の背景が不透明な RGB 色として取得できるときだけ、アプリがその色を入力欄にも反映します。文字は背景に合わせて明暗を選びます。透過色などを指定した場合は OS の標準色を使います。URL の値、編集処理、サイト情報は変更できません。

同梱の部品内部は `data-part` で装飾します。これらの属性はアプリが作るため、ユーザーの HTML に書く必要はありません。

| 対象 | 指定できる部分 |
|---|---|
| タブ一覧 | `item`、`select`、`title`、`close` |
| ハーネスと会話一覧 | `providerPicker`、`project`、`conversation`、`moreConversations` |
| 会話と入力 | `earlierMessages`、`reviewApproval`、`message`、`author`、`text`、`input`、`send`、`stop`、`modelFilter`、`modelPicker` |
| フォルダ | `entry`、`detail`、絞り込み欄の `input`、プレビューの `preview`、画像の `image` |
| 設定一覧 | `accent`、`surface`、`text`、`currentTheme`、`pagePicker` |
| 設定の各ページ | `pagePicker`、`group`、`description`、`row`、`info`、`title`、`detail`、`controls`、`control` |
| データベースの ER図 | `diagram`、`schema`、`entity`、`column`、`relation` |
| 文字付きボタン | `label`（タブの名前は `title`） |

エージェントでは `provider` でハーネスを、`model` で送信時のモデルを選びます。旧 HTML で `provider` を省略すると `agentTools` の中に、両方を省略すると入力欄の前に選択欄を補います。`model` を省略した場合も入力欄の前に補います。プロジェクト名と新規作成のアイコンを分け、`project` と `conversation` で新規作成と再開を区別できます。`reviewApproval` は Windows・Linux で保護された確認画面を開くボタンです。承認の内容と回答は HTML に渡しません。

### 設定ページの配置と装飾

通常プロフィールの `settings/layout.html` には一覧用の部品と各ページ用の部品をまとめます。ページを開いたときは、そのページ用の部品だけが表示されます。次の例は標準テンプレートの各ページ用の部分を置き換え、見出しと検索欄をまとめています。以前のデザインで各ページ用の部品が不足する場合は、未指定の部品を実行時に補います。保存済みの HTML は変更しません。

```html
<nav data-ui="pageNavigation"></nav>
<header class="heading">
  <div data-ui="pageTitle"></div>
  <div data-ui="pageSummary"></div>
  <div data-ui="pageFilter"></div>
</header>
<article data-ui="pageContent"></article>
```

`settings/style.css` では `html[data-page="overview"]` で一覧、`html[data-page="bookmarks"]` などで個別のページを指定できます。値は設定 URL の `gargantua://settings/` に続く部分です。`data-group` は項目のまとまり、`data-control` は操作の種類を表します。例えば次の CSS はブックマークのカードの角を変え、各設定ページでオンにしたスイッチを強調します。

```css
html[data-page="bookmarks"] [data-group="bookmarks"] { border-radius: 6px; }
[data-ui="pageContent"] [data-control="toggle"][aria-checked="true"] {
  background-color: var(--accent);
}
```

たとえば次の CSS を単体で読み込むと、標準の各画面に適用できます。

```css
html[data-role="shell"] [data-selected="true"] [data-part="title"] { font-weight: 700; }
html[data-role="agent"] [data-part="text"] { line-height: 2; }
html[data-role="directory"] [data-part="entry"] { padding-block: 6px; }
html[data-role="settings"] [data-ui="palette"] { border-radius: 6px; }
```

### 保存と復旧

通常プロフィールを初めて共通 UI で開いたときに、その端末に保存先を作ります。macOS はアプリのデータディレクトリ内の `Profiles/<UUID>/Designs`、Windows と Linux は `Designs/<UUID>` です。標準は同梱のテンプレートです。`draft` は手で編集できる作業用フォルダです。端末には標準から変えたファイルだけを保存するため、未変更の HTML と CSS はアプリ更新時に標準の改善を受け取れます。適用中と直前のデザイン、確認待ちの候補は内容のハッシュで区別し、適用時に参照先を切り替えます。プライベート閲覧では標準を使い、編集・書き出しを提供しません。デザインは同期されません。

表示モードは同じ保存先の `appearance` に `system`、`dark`、`light` のいずれかをテキストで記録します。未設定や読み取りに失敗した場合は「システム」で表示します。書き込めない場合は元の選択を維持し、エラーを通知します。ZIP や CSS は両方の配色を共有できます。表示モードは共有対象に含めず、読み込みやデザインの復元でも維持します。

- 旧版を使った変更、置き換えられた候補、作成から 10 分を過ぎた候補は適用できません。もう一度現在の版を取得してプレビューします。
- ZIP や編集中のファイルが不正な場合は適用しません。起動時に適用済みのファイルが読めなければ、読み取れる直前の版か標準を使います。アドレス欄やコンテンツなどの表示領域が不足した場合も、一時的に標準に戻ります。
- 「設定」から直前のデザインの確認と標準への復帰ができます。画面が操作できないときはアプリの「デザイン」メニューから「標準に戻す…」を選びます。macOS は `⌘⌥R`、Windows と Linux は `Ctrl+Alt+R` でも呼び出せます。OS の確認後、4 画面をまとめて戻します。
- 共通 UI を起動できない場合は、環境変数 `GARGANTUA_UI=native` を指定して従来の UI で起動します。macOS は `--native-ui` も使えます。Linux で X11 の `DISPLAY` がない場合は従来の UI を選びます。

### CLI と MCP

`gargantua-design` は macOS のアプリ内 `Contents/SharedSupport/bin`、Windows と Linux ではブラウザと同じディレクトリにあります。UUID は「設定」のプロフィール名の下で確認します。アプリと同じデータディレクトリを使ってください。

```sh
gargantua-design --profile "$PROFILE" get
gargantua-design --profile "$PROFILE" draft
gargantua-design --profile "$PROFILE" preview "$REVISION"
gargantua-design --profile "$PROFILE" apply "$TOKEN"
```

1. `get` は現在の `revision.id`、部品名、必須部品、公開部分、状態属性と原文を返します。`draft` が返すフォルダで必要なファイルを編集し、`preview` に版 ID を渡します。
2. `import REVISION FILE.zip`、`reset REVISION`、`rollback REVISION` も確認用の候補を作ります。`export FILE.zip` は適用中のデザインを新規ファイルに書き出します。単体の共通 CSS は `import REVISION FILE.css` と `export FILE.css` を使います。画面別の変更があるときは CSS 単体への書き出しを拒否します。
3. `apply TOKEN` はプレビューで発行したトークンを使い、アプリに確認を依頼します。「設定」ボタンが強調表示されたら、設定画面の「デザイン」で「適用待ちの変更を確認」を押します。アプリの「デザイン」メニューから「適用待ちのデザインを確認」も選べます。ショートカットは `⌘⌥P` または `Ctrl+Alt+P` です。適用するまでは `cancel TOKEN` で取り消せます。

`gargantua-design --profile UUID mcp` は標準入出力で `gargantua_design_get` を公開します。`mcp --write` を明示すると `gargantua_design_preview`、`gargantua_design_apply`、`gargantua_design_cancel` も使えます。プレビューの引数は `revision` と `files` です。`files` には `agent/style.css` など変更するファイル名とその全文を指定します。任意パスへのアクセス、閲覧や会話の操作、無確認での適用はできません。[ブラウザ操作用の自動化](../../05-integrations/03-automation/README.md)とは別のサーバーです。

### 取り込み時の検査

ファイルは各 64 KiB 以下、ZIP は 768 KiB 以下です。単体の CSS は `palette.css` として標準の 4 画面に適用します。ZIP は保存先に展開せず、9 ファイルのうち含まれているものをメモリで検査し、省略分には同梱の標準を使います。書き出す ZIP は 9 ファイルすべてを含みます。コメントや手書きの文字列もそのまま残るため、配布前に確認してください。リンク、暗号化された項目、未知のパスは拒否します。HTML は許可したグループと部品に分解し、同梱スクリプトが DOM を組み立てます。編集対象にスクリプト、イベント属性、外部リソース、任意のテキスト、CSS の `url()`、`@import`、`content`、`!important` は使えません。

配色や表示条件で文字が読みにくくなったり、操作の意味を誤認したりする可能性はあります。配布元と 4 画面の内容を確認してください。カスタム時はエージェントへの送信内容もネイティブ画面で確認します。アドレスやファイルの指定はホストで処理し、会話、一覧の項目、タブの ID は表示中の状態と照合します。

## ネイティブ表現

色、余白、文字の役割、コマンド名、アイコンの意味を共有します。macOS はタブバーとメニュー、スマートフォンはタブ一覧と戻るジェスチャーなど、同じ操作を OS に合う部品で表現します。コアから座標やウィジェットの木を送る必要はありません。

| UI の役割 | 共有する仕様 | OS ごとに決めること |
|---|---|---|
| `design-tokens` | 背景・選択・警告などの役割、文字階層、間隔の段階 | システム色、コントラスト、文字拡大、画面密度への対応 |
| `command-catalog` | 操作 ID、必要な機能、表示名の翻訳キー、無効理由 | メニュー、ショートカット、ジェスチャー、読み上げの順序 |
| `window-presenter` | 確定した状態から画面に出す値、選択中の対象 | 複数ウィンドウ、分割表示、タブ選択画面、フォーカス復元 |
| `surface-container` | タブと表示面の対応、接続・解除の順序 | ネイティブビューの配置、IME、拡大率、ドラッグ |

macOS は `BrowserAppModel`、iOS は `BrowserStore`、Android は `BrowserModel`、Windows・Linux は `Window` が表示用の状態を管理します。現在、複数のエンジンを利用できるのは macOS です。候補を表示した後に条件が変わった場合も、確定時にコアが再検査します。

## 終了時の扱い

ウィンドウを閉じたら表示面を切り離し、未回答の確認を無効化します。タブを残すか閉じるかは別コマンドで決めます。バックグラウンド復帰時は版とセッション世代を確認し、必要な場合だけ [表示面](../05-surface/README.md)を再取得します。
