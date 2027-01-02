# Gargantua for macOS

macOS 版は [Tauri 2 の共通 UI](../docs/02-bridges/03-ui/README.md#pc-版-ui-の共通化規約) を WKWebView で描画します。閲覧には WebKit と Chromium をプロフィールやタブごとに選べます。ブラウザの状態と SQLite の更新は [共通 Rust コア](../core/README.md) が所有し、Swift から署名済みの専用子プロセスに要求します。Swift パッケージの `GargantuaCore` と `GargantuaData` は型付きクライアントです。WKWebView は OS、Chromium は同梱 CEF で更新します。

## 必要環境

- macOS 14 以降
- Rust stable（PC の共通 UI は 1.92 以上、コアは 1.90 以上）、Cargo と rustup
- Xcode 16 以降（Swift 6 toolchain）
- WebKit は OS 標準フレームワークを使用
- Chromium は exact version / SHA-256 を固定した CEF framework と Helper app を使用
- CEF archive の初回取得にはネットワーク接続が必要。通常の Swift build/test は CEF を取得しない

## 外枠と内部画面

ヘッダー中央に戻る・進む・再読み込みとアドレス欄をまとめています。macOS のウィンドウ操作ボタンの隣でタブ一覧の表示を切り替えられます。タブ一覧の下で「ブラウザ」「エージェント」「ディレクトリ」「設定」から種類を選び、「開く」を押します。初期選択は「ブラウザ」です。設定やエージェントも複数開けます。アドレス欄に URL を入力すると、選択中のタブでページを表示します。タブ一覧のページ名の左には、サイトのファビコンを表示します。取得できない場合は地球儀を表示します。設定とエージェントもドラッグで並べ替えられます。フォルダの選択を確定すると元のタブを残して新しいタブが開きます。上段の余白をドラッグするとウィンドウが移動します。⌘, で「設定」を開き、「デザイン」→「デザインの変更」→「編集用フォルダ」から HTML と CSS で [タブやアドレス欄の配置](../docs/02-bridges/03-ui/README.md#タブとウィンドウの配置) を変更できます。

「設定」→「デザイン」の先頭で[テーマ](../docs/02-bridges/03-ui/README.md#表示モードと配色)を選び、その下で表示モードと配色を調整できます。初期テーマは「ガルガンチュア」です。表示モードは「システム」（初期値）、「ナイトモード」、「ライトモード」から選べます。通常プロフィールごとに `appearance` に選択を保存し、ライト・ナイトの各 3 色を `palette.css` で編集・共有できます。未編集の標準ホームにも選択した配色を反映します。ホームの正本や閲覧先のページは変更しません。

外枠、エージェント、フォルダ、設定の 4 画面の HTML と CSS は、通常プロフィールごとに `Profiles/<UUID>/Designs` に保存します。「設定」→「デザイン」で配色の変更や ZIP の読み込み・書き出しができます。「プレビュー」で現在のデザインを選択中の配色と表示モードで確認できます。下書きはアプリの「デザイン」メニューの「編集用フォルダから読み込む」で開きます。上部の「コンポーネント」で[部品の見本](../docs/02-bridges/03-ui/README.md#デザインを変更する)を操作できます。見本での変更は保存されません。アプリの `Contents/SharedSupport/bin/gargantua-design` からも [変更を提案](../docs/02-bridges/03-ui/README.md#cli-と-mcp)できます。⌘⌥P で候補を確認し、⌘⌥R で標準に戻せます。

通常プロフィールではヘッダーと設定一覧の対象選択欄にアバターを表示します。「設定」→「プロフィール」では、左の丸いプレビューを見ながら右の「色」「画像」を切り替えられます。色を選ぶと自動で保存されます。「画像を選択…」で画像を選ぶと[編集画面](../docs/02-bridges/03-ui/README.md#設定タブ内の移動)が自動で開きます。ドラッグと拡大・縮小で円の内側を調整し、「完了」で保存します。「キャンセル」か Esc で閉じると以前のアバターが残ります。保存済みの画像は元画像か丸いプレビューを押すと再編集できます。[元画像のコピーと調整値](../docs/04-data/README.md#所有者と保存範囲)はこの Mac に残り、再起動やプロフィールの切り替え後も同じ範囲で編集を続けられます。以前のバージョンで設定した画像は、元のファイルを一度選び直してください。

「設定」の右端でアバター付きのプロフィール名（初期選択）と「グローバル」を切り替えます。選んだ対象の項目が縦 1 列に並び、「閲覧エンジン」や「権限」などを[同じ設定タブ内で開きます](../docs/02-bridges/03-ui/README.md#設定タブ内の移動)。「設定に戻る」で同じ対象の一覧へ移動できます。ツールバーの「戻る」「進む」は設定タブ内の移動をたどります。設定タブを閉じると、この履歴を破棄します。

「設定」→「履歴とダウンロード」では、カードの上で「履歴」と「ダウンロード」を切り替えます。⌘Y で「履歴」、⌘J で「ダウンロード」を直接開けます。「ブックマーク」は「一覧」から開きます。「一覧」からブックマークの追加やフォルダの作成ができます。「設定」では保存先を変更できます。保存後は保存先の一覧に戻ります。

「設定」→「[データベース](../docs/04-data/01-database/README.md)」では、カードの上にある「表示形式」で「ER図」と「テキスト」を切り替えます。「テキスト」には「テーブルの定義」と「リレーション」が並びます。初期表示の「ER図」でテーブルを選び、「定義を表示」を押すと、そのテーブルの列と CREATE 文を確認できます。

設定一覧と全 18 ページは Tauri の同じ Settings WebView で表示し、[HTML と CSS で編集](../docs/02-bridges/03-ui/README.md#設定ページの配置と装飾)できます。[DesktopSettings](Sources/GargantuaApp/DesktopSettings.swift) が各機能の設定値と操作を画面に渡します。ヘッダーの名前を押すと「グローバル」→「プロフィールの管理」が開きます。

「プロフィール一覧」で名前をクリックすると、その行で名前を編集できます。Enter で確定し、Esc で取り消します。ほかのプロフィールも開かずに名前を変更できます。

一覧の末尾で「プロフィールを追加」を押し、空の行に名前と閲覧エンジンを入力します。「確定」または Enter でその行を保存し、管理画面にとどまります。「取消」または Esc で入力を破棄できます。各行の右側で「開く」「削除」の隣にある閲覧エンジンを選ぶと、そのプロフィールで次に開く新しいタブから反映されます。プライベート閲覧は独立したカードから開きます。「削除」を押すと対象を確認するシートが開きます。使用中のプロフィールを削除すると選択画面に戻ります。ほかのプロフィールを削除した場合は使用中の画面を維持します。

拡張機能パッケージの取り込みと全体のアンインストール、ワークスペースエディタの実行ファイルの選択も「グローバル」で行います。起動時や外部リンクのプロフィール選択、アドレス欄、認証情報の入力、実行承認、ファイル選択は SwiftUI / AppKit が担当します。プライベートではファイル表示の設定だけを開けます。従来の UI で起動するときは `--native-ui` または `GARGANTUA_UI=native` を指定します。

標準エンジンを利用できない構成では、新規タブで今回だけ使うエンジンを選べます。保存していたタブや標準設定を変更しません。切り替えの読み込み中は「切替を中止」で元の画面を維持できます。30 秒以内に候補の読み込みが完了しない場合も元の画面に留まります。

## ローカルファイル

⌘L でアドレス欄にパスを入力します。フォルダの「親フォルダ」または ⌘↑ で親に移動できます。「設定」→「グローバル」→「ローカルファイル」の「隠しファイルを表示」で表示を切り替えます。プライベートタブではこの項目だけが表示されます。Finder での表示やパスのコピーは一覧とプレビューの右クリックメニューから選べます。

[iPhone・iPad と共通の処理](Sources/GargantuaFiles/) がパス、メモリ内の移動履歴、一覧、下部のパンくずを扱います。[Mac の表示](Sources/GargantuaApp/LocalFileBrowserView.swift) は AppKit のテキスト表示と Quick Look を使います。

## クラウド同期

「設定 → グローバル → クラウド同期」で有効にします。[Apple 共通の UI と同期処理](Sources/GargantuaSync/) は、iCloud Drive、OS の同期フォルダ、HTTPS WebDAV を組み合わせて使えます。初期状態では同期はオフです。クラウド同期をオンにして「QRコードを表示」から端末を追加します。キーと WebDAV のパスワードはキーチェーンで管理します。ホームの共有は別にオンにします。[操作手順と対象データ](../docs/04-data/04-handoff/README.md)を確認してください。

[外部操作（ファイル・エージェント）](Sources/GargantuaSync/DeviceSettings.swift) で確認コードを照合します。「自分の端末として登録…」でホーム内の読み書きと有効なエージェントの操作を次回起動後も許可できます。「一時共有…」では終了までの間、フォルダ単位またはホーム全体で読み取りのみ・読み書きを選べます。読み書きには名前変更・移動・Mac のゴミ箱への移動も含まれます。[接続と共有の手順](../docs/04-data/04-handoff/README.md) を参照してください。

- フォルダ選択なしで iPhone・iPad と同期する開発時は `Gargantua iCloud Development` を使います。アプリ専用の同期ファイルはコンテナ内の `Sync/` に保存します。
- 自動で専用コンテナを使うには、[Apple の iCloud 設定](https://developer.apple.com/documentation/xcode/configuring-icloud-services)で Mac と iOS の App ID に同じ `iCloud.org.gargantua.browser` と iCloud Documents を割り当てます。キーは端末内のキーチェーンで保管します。 [権限ファイル](Packaging/Gargantua.iCloud.entitlements) を許可するプロビジョニングが必要です。
- 署名可能な開発用チームを既存のローカル署名設定に指定します。専用の `iCloudDebug` 構成が権限ファイルと `GARGANTUA_ICLOUD_CONTAINER` を設定します。同期先は自動で選択されます。端末の登録には Mac の「クラウド同期 → 端末ごとの同期キー → QRコードを表示」を使います。端末名と確認コードを照合して承認します。登録済みの端末の「キーを削除」は同期をオフにした状態でも使えます。
- 通常のプレビュー版と `Gargantua Signed Development` はコンテナ権限を要求しません。新規設定では既存の個人用 iCloud Drive を確認できる場合に限り、直下の「Gargantua Sync」を自動で用意します。iPhone・iPad は「別の同期先を使う」でこのフォルダを選び、Mac の QRコードを読み取ります。既存の同期先やアカウントが利用できなくなっても別の場所に切り替えません。

`swift test --filter GargantuaSyncTests` はテスト用のキーストア、一時フォルダと模擬 WebDAV を使います。先に `make rust` で最新のコアを用意してください。

## エージェントタブ

通常プロフィールで ⇧⌘J を押すとエージェントタブを開きます。「エージェント設定」から [プロジェクトやモデルの管理ページ](Sources/GargantuaSync/DesktopProviderSettings.swift) を開けます。「設定 → グローバル → [エージェントハーネス](Sources/GargantuaSync/DesktopProviderSettings.swift)」で Codex・Grok Build・OpenCode のうち使いたいものを有効にし、導入、接続設定、更新を行います。初期状態はすべてオフです。実行ファイルを個別に選択できます。[モデルと会話の設定](Sources/GargantuaSync/ProviderModels.swift) は CLI の候補と対応項目から選びます。OpenCode の[モデル選択](Sources/GargantuaSync/DesktopProviderSettings.swift)は提供元とモデル名を併記します。[接続先](Sources/GargantuaSync/OpenCodeConnections.swift)には設定済みの提供元を表示し、「接続先を追加」から名前や ID で検索できます。料金にかかわらず、モデルごとに既定値と表示を設定できます。[Mac の登録画面](Sources/GargantuaSync/ProviderKeyView.swift)で利用条件に同意して本人のキーを OpenCode に渡します。OAuth や追加設定が必要な場合は OpenCode で認証し、「再確認」を押します。表示するモデルと新しい会話の既定値はこの Mac の全プロフィールで共通です。自動検出では `~/.local/bin`、`~/.grok/bin`、`~/.opencode/bin`、Homebrew などを調べます。アプリ起動時に `GARGANTUA_CODEX`、`GARGANTUA_GROK`、`GARGANTUA_OPENCODE` で各実行ファイル、`CODEX_HOME` と `GROK_HOME` で各設定ディレクトリを絶対パスで指定できます。ブラウザのヘルパーはシェル設定ファイルを読み込みません。[利用手順と権限](../docs/05-integrations/04-agents/README.md) を参照してください。

## ビルドとテスト

```sh
cd macOS
make build
make test
swift run GargantuaBrowser
```

SwiftPM を直接使う場合は先に `make rust` を実行します。`make cef-lifecycle` は隔離した CEF ホストで描画と保存、`make native-probe` は WebKit と CEF の往復、転送やタイムアウトによる切り替え中止、手動取消、元タブからの移動、タイトル変更、POST 後の再送防止、別エンジンの一時選択、プライベート終了、CEF Renderer と Rust 子プロセスの復帰を確認します。両方とも `make quality` に含まれます。

### CPU 別のアプリと同梱サービスの確認

CEF は CPU 別に配布されるため、1 つのアプリ内で Swift、Rust、CEF とその子プロセスの CPU を揃えます。既定ではビルドした Mac の CPU を使います。Apple Silicon で Intel 向けも作る場合の例です。

```sh
rustup target add x86_64-apple-darwin
GARGANTUA_ARCH=x86_64 make app OUTPUT="$PWD/.build/intel"
./scripts/verify-xcode-app.sh .build/intel/Gargantua.app preview
python3 -B scripts/test-packaged-services.py .build/intel/Gargantua.app
GARGANTUA_ARCH=x86_64 make cef-lifecycle native-probe
```

実行試験には対象 CPU を実行できる環境が必要です。`test-packaged-services.py` は専用の一時領域で CLI と読み取り専用 MCP の結果を照合し、再起動後もプロフィールの ID が変わらないことを検査します。ヘルパーのない不完全なアプリからは開発用バイナリに切り替えず、起動を中断します。

### 両 CPU 共通の検証用 ZIP

```sh
rustup target add aarch64-apple-darwin x86_64-apple-darwin
make universal-preview
```

`.build/universal/Gargantua-macOS-universal-preview.zip` に 1 つのアプリが入ります。[組み立てスクリプト](scripts/package-universal.py) が各 CPU の Release ビルドを検査し、本体・Rust サービス・CEF・子プロセス・CLI・MCP を Universal Binary にまとめます。V8 の起動データと WebUI のキャッシュは CPU 別に両方を同梱し、その他の資源の内容やリンク先が異なる場合は処理を中止します。ZIP を展開して各バイナリの CPU、署名、同梱サービスの起動を確認してから出力を置き換えます。配布署名と公証は含みません。

展開したアプリを使って実エンジンの試験をするには、次のコマンドでアプリのパスを指定します。元のアプリを変更せず、テスト用の一時領域で同梱されたエンジンと Rust サービスを起動します。Intel 版の実行には Intel Mac または Rosetta が必要です。

```sh
python3 -B scripts/test-apple-engines.py --app /path/to/Gargantua.app
GARGANTUA_ARCH=x86_64 python3 -B scripts/test-apple-engines.py --app /path/to/Gargantua.app
```

### Xcode Application target

`Gargantua.xcodeproj`はXcodeGenで生成済みです。Xcodeでprojectを開いて共有scheme `Gargantua`を選ぶと、証明書を必要としないad-hoc previewのCmd+B／Cmd+Rを利用できます。共有scheme `Gargantua Signed Development`は、安定したApple Development署名用です。

```sh
make xcodegen-check
make xcode-build
open DerivedData/Build/Products/Debug/Gargantua.app
```

Apple Development署名では、repository rootにGit管理外の次のファイルを用意します。`.env`と`.p12`は秘密情報としてmode `600`にし、証明書の個人名、Team ID、hash、passwordをcommitしません。

```text
.env
.env.d/MAC_APP_DEVELOPMENT_CERTIFICATE.p12
```

`.env`には次の変数を設定します。`MAC_APP_DEVELOPMENT_CERTIFICATE_BASE64`は将来のCI向けで、ローカルの`.p12`を使う場合は空のままにします。

```sh
MAC_APP_DEVELOPMENT_CERTIFICATE_PATH=".env.d/MAC_APP_DEVELOPMENT_CERTIFICATE.p12"
MAC_APP_DEVELOPMENT_CERTIFICATE_BASE64=""
MAC_APP_DEVELOPMENT_CERTIFICATE_PASSWORD="..."
MAC_APP_DEVELOPMENT_IDENTITY="Apple Development"
MAC_APP_DEVELOPMENT_TEAM_ID="..."
```

完全なCEF bundleとXcode App targetは、それぞれ次で署名・検証できます。コマンドは`.p12`を一時Keychainへimportし、main app、CEF Framework、bridge、全Helperを同じidentityで署名してから、一時Keychainと検索listを復元します。

```sh
make development-app
open .build/development-app/Gargantua.app

make xcode-development-build
open DerivedData/Build/Products/SignedDebug/Gargantua.app
```

Xcode GUIで`Gargantua Signed Development`を直接Cmd+Rする場合は、Apple Development identityをlogin Keychainへ事前にimportし、`make development-signing-config`でGit管理外の`Config/Signing.local.xcconfig`を生成します。既存のad-hoc Keychain itemを引き継ぐ初回だけは、macOSの確認で新しい安定した署名主体を明示的に許可する必要があります。

`project.yml`を唯一の正本とし、生成された`.pbxproj`やschemeは直接編集しません。source/resource/package product、Info.plist、entitlements、build settingを変更した後は`make xcodegen`を実行し、作業終了前に必ず`make xcodegen-check`を通します。`make quality`はこのfreshness checkに加えてSwiftPMのwarnings-as-errors build/testとXcode App buildを実行します。

Xcode targetと`make app`の既定previewは、任意の開発者環境でad-hoc署名＋Hardened Runtimeのnative CEFを同じ構成で起動します。Team IDを持たない個別署名ではmain app、CEF bridge/framework、Helperをsame-Teamとして検証できないため、preview専用entitlementだけLibrary Validationを無効化します。`SignedDebug`／`make development-app`は全nested codeを同じApple Development identityで署名し、この例外を使わずLibrary Validationを維持します。Developer ID配布buildも同じ境界を使用します。分割Debug Dylibは生成しません。

XcodeGenは`.xcodegen-version`でexact pinし、公式release archiveのSHA-256を検証して`.build/tools/xcodegen`へ自動取得します。更新時はversion、checksum、`project.yml`のminimum version、生成済み`Gargantua.xcodeproj`を同じ変更に含めます。

初回起動時に `~/Library/Application Support/Gargantua-v2` に SQLite DB とプロフィール別ストレージを作成します。旧 DB は移行しません。プライベートウィンドウは ⌘⇧N で開けます。外部 URL は、明示的な既定プロフィールまたは URL ルールがない限りプロフィール選択シートを経由します。

設定画面ではプロフィール／URL rule、dashboard assetと権限、bookmark・history・download、site media権限、workspace/OpenVSCode、三形式extension、Automation endpointを共通管理できます。dashboardはWebKit固有の内部ページではなく、`index.html`を含むHTML/CSS/JavaScript directoryをprofile専用revisionへ取り込み、選択したWebKit/Chromiumで描画します。renderer storageは通常閲覧profileから分離し、Coreと履歴には`gargantua-dashboard:`の論理URLだけを保持します。検索時は同じengineの通常profile sessionへ移り、local dataやworkspaceへは両engine共通の許可済みbridge APIだけでアクセスします。

標準の共通 UI では `gargantua://dashboard` でランチャー、`gargantua://settings` で設定一覧を開きます。個別の設定ページには `gargantua://settings/profile`（現在のプロフィール）、`gargantua://settings/profiles`（プロフィールの管理）、`gargantua://settings/design`、`gargantua://settings/browser` などの URL があります。ランチャーと設定はアドレス欄と macOS のカスタム URL スキームの両方から開けます。`gargantua://agents` はアドレス欄で入力したときにエージェントを開き、外部アプリからの呼び出しは受け付けません。プロフィールUUIDやloopback transportを含むrenderer用URLはアドレス欄へ公開しません。

CLI / MCP / ローカルサーバーはそれぞれ独立した実行ファイルです。

```sh
make rust
swift run gargantua-agent-server
swift run gargantua profile list
swift run gargantua-mcp
```

アプリ本体もrandom loopback portでlocalhost serverを起動します。standalone serverはアプリを起動しないagent-only運用向けで、アプリとは別のdata rootを所有します。CLI/MCPは通常、owner-only discovery fileからアプリのendpoint、instance ID、同じディレクトリのtoken fileを自動解決します。standaloneへは起動時に出力される`endpoint`、`instanceID`、`tokenFile`を明示して接続し、別data rootへの誤接続を防ぎます。開発用token fileはowner-only (`0600`) です。MCPには別のread-only tokenを使い、mutating toolは既定で公開しません。署名配布版ではKeychain-backed token brokerへ置換する境界を維持しています。

XcodeのApp targetと`make app`は、UI 本体、Rust サービス、dashboard 資源、固定・検証済み CEF Framework、Objective-C++ bridge、5種類のHelper appを含む同じnative Chromium buildを生成します。外部Chromeやheadless screenshot surfaceは使用しません。CEFのKeychain service名は埋め込み時にGargantua専用名へ同長置換し、更新でmarkerが変わればbuildを停止します。nested codeを個別署名した後にouter appを署名し、Hardened Runtimeを維持します。Library Validationの例外はTeam IDのないローカルpreviewに限定し、Apple Development／Developer ID buildでは同一identityによる検証を維持します。Universal 版の Developer ID 署名と公証、App Sandbox の適用範囲は配布release pipelineの残るgateです。

詳細な境界、脅威モデル、CEF/OpenVSCode Server の統合方針は [Documentation](Documentation/) を参照してください。

## Workspace

native UIのファイル選択結果は `GargantuaRuntime.registerUserSelectedWorkspace` へ渡し、profile単位のsecurity-scoped bookmark、root device/inode identity、操作permission、表示名としてowner-onlyに永続化します。file tree、read/write、search、unified diffはroot directory FDから`openat(O_NOFOLLOW)`で辿り、symlink差替え、hardlink、cross-device mount、duplicate ID rebindをWorkspace Brokerで拒否します。allowlist terminalは明示的なfull-authority developer grantとして別に管理します。CLIでは次のように明示登録できます。

```sh
swift run gargantua workspace register /absolute/project --profile <profile-uuid> --permissions list,read,search,write
swift run gargantua workspace roots --profile <profile-uuid>
swift run gargantua workspace tree src --workspace <workspace-id>
```

OpenVSCode Serverは自動download・PATH探索を行いません。native hostが検証済み実行ファイルを `configureWorkspaceEditor(executable:expectedSHA256:)` で明示設定した場合だけ、workspaceごとのloopback/token付き子processを起動できます。token値はprocess引数に置かず、profile-privateな`0600` token fileで渡します。automation/MCPにはopaque session IDだけを返し、接続endpointとtokenは専用internal tabを構築するnative UIにだけ返します。

## Extension

共通managerはChromium `manifest.json`、WebKit WebExtension `manifest.json`、`gargantua-extension.json`を検証し、managed storageへ取り込みます。enable状態、engine、全10種類のGargantua権限はprofileごとに保存され、updateで要求権限が増えた場合は停止して再同意を要求します。現在のadapterがformat固有loader capabilityを公開しない場合は、別形式へ変換せず互換性理由を表示します。
