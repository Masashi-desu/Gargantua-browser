# Gargantuaへのコントリビューション

共通コアは [Rust ワークスペース](core/README.md) にあります。変更時はルートで `cargo fmt --all --check`、`cargo test --locked --workspace`、`cargo clippy --locked --workspace --all-targets -- -D warnings` を実行します。制御仕様の変更は Rust、Swift、Kotlin、CEF ホストで同じ要求と結果を扱えることを確認します。

| 対象 | 検証手順 |
|---|---|
| 設計資料 | ルートで `npm ci` と `npm run test:doc` |
| [iPhone と iPad](iOS/README.md) | `iOS/` で `make check`、`make device`、`make test-devices` |
| [Android](android/README.md) | `android/` で `./gradlew :app:assembleDebug :app:assembleDebugAndroidTest :app:lintDebug :app:bundleRelease`、`python3 scripts/verify-packages.py`、`./scripts/test-devices.sh` |
| [Linux と Windows](desktop/README.md) | CMake ビルドとインストール、`desktop/tests/verify.py`、専用環境での起動試験 |
| [macOS](macOS/README.md) | 下記の XcodeGen チェックと `make quality` |

エンジンの固定版を変更する場合は [更新候補の確認手順](tools/engines/README.md) を参照してください。端末別の CI は [.github/workflows/](.github/workflows/) にあります。試験には一時的なデータディレクトリを使ってください。以降は macOS のビルド、署名、プロジェクト更新の詳細です。

## 前提環境

- Rust stable（1.90 以上）、Cargo と rustup
- macOSとXcode
- Xcode Command Line Tools
- Git
- 初回のXcodeGen・CEF取得に必要なネットワーク接続

XcodeGenはrepositoryでversionとSHA-256を固定しており、必要な場合は`macOS/.build/tools`へ自動取得されます。Homebrew版XcodeGenを別途installする必要はありません。

すべてのコマンドは、特記がない限りrepository rootから`macOS`へ移動して実行します。

```sh
cd macOS
```

## 最初の確認

checkout後、生成済みXcode projectとSwift packageを確認します。

```sh
make xcodegen-check
make build
make test
```

`make build` と `make test` は Rust サービスを用意してから SwiftPM を実行します。native CEFを埋め込んだ`.app`が必要な場合は、後述するXcode buildまたはbundle buildを使用します。

## Build方法の選び方

| 目的 | コマンド | 署名 | 出力 |
|---|---|---|---|
| SwiftPMで素早くbuildする | `make build` | SwiftPM既定 | `.build/` |
| SwiftPM testを実行する | `make test` | 不要 | test result |
| Xcode App targetを確認する | `make xcode-build` | ad-hoc | `DerivedData/Build/Products/Debug/Gargantua.app` |
| CLI／MCPを含む完全bundleを作る | `make app` | ad-hoc | `.build/app/Gargantua.app` |
| 両 CPU 用の検証 ZIP を作る | `make universal-preview` | ad-hoc | `.build/universal/Gargantua-macOS-universal-preview.zip` |
| 安定署名のXcode Appを作る | `make xcode-development-build` | Apple Development | `DerivedData/Build/Products/SignedDebug/Gargantua.app` |
| 安定署名の完全bundleを作る | `make development-app` | Apple Development | `.build/development-app/Gargantua.app` |

証明書を持たない環境や通常のCIではad-hoc buildを使用できます。ChromiumのCookie暗号鍵を継続利用するローカル開発では、buildごとにKeychainのアクセス主体が変わらないApple Development buildを使用してください。

## ad-hoc preview

### Xcode App target

```sh
make xcode-build
open DerivedData/Build/Products/Debug/Gargantua.app
```

Xcode GUIでは`Gargantua.xcodeproj`を開き、共有scheme `Gargantua`を選択してCmd+B／Cmd+Rを実行します。

### 完全bundle

```sh
make app
open .build/app/Gargantua.app
```

`make app`はnative UI、CEF Framework、bridge、5種類のCEF Helper、CLI、MCP、standalone agentをまとめます。ad-hoc署名ではTeam IDが存在しないため、preview専用entitlementに限ってLibrary Validationの例外を使用します。

## Apple Development署名の初期設定

Apple Development buildでは、repository rootに次のGit管理外ファイルを用意します。

```text
.env
.env.d/MAC_APP_DEVELOPMENT_CERTIFICATE.p12
```

`.p12`には秘密鍵が含まれます。`.env`、`.env.d/`、生成される`macOS/Config/Signing.local.xcconfig`は`.gitignore`対象です。permissionは次のように制限してください。

```sh
chmod 600 .env
chmod 600 .env.d/MAC_APP_DEVELOPMENT_CERTIFICATE.p12
```

repository rootの`.env`へ次を設定します。

```sh
MAC_APP_DEVELOPMENT_CERTIFICATE_PATH=".env.d/MAC_APP_DEVELOPMENT_CERTIFICATE.p12"
MAC_APP_DEVELOPMENT_CERTIFICATE_BASE64=""
MAC_APP_DEVELOPMENT_CERTIFICATE_PASSWORD="p12のexport password"
MAC_APP_DEVELOPMENT_IDENTITY="Apple Development"
MAC_APP_DEVELOPMENT_TEAM_ID="10文字のTeam ID"
```

`MAC_APP_DEVELOPMENT_CERTIFICATE_BASE64`は将来のCI用です。ローカルの`.p12`を使う場合は空にします。証明書の個人名、Team ID、certificate hash、password、`.p12`をcommitしないでください。

Xcode用のlocal xcconfigを生成します。

```sh
cd macOS
make development-signing-config
```

このコマンドは`Config/Signing.local.xcconfig`をmode `600`で生成します。repositoryで管理する`Config/Signing.xcconfig`には個人のTeam IDを保存しません。

## Apple Development build

### 完全bundle

```sh
cd macOS
make development-app
open .build/development-app/Gargantua.app
```

### Xcode App target

```sh
cd macOS
make xcode-development-build
open DerivedData/Build/Products/SignedDebug/Gargantua.app
```

これらのコマンドは`.p12`を一時Keychainへimportし、次のすべてを同じApple Development identityで署名します。

- Gargantua.app
- Chromium Embedded Framework
- `libGargantuaCEFBridge.dylib`
- 5種類のCEF Helper app
- 完全bundleに含まれるCLI、MCP、standalone agent

build完了後は元のKeychain検索listを復元し、一時Keychainを削除します。main appと通常HelperではLibrary Validationを維持し、RendererだけにJIT entitlementを付与します。

### Xcode GUIからCmd+Rする

Xcode GUIはrepository rootの`.env`や`.p12`を直接読みません。次を事前に行います。

1. `.p12`をKeychain Accessでlogin Keychainへimportする。
2. `make development-signing-config`を実行する。
3. `Gargantua.xcodeproj`を開く。
4. 共有scheme `Gargantua Signed Development`を選択する。
5. Cmd+B／Cmd+Rを実行する。

CLI buildの一時Keychain経路はlogin Keychainへ証明書を残しません。Xcode GUIから継続的にbuildする場合だけ、login Keychainへの明示的なimportが必要です。

## Keychain確認について

ad-hoc buildが作成した既存の`Gargantua Browser Key`をApple Development buildで初めて読むときは、macOSが一度だけアクセス確認を表示することがあります。既存Cookieやログイン状態を維持する場合は、内容を確認して新しい安定署名のアクセスを明示的に許可してください。

ダイアログをAccessibility、AppleScript、Computer Useなどで自動操作しないでください。Keychain itemやChromium profileを削除すると、Cookie、ログイン状態、暗号化済みデータを利用できなくなる可能性があります。

Apple Development buildを再buildするたびに確認が出る場合は、次を確認します。

- `Gargantua`ではなく`Gargantua Signed Development` schemeを使っているか
- `make app`ではなく`make development-app`を使っているか
- `.env`のTeam IDと`.p12`のTeam IDが一致しているか
- Bundle ID `org.gargantua.browser`を変更していないか
- app本体とCEF nested codeが同じidentityで署名されているか

## Xcode projectを変更するとき

`macOS/project.yml`が`macOS/Gargantua.xcodeproj`の唯一の正本です。生成された`.pbxproj`や共有schemeを直接編集しないでください。

app source、resource、package product、build setting、Info.plist、entitlement、XcodeGen入力を変更した場合は、次を実行します。

```sh
cd macOS
make xcodegen
make xcodegen-check
```

変更には`project.yml`、生成された`Gargantua.xcodeproj`、共有schemeをまとめて含めます。`xcuserdata`、DerivedData、download済みXcodeGen cache、`.env`、`.p12`、`Signing.local.xcconfig`は含めません。

## 変更後の検証

ドキュメントだけの変更でも、終了前に生成projectの整合性を確認します。

```sh
cd macOS
make xcodegen-check
```

コードまたはbuild scriptを変更した場合の最終gateは次です。

```sh
cd macOS
make quality
```

署名構成を変更した場合は、追加で両方のApple Development buildを実行します。

```sh
make development-app
make xcode-development-build
```

`make quality`は XcodeGen、Rust のテストと Clippy、CEF の構成と起動・終了、Swift の警告をエラーとするビルドとテスト、実エンジンの切り替え・障害復帰、ad-hoc Xcode アプリのビルドと署名を検証します。

## よくあるエラー

### `Gargantua.xcodeproj is stale`

`make xcodegen`を実行し、生成projectと共有schemeを変更へ含めます。

### `.p12 could not be imported`

`.env`の`MAC_APP_DEVELOPMENT_CERTIFICATE_PASSWORD`、`.p12`のpath、file permissionを確認します。

### `Team ID does not match`

`.env`の`MAC_APP_DEVELOPMENT_TEAM_ID`が、`.p12`に含まれるApple Development証明書のTeam IDと一致しているか確認します。

### Xcode GUIで署名identityが見つからない

Apple Development証明書と対応する秘密鍵がlogin Keychainに存在することをKeychain Accessで確認し、`make development-signing-config`を再実行します。

### 証明書を持たない環境でbuildしたい

共有scheme `Gargantua`、`make xcode-build`、または`make app`のad-hoc previewを使用します。testや通常CIのためにApple Development secretを要求しない構成を維持してください。
