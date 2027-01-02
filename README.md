# Gargantua Browser

Gargantua は、PC とモバイルに対応するローカルファーストのブラウザです。[Rust コア](core/README.md) がプロフィール、URL 振り分け、タブ、履歴、ブックマーク、ダウンロードの状態、権限の判定を管理します。描画・入力・ファイル選択・秘密情報はプラットフォーム側で扱います。

| 端末 | UI とエンジン | コアとの接続 | 開発手順 |
|---|---|---|---|
| macOS 14 以降（Apple Silicon / Intel） | Tauri / WKWebView と AppKit、閲覧は WebKit と Chromium（CEF） | 署名を検証した Rust 子プロセスと専用パイプ | [macOS](macOS/README.md) |
| Windows x64 / ARM64 | Tauri / WebView2、閲覧は Chromium（CEF） | Rust 親プロセスとプロフィール別ホスト | [Windows](desktop/README.md#windows) |
| Linux x86_64 / ARM64 | Tauri / WebKitGTK、閲覧は Chromium（CEF） | Rust 親プロセスとプロフィール別ホスト | [Linux](desktop/README.md#linux) |
| iPhone / iPad、OS 17 以降 | SwiftUI、WKWebView | C ABI で静的リンク | [iOS / iPadOS](iOS/README.md) |
| Android API 26 以降 | Kotlin、GeckoView | JNI と C ABI | [Android](android/README.md) |

macOS ではタブ単位で両エンジンを切り替えられます。Apple 端末の WebKit は OS の更新に、同梱する CEF と GeckoView は各アプリの更新に追従します。エンジン間でログイン情報を転送しません。通常の閲覧は端末内で完結し、別端末との同期やアカウントは必要ありません。

### データについて

開発中の旧 DB の互換変換は行いません。macOS は新しい `~/Library/Application Support/Gargantua-v2` を使用します。旧版のデータはそのまま残ります。新しい DB はスキーマの版と内容を照合し、未知の形式であれば起動を停止します。検証用に `GARGANTUA_HOME` を使う場合は専用の空ディレクトリを用意してください。

プライベートの閲覧記録はメモリ上で扱い、通常の復元対象から除外します。カスタムダッシュボード、ワークスペース、拡張機能の管理、ブラウザ操作用 CLI / MCP と自動操作サーバーは macOS 版の機能です。端末ごとの動作範囲と未検証項目は [適合試験](docs/06-verification/README.md) にまとめています。

## PC の画面をカスタムする

macOS、Windows、Linux の標準画面では、ヘッダーの中央に戻る・進む・再読み込みとアドレス欄があります。タブ一覧はウィンドウ上端まで広がります。ヘッダー左端（macOS ではウィンドウ操作ボタンのすぐ右）のボタンで一覧を隠したり再表示したりできます。タブ一覧の下で「ブラウザ」「エージェント」「ディレクトリ」「設定」から種類を選び、「開く」を押します。初期選択は「ブラウザ」です。設定やエージェントも複数開けます。アドレス欄に URL を入力すると、選択中のタブでページを表示します。タブ一覧のページ名の左には、サイトのファビコンを表示します。取得できない場合は地球儀を表示します。設定やエージェントを含むすべてのタブをドラッグして並べ替えられます。ヘッダーと設定画面には通常プロフィールの名前とアバターを表示します。ヘッダーのプロフィール名から「グローバル」→「プロフィールの管理」を開き、プロフィールの切り替え・追加・削除やプライベート閲覧の開始ができます。一覧の名前をクリックすると、その場で名前を変更できます。macOS では一覧からプロフィールごとに新しいタブの閲覧エンジンを選べます。使用中のプロフィールを削除するとプロフィール選択画面に戻ります。

「設定」の右端で、アバター付きのプロフィール名と「グローバル」を切り替えます。初めに使用中のプロフィールの設定が表示されます。端末共通の項目は「グローバル」で確認できます。ブックマークやクラウド同期などの[各ページ](docs/02-bridges/03-ui/README.md#設定タブ内の移動)は同じ設定タブで開きます。「設定に戻る」で同じ対象の一覧へ戻れます。ツールバーの「戻る」「進む」も使えます。設定一覧と各ページは共通の `settings/layout.html` と `settings/style.css` で[配置や見た目を編集](docs/02-bridges/03-ui/README.md#設定ページの配置と装飾)できます。

「設定」→「デザイン」の先頭でテーマを選び、その下で表示モードと配色を調整できます。初期テーマは「ガルガンチュア」です。変更した配色は「色を確認」で試せます。表示モードは「システム」（初期値）、「ナイトモード」、「ライトモード」から選べます。通常プロフィールごとに表示モードを記憶します。外枠、エージェント、フォルダ、設定に使うアクセント・背景・文字の色をライトとナイトで別々に設定できます。

タブやアドレス欄の配置を変えるときは、通常プロフィールの「設定」→「デザイン」→「デザインの変更」→「編集用フォルダ」を開きます。標準の画面をもとに `shell/layout.html` と `shell/style.css` を編集し、「プレビュー」で確認します。「書き出す」で作成した ZIP はほかのプロフィールや端末でも読み込めます。両方の配色を共有でき、受け取った側の表示モードは変わりません。共通の CSS だけを変更した場合は `.css` 単体でも共有できます。

[カスタマイズの例](desktop/ui/examples/) を「デザインを読み込む」から試すこともできます。たとえば [study.css](desktop/ui/examples/study.css) では、幅 960px 以上でタブが縦に並び、狭いときは横に並びます。

[部品一覧・配置の例・デザイン専用 CLI と MCP](docs/02-bridges/03-ui/README.md) は PC 版共通です。表示が崩れたらアプリの「デザイン」メニューで「標準に戻す…」を選びます。

## ローカルのフォルダとファイルを開く

アドレス欄にパスを入力して確定すると、そのタブで開けます。Mac は ⌘L、Windows・Linux は Ctrl+L でアドレス欄を選択できます。

| 入力例 | 開く場所 |
|---|---|
| `~/Downloads` | ホーム内のダウンロードフォルダ |
| `/Users/me/資料/会議 1.pdf` | Mac のファイル |
| `C:\Users\me\Documents` | Windows のフォルダ |
| `file:///home/me/notes%201.txt` | Linux のファイル |
| `~/資料/会議.txt` | iPhone・iPad・Android で選んだフォルダ内のファイル |
| `./images`、`../` | 現在の場所にある images フォルダ、または上のフォルダ |

iPhone・iPad・Android では、メニューの「フォルダを開く」から閲覧する場所を選びます。そのタブでは選んだフォルダが `~` になります。選ぶ前の `~` はアプリの書類フォルダです。選択した範囲の外に移動するときは、改めてフォルダを選んでください。

相対パスは表示中のフォルダを基準にします。ファイルの表示中はその親フォルダ、Web ページの表示中は `~` が基準です。一覧の項目は Mac ではダブルクリックまたは Return、Windows・Linux ではクリック、タッチ端末ではタップで開きます。

- **上の階層へ移動**　フォルダ画面の「↑」で親フォルダに移動します。Mac は ⌘↑、Windows・Linux は Alt+↑ も使えます。パンくずから任意の上位フォルダに移動できます。「戻る」「進む」はタブ内で訪れた順に移動します。
- **隠しファイル**　初期状態では非表示です。「設定」→「グローバル」→「ローカルファイル」で「隠しファイルを表示」を切り替えます。プライベート閲覧では「設定」から直接切り替えられます。設定は端末ごとに保存され、同じ端末の全プロフィールで共通です。
- **ファイル操作**　項目を右クリックすると、パスのコピーや既定アプリで開く操作を選べます。Mac では Finder、Windows ではエクスプローラー、Linux ではファイルマネージャーで場所を表示できます。タッチ端末では項目や下部のパスを長押しします。

端末内のローカルパスを直接開いた場合は UTF-8 テキストを 1 MiB まで表示し、HTML や SVG はソースをそのまま表示します。Apple 端末は画像・PDF・一部の動画や音声を Quick Look で、Windows・Linux・Android は 16 MiB までの主な画像形式を表示できます。

ローカルパスは検索エンジンに送信しません。移動履歴はそのタブのメモリ内で扱い、閲覧履歴・同期・再起動時の復元には含めません。リモートホストを指定した `file://` URL や UNC パスには対応していません。

## クラウド同期

同期は任意です。PC は「設定」→「グローバル」→「クラウド同期」、iPhone・iPad・Android は「設定」→「クラウド同期」から開きます。Windows・Linux では `Ctrl+Shift+S` も使えます。iCloud 対応版の Mac・iPhone・iPad では、同期をオンにすると Gargantua の iCloud アプリデータ領域を自動で使います。フォルダの指定は不要です。Mac の Xcode では `Gargantua iCloud Development` スキームを使います。

1. 管理する PC で同期先と対象項目を確認し、同期をオンにして「QRコードを表示」を選びます。
2. iPhone・iPad・Android で同じ同期先を選び、同期がオフの状態で「QRコードを読み取る」→「この端末を登録」を選び、同期をオンにします。カメラが使えない場合は PC の登録コードを手入力します。
3. 両画面の登録確認コード 16 桁が一致したら、PC で承認します。1 台ごとに異なる同期キーを使います。追加するたびに新しい QRコードが必要です。
4. 受信したプロフィールを選ぶと履歴、お気に入り、ブックマーク、対応する設定を使えます。ほかの端末のタブは選んで開きます。カスタムホームは両端末で対象に加え、受信側で内容を確認して適用します。

Apple 端末でほかのクラウドを使う場合は、初回同期前に「別の同期先を使う」を開きます。設定済みの同期先は維持されます。Mac のプレビュー版は、個人用の iCloud Drive を確認できれば直下の「Gargantua Sync」を自動で使います。その場合は iPhone・iPad で初回に同じフォルダを選びます。各 OS で同期フォルダを複数追加でき、Apple 端末と Android は HTTPS WebDAV にも直接接続できます。

プライベート閲覧、Cookie、閲覧先の認証情報、端末固有の権限は同期に含めません。PC で対象端末の「キーを削除」を選ぶと、相手の操作なしで、その端末との同期と外部操作（ファイル・エージェント）が停止します。すでに取得したデータは残ります。[初期設定・データの範囲・復旧・設計図](docs/04-data/04-handoff/README.md) を参照してください。

## スマートフォンやタブレットから PC のファイルを開く

Mac・Windows・Linux の Gargantua を起動し、iPhone・iPad・Android と同じ LAN、または相互に通信できる VPN に接続します。外出先からは、先に各端末で VPN を接続してください。

Mac・iPhone・iPad では、クラウド同期がオフでも「外部操作（ファイル・エージェント）」を押すと初回設定が開きます。iCloud 対応版同士なら、同期先は自動で決まります。管理する Mac で「同期と共有をオンにする」を押し、QRコードを表示します。iPhone・iPad でその QRコードを読み取り、「同期と共有をオンにする」を押し、Mac で登録を承認します。モバイルから開けるフォルダは後で管理 PC で指定します。別の PC に参加した場合も、ファイル共有は管理 PC で設定します。

1. 登録を終えた両端末で「クラウド同期」から「外部操作（ファイル・エージェント）」をオンにします。モバイル側、PC 側の順に「今すぐ同期」を押します。
2. 「外部操作の確認コード」をモバイルの画面と照合します。PC で「自分の端末として登録…」を選ぶと、ホーム内の読み書きと有効なエージェントの操作をまとめて許可します。再起動後も有効です。ファイルだけを共有するには「一時共有」でフォルダまたはホーム全体を選び、読み取りのみか読み書きかを指定します。
3. PC 側、モバイル側の順に同期し、モバイルの通常プロフィールのメニューから「ほかの端末のファイル」→ PC → 共有フォルダを選びます。アドレス欄に `gargantua://devices` と入力しても開けます。
4. 読み書きできるフォルダでは、画面下部の「＋」からファイルの追加やフォルダの作成ができます。既存のファイルは開いてから「…」でテキストを編集したり、ファイルを置き換えたりできます。
5. ファイルやフォルダを長押しすると「名前を変更」「移動」「コピー」「端末に保存」を選べます。削除するときは「PC のゴミ箱に移動」を選び、対象名を確認します。ゴミ箱を使えない場合は操作を中止します。

ファイルごとの許可は不要です。転送サイズにアプリ独自の上限はありません。大きな UTF-8 テキストはページごとに表示・編集できます。ホームの共有には、これから追加する書類やソースコードも含まれます。登録端末を紛失したときは PC でアクセスを解除してください。[共有範囲・除外項目・保存時の注意点](docs/04-data/04-handoff/README.md) を確認してください。

## エージェントタブ

**Codex・Grok Build・OpenCode はすべて初期状態でオフです。** 管理 PC の「設定」→「グローバル」→「エージェントハーネス」で使いたいものを有効にし、モデルを指定します。アドレスは `gargantua://settings/providers` です。

- 未導入なら「インストール…」、導入済みなら「アップデート…」を使います。既存の実行ファイルの指定もできます。Codex と Grok Build の「ログイン…」はブラウザで完了します。
- OpenCode を有効にすると、[OpenCode に接続済みのモデル](https://opencode.ai/docs/models/) をまとめて選べます。[OpenCode の接続先](docs/05-integrations/04-agents/01-models/README.md#opencode-の接続先と利用条件)の「接続先を追加」で、PC の OpenCode が対応する提供元を名前や ID で検索できます。キーの登録時は利用条件への同意が必要です。
- 「新しい会話の設定」で既定のモデルを選びます。Windows・Linux は先に「モデルと会話」を開きます。Codex の検索や要約、Grok Build の追加指示、OpenCode の作業モードなど、設定項目はハーネスによって異なります。
- 「モデル」で選択肢を絞り込み、変更を保存します。ハーネスの有効状態とモデル設定は管理 PC の全プロフィールと、接続する「自分の端末」に共通です。
- OpenCode の一覧では提供元ごとに無料・有料のモデルを同じ操作で選べます。既定値を指定していない場合、新しい会話では送信前にモデルを選びます。[料金、会話履歴の送信先と利用条件](docs/05-integrations/04-agents/01-models/README.md#opencode-の接続先と利用条件)を確認してください。

PC だけで使う場合は、クラウド同期も外部操作の許可も不要です。通常のプロフィールでアドレス欄に `gargantua://agents` と入力するか、次の方法で開きます。

| 端末 | タブの開き方 |
|---|---|
| Mac | タブ列のターミナルアイコン、または ⇧⌘J |
| Windows・Linux | メニューの「エージェント」、または Ctrl+Shift+J |
| iPhone・iPad・Android | 「エージェントタブを開く」から管理 PC に接続 |

1. 左側でハーネスを選ぶと、その履歴がプロジェクトごとに表示されます。既存のセッションを選ぶと会話を続けられます。初めて使うフォルダは PC の「プロジェクト」欄から追加し、プロジェクトの新規作成ボタンで会話を始めます。
2. モバイルからは上の接続手順で「自分の端末として登録…」を選びます。**どのハーネスも PC 側の権限でコマンドを実行でき、ファイル共有の範囲外にもアクセスできます。** 一時共有ではエージェントを操作できません。
3. セッションの下部からメッセージを送ります。エージェントが確認を求めたら内容を読み、「今回のみ許可」か「拒否」を選びます。進行中のターンは停止ボタンで中断できます。
4. 左下の「表示設定」でプロジェクトやセッションの表示を切り替えます。表示設定は接続先とハーネスごとに保存され、初期状態では全プロフィールで共通です。「全プロフィールで共通」をオフにするとプロフィール別に選べます。**非表示は一覧の整理用です。** 会話の削除やアクセス権の変更は行いません。

[操作の詳細と解除手順](docs/05-integrations/04-agents/README.md)も参照してください。

## 共通の開発環境

Rust stable（コアは 1.90 以上、PC の共通 UI は 1.92 以上）と Cargo、ホストの C コンパイラが必要です。端末別の SDK や署名は上の各手順を参照してください。Rust の検証をリポジトリ直下で実行できます。

```sh
cargo fmt --all --check
cargo test --locked --workspace
cargo clippy --locked --workspace --all-targets -- -D warnings
```

変更後の検証、Apple Development 署名、Xcode のスキームについては [CONTRIBUTING.md](CONTRIBUTING.md) を参照してください。

## アイコンの更新

原版は [Gargantua.iconyard.json](design/Gargantua.iconyard.json) です。[IconYard](https://masashi-desu.github.io/IconYard/) の左上でプロジェクト名を押し、「JSONから読み込む」で開きます。降着円盤は一本の閉じたパスで、中央を塗りつぶしています。上下の内縁は中心が同じ真円の一部です。輪郭が途切れたところは背景が透けます。手前の帯は左下から右上への対角線に合わせ、400マスの原版で各辺から32マスの余白を取っています。

編集後は「保存」→「JSONをダウンロード」で原版を置き換えます。リポジトリ直下で初回に `npm ci`、次に `npm run icons` を実行すると、[書き出しスクリプト](tools/export-icons.mjs) が原版内の SVG から macOS、Windows、Linux、iOS・iPadOS、Android の画像を生成します。小さなアイコンでは線幅を補正します。`npm run icons -- --check` で再生成結果とファイルの一致を確認できます。Mac 版の `.icns` の生成と検証には macOS 標準の `iconutil` を使うため、全種類を更新するときは Mac で実行してください。

ハーネスとモデル提供元のアイコンについては、[原版の出典と利用条件](design/providers/README.md)を確認してください。

## プロダクト紹介ページ

[公開ページ](https://masashi-desu.github.io/Gargantua-browser/) は GitHub Pages で配信しています。

Node.js 20.19 以降と npm を用意し、リポジトリ直下で初回に `npm ci`、続けて `npm run pages` を実行します。ターミナルに表示される URL で製品紹介（`/Gargantua-browser/`）とヘッダー・フッターから開く設計資料（`/Gargantua-browser/docs/`）を確認できます。終了は Ctrl+C です。

製品紹介・資料・表示用のツールや原版を変更して `main` に push すると、[GitHub Pages ワークフロー](.github/workflows/pages.yml) がアイコンの一致と `npm run test:doc`、`npm run test:pages` を検証します。`npm run build:pages` は [`pages/`](pages/) と [`docs/`](docs/README.md) から公開用の `target/pages/` を作り直します。検証と生成が成功した場合だけこのディレクトリを公開します。生成物は編集・コミットしません。手動で再公開するには「Actions → GitHub Pages → Run workflow」で `main` を選びます。公開元は「Settings → Pages → Build and deployment」で「GitHub Actions」に設定します。

初回はブラウザから取得した端末の優先言語が日本語なら日本語、それ以外なら英語で表示します。フッターの言語メニューで「日本語」または「English」を選ぶと、次回から同じブラウザでその選択を優先します。ブラウザが保存を許可しない場合は、ページを再読み込みするまで選択が有効です。

製品紹介と設計資料のアイコンは、上記の原版を保存後に `npm run icons:pages` で更新します。`npm run icons:pages -- --check` で一致を検証できます。どちらもアプリの画像には書き込みません。ハーネスの説明ではアプリと同じ [提供元のアイコン](design/providers/README.md) を使います。

### ブラックホールの描画

ヒーローは [James らの論文の第4節](https://arxiv.org/pdf/1502.03808#page=24) で説明される降着円盤の多重像を、回転しないブラックホールで描いたものです。[Bruneton の式 (8)](https://arxiv.org/pdf/2010.08735#page=3) をブラウザで数値積分し、光の軌道と偏向角を表に保存します。WebGL 2 でこの表を参照して円盤との交点を求め、背景の星や星間塵にも重力レンズによる歪みを加えます。WebGL 2 が使えない環境では、同じ描画処理から生成した静止画を表示します。

本文と特長欄のブラウザ画像はブラックホールの奥を通ります。冒頭の2行は中心からシュヴァルツシルト半径の8.5倍、各セクションの本文と画像は4倍の距離に置きます。星空や円盤と同じ光の軌道をたどり、文字や画像を置いた面と最初に交わる位置を求めます。光が中心軸を横切った後に面に届くと、同じ部分が影の反対側にも映ります。

スクロールすると、PC ではブラックホールが右から画面上部の中央へ弧を描いて移動し、縦に並ぶレイアウトではまっすぐ上昇します。星空はページ末尾までスクロールに合わせて流れます。

固定位置は「特長」と「使い始める」の両方で、上下の余白を含むセクション全体の高さと、見出し・本文・画像・リンクに歪みがかからない位置を測って決めます。二つのうち高い位置で固定し、ボーナス欄に近づくまで動かしません。画面サイズや表示言語が変わると再計算します。高さが足りない場合は余白や行間を調整し、それでも収まらない場合はスクロールして読めます。

製品名や見出し、操作ボタンは手前を横切ります。画面と平行な面が、降着円盤と同じ傾きの軸を中心に倒れる様子を、文字ごとの位置と形の変化で表現しています。読みやすさのため、手前の文字が完全につぶれるのを防ぎ、奥の文字も中心から離れると通常の表示に滑らかに戻します。OS の「視差効果を減らす」が有効なときは、固定と変形を省きます。

レイアウトの計測時に本文を折り返し位置に合わせて1枚の画像にまとめ、特長欄のブラウザ画像も枠から中身までまとめて描きます。スクロール中はこれらの画像と計算済みの表を再利用します。通常時の描画は 30 fps、スクロール中は最大 60 fps が目安です。タブが非表示になると描画を停止します。

ページ末尾の「Bonus」に近づくと、画面上部のブラックホールが説明の横（縦長の画面では上）へ移動し、降着円盤を見下ろす角度が30°になります。「全画面で見る」を押すと、説明とボタンが退くにつれてブラックホールが中央へ移動します。全画面では角度を1°から85°まで調整できます。閉じるボタンか Esc キーで、開いたときの位置に戻ります。

ヒーローから全画面表示まで同じ描画領域を使います。「視差効果を減らす」が有効な場合は移動を省きます。WebGL 2 が使えない場合は角度調整を省き、同じ描画処理で生成した静止画 [`disc.webp`](pages/disc.webp) をボーナス欄と全画面表示に使います。

## マルチデバイス設計の閲覧

[アーキテクチャの概要](docs/README.md)、[ブリッジの仕様](docs/02-bridges/README.md)、[エージェントタブ](docs/05-integrations/04-agents/README.md)、[ハーネスとモデル](docs/05-integrations/04-agents/01-models/README.md)などをローカルで閲覧できます。Node.js 20.19 以降と npm を用意し、リポジトリ直下で実行します。

```sh
npm ci
npm run doc
```

`npm ci` は初回と依存関係の変更時に実行します。起動時に `127.0.0.1` の空きポートが割り当てられます。ターミナルに表示される URL を開いてください。終了は Ctrl+C、資料とリンクのテストは `npm run test:doc` です。

**仕様の追加・変更・廃止時は、実装と同じ変更で設計資料と確認手順を更新します。** [更新規約](CONTRIBUTING.md#仕様とドキュメントの更新)に従ってください。表示中に `/` を押すとページ名と見出しを検索できます。スマートフォンでは「このページの内容」から各節へ移動できます。

左の目次は `docs/` 以下の各ディレクトリの `README.md` からページの読み込み時に生成します。例えば `docs/02-bridges/01-ffi/README.md` の URL は `/02-bridges/01-ffi/` です。先頭の `# 見出し` をリンク名に使い、同じ階層は NFC 正規化したディレクトリ名の UTF-8 バイト順で並べ、親から深さ優先で表示します。順序の指定には `01-`、`02-` のように桁を揃えた接頭辞を使います。

中間ディレクトリに `README.md` がなければ、子ページは最も近い上位ページの配下に表示します。ドットで始まる項目とシンボリックリンクは無視します。ページ間は相対パスで `README.md` にリンクし、図は `docs/` 以下の SVG を参照します。ナビゲーション用の一覧ファイルは不要です。

[図の配色](docs/README.md#図の表示と配色)は本文と連動します。図を追加するときは [既存の SVG](docs/overview.svg) と同じく `<defs>` を先頭の描画要素より前に置き、背景に `var(--paper)`、見出しに `var(--heading)`、強調に `var(--brand)` を使います。図や[共通の配色](tools/docs/style.css)を変更したら、`npm run docs:diagrams` でナイトモードの色とライトモードの代替値を各 SVG に反映し、`npm run test:doc` で検査します。

## macOS 版の起動

```sh
cd macOS
make build
make test
swift run GargantuaBrowser
```

Xcodeでは生成済みの`macOS/Gargantua.xcodeproj`を開き、共有scheme `Gargantua`を選ぶとCmd+B／Cmd+Rでnative macOS Application targetを利用できます。コマンドラインから同じ`.app`を作る場合は次を実行します。

```sh
cd macOS
make xcodegen-check
make xcode-build
open DerivedData/Build/Products/Debug/Gargantua.app
```

`project.yml`がXcode projectの正本です。source/resource/package依存やbuild settingを変更した後は`make xcodegen`で`Gargantua.xcodeproj`を更新し、作業終了前に`make xcodegen-check`（コード変更時は`make quality`）を通してください。固定したXcodeGenが未導入の場合、公式releaseをSHA-256検証して`.build/tools`へ自動取得します。

証明書が不要な ad-hoc 署名の検証用アプリを作成できます。Apple Silicon と Intel の両方で使える ZIP は [`make universal-preview`](macOS/README.md#両-cpu-共通の検証用-zip) で作成します。Developer ID 署名と公証は配布時に別途必要です。

```sh
cd macOS
make app
open .build/app/Gargantua.app
```

安定したKeychainアクセス主体を持つローカル開発版は、repository rootの`.env`と`.env.d/MAC_APP_DEVELOPMENT_CERTIFICATE.p12`を設定したうえで`make development-app`を使用します。Xcode向けには共有scheme `Gargantua Signed Development`を用意しています。詳細は[`macOS/README.md`](macOS/README.md)を参照してください。

XcodeのApp targetはUI本体、Tauri ライブラリ、`gargantua-design`、Rust サービス、dashboard資源、固定・検証済みCEF framework、Objective-C++ bridge、CEF Helper appsをビルドします。ブラウザ操作用 CLI／MCP／standalone agentも同梱した完全なpreview bundleが必要な場合は、`make app`の成果物を使用してください。

## 変更箇所の探し方

| 変更する内容 | 主な場所 |
|---|---|
| 操作の型・エラーと入力検証 | [contracts](core/contracts/src/)・[domain](core/domain/src/) |
| セッション・権限・一貫性 | [runtime](core/runtime/src/)・[store](core/store/src/) |
| 言語境界とサービスのフレーム | [bridge](core/bridge/)・[Apple 共通トランスポート](macOS/Sources/GargantuaBridge/) |
| PC 版の外枠・内部画面と遷移先 | [共通化規約](docs/02-bridges/03-ui/README.md#pc-版-ui-の共通化規約)・[共通 UI](desktop/ui/)・[レビュー項目](CONTRIBUTING.md#pc-版-ui-の変更とレビュー) |
| Windows / Linux のプロセス、操作範囲、表示 | [supervisor](desktop/supervisor/src/)・[host](desktop/host/) |
| モバイルの UI と OS 連携 | [SwiftUI](iOS/Sources/)・[Kotlin](android/app/src/main/java/org/gargantua/browser/) |
| macOS の UI、プラットフォームサービス、外部操作 | [Swift パッケージ](macOS/Sources/)・[CEF ブリッジ](macOS/CEFBridge/) |
| 更新候補の比較 | [CEF と GeckoView の版と SHA-256](tools/engines/README.md) |
| 更新試験 | [複数端末の CI](.github/workflows/multi-device.yml)・[macOS の CI](.github/workflows/macos.yml) |

各エンジンの選定理由は [設計資料](docs/03-engines/README.md)、macOS の詳細は [アーキテクチャ](macOS/Documentation/Architecture.md) と [実装状況](macOS/Documentation/ImplementationStatus.md) で確認できます。
