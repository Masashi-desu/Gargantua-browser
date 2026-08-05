# Gargantua for macOS

Gargantua は、WebKit と Chromium をプロフィール／タブ単位で選べる、ローカルファーストのマルチエンジンブラウザです。このディレクトリは macOS 向けの初期実装で、共有可能な Browser Core、データ、エンジン契約、外部操作 API と macOS 固有 UI を Swift Package の別ターゲットに分離しています。

## 必要環境

- macOS 14 以降
- Xcode 16 以降（Swift 6 toolchain）
- WebKit は OS 標準フレームワークを使用
- Chromium は exact version / SHA-256 を固定した CEF framework と Helper app を使用
- CEF archive の初回取得にはネットワーク接続が必要。通常の Swift build/test は CEF を取得しない

## ビルドとテスト

```sh
cd macOS
swift build
swift test
swift run GargantuaBrowser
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

初回起動時に Application Support 配下へ SQLite DB とプロフィール別ストレージを作成します。外部 URL は、明示的な既定プロフィールまたは URL ルールがない限りプロフィール選択シートを経由します。

設定画面ではプロフィール／URL rule、dashboard assetと権限、bookmark・history・download、site media権限、workspace/OpenVSCode、三形式extension、Automation endpointを共通管理できます。dashboardはWebKit固有の内部ページではなく、`index.html`を含むHTML/CSS/JavaScript directoryをprofile専用revisionへ取り込み、選択したWebKit/Chromiumで描画します。renderer storageは通常閲覧profileから分離し、Coreと履歴には`gargantua-dashboard:`の論理URLだけを保持します。検索時は同じengineの通常profile sessionへ移り、local dataやworkspaceへは両engine共通の許可済みbridge APIだけでアクセスします。

ユーザー向けの内部URLは`gargantua://dashboard`と`gargantua://settings/profile`です。アドレス欄への入力とmacOSのcustom URL schemeの両方から直接開けます。設定画面は選択項目に応じて`gargantua://settings/design`、`gargantua://settings/browser`のようなパスを表示します。`gargantua://settings`もプロフィール設定への互換aliasとして受け付けますが、表示は`/profile`付きの正規URLへ統一します。プロフィールUUIDやloopback transportを含むrenderer用URLはアドレス欄へ公開しません。

CLI / MCP / ローカルサーバーはそれぞれ独立した実行ファイルです。

```sh
swift run gargantua-agent-server
swift run gargantua profile list
swift run gargantua-mcp
```

アプリ本体もrandom loopback portでlocalhost serverを起動します。standalone serverはアプリを起動しないagent-only運用向けで、アプリとは別のdata rootを所有します。CLI/MCPは通常、owner-only discovery fileからアプリのendpoint、instance ID、同じディレクトリのtoken fileを自動解決します。standaloneへは起動時に出力される`endpoint`、`instanceID`、`tokenFile`を明示して接続し、別data rootへの誤接続を防ぎます。開発用token fileはowner-only (`0600`) です。MCPには別のread-only tokenを使い、mutating toolは既定で公開しません。署名配布版ではKeychain-backed token brokerへ置換する境界を維持しています。

XcodeのApp targetと`make app`は、UI本体、dashboard資源、固定・検証済みCEF Framework、Objective-C++ bridge、5種類のHelper appを含む同じnative Chromium buildを生成します。外部Chromeやheadless screenshot surfaceは使用しません。CEFのKeychain service名は埋め込み時にGargantua専用名へ同長置換し、更新でmarkerが変わればbuildを停止します。nested codeを個別署名した後にouter appを署名し、Hardened Runtimeを維持します。Library Validationの例外はTeam IDのないローカルpreviewに限定し、Apple Development／Developer ID buildでは同一identityによる検証を維持します。Developer ID / notarization、universal packaging、App Sandbox適用範囲は配布release pipelineの残るgateです。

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
