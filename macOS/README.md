# Gargantua for macOS

macOS 版は SwiftUI / AppKit の UI で、WebKit と Chromium をプロフィールやタブごとに選べます。ブラウザの状態と SQLite の更新は [共通 Rust コア](../core/README.md) が所有し、Swift から署名済みの専用子プロセスに要求します。Swift パッケージの `GargantuaCore` と `GargantuaData` は型付きクライアントです。WKWebView は OS、Chromium は同梱 CEF で更新します。

## 必要環境

- macOS 14 以降
- Rust stable（1.90 以上）、Cargo と rustup
- Xcode 16 以降（Swift 6 toolchain）
- WebKit は OS 標準フレームワークを使用
- Chromium は exact version / SHA-256 を固定した CEF framework と Helper app を使用
- CEF archive の初回取得にはネットワーク接続が必要。通常の Swift build/test は CEF を取得しない

標準エンジンを利用できない構成では、新規タブで今回だけ使うエンジンを選べます。保存していたタブや標準設定を変更しません。切り替えの読み込み中は「切替を中止」で元の画面を維持できます。30 秒以内に候補の読み込みが完了しない場合も元の画面に留まります。

## クラウド同期

「設定 → グローバル → クラウド同期」で有効にします。[Apple 共通の UI と同期処理](Sources/GargantuaSync/) は、iCloud Drive、OS の同期フォルダ、HTTPS WebDAV を組み合わせて使えます。初期状態では iCloud Drive が選択され、送受信はオフです。キーと WebDAV のパスワードはキーチェーンで管理します。ホームの共有は別にオンにします。[操作手順と対象データ](../docs/04-data/04-handoff/README.md)を確認してください。

- 通常のプレビュー版と `Gargantua Signed Development` は追加のクラウド権限を必要としません。初回に iCloud Drive の専用フォルダを選び、別端末では同じフォルダと同期キーを使います。
- 自動で専用コンテナを使うには、[Apple の iCloud 設定](https://developer.apple.com/documentation/xcode/configuring-icloud-services)で Mac と iOS の App ID に同じ `iCloud.org.gargantua.browser` と iCloud Documents を割り当てます。[共有のキーチェーンアクセスグループ](https://developer.apple.com/documentation/security/ksecattraccessgroup)は `$(AppIdentifierPrefix)org.gargantua.browser.sync` です。同じ署名プレフィックスで [権限ファイル](Packaging/Gargantua.iCloud.entitlements) を許可するプロビジョニングが必要です。
- 署名可能な開発用チームを既存のローカル署名設定に指定し、Xcode では `Gargantua iCloud Development` スキームを使います。専用の `iCloudDebug` 構成が権限ファイルと `GARGANTUA_ICLOUD_CONTAINER` を設定します。iCloud キーチェーンの共有を利用できれば参加済み端末のキーを取得できます。利用できない場合は手動で入力できます。

`swift test --filter GargantuaSyncTests` はテスト用のキーストア、一時フォルダと模擬 WebDAV を使います。先に `make rust` で最新のコアを用意してください。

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

ユーザー向けの内部URLは`gargantua://dashboard`と`gargantua://settings/profile`です。アドレス欄への入力とmacOSのcustom URL schemeの両方から直接開けます。設定画面は選択項目に応じて`gargantua://settings/design`、`gargantua://settings/browser`のようなパスを表示します。`gargantua://settings`もプロフィール設定への互換aliasとして受け付けますが、表示は`/profile`付きの正規URLへ統一します。プロフィールUUIDやloopback transportを含むrenderer用URLはアドレス欄へ公開しません。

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
