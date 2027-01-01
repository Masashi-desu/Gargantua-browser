# Gargantuaへのコントリビューション

共通コアは [Rust ワークスペース](core/README.md) にあります。変更時はルートで `cargo fmt --all --check`、`cargo test --locked --workspace`、`cargo clippy --locked --workspace --all-targets -- -D warnings` を実行します。制御仕様の変更は Rust、Swift、Kotlin、CEF ホストで同じ要求と結果を扱えることを確認します。

| 対象 | 検証手順 |
|---|---|
| 設計資料 | ルートで `npm ci` と `npm run test:doc` |
| [iPhone と iPad](iOS/README.md) | `iOS/` で `make check`、`make device`、`make test-devices` |
| [Android](android/README.md) | `android/` で `./gradlew :app:assembleDebug :app:assembleDebugAndroidTest :app:lintDebug :app:bundleRelease`、`python3 scripts/verify-packages.py`、`./scripts/test-devices.sh` |
| [Linux と Windows](desktop/README.md) | CMake ビルドとインストール、`desktop/tests/verify.py`、専用環境での起動試験 |
| [macOS](macOS/README.md) | 下記の XcodeGen チェックと `make quality` |

エンジンの固定版を変更する場合は [更新候補の確認手順](tools/engines/README.md) を参照してください。端末別の CI は [.github/workflows/](.github/workflows/) にあります。試験には一時的なデータディレクトリを使ってください。

PC 版の [共通 UI](docs/02-bridges/03-ui/README.md) は `desktop/ui` に独立した Cargo ワークスペースを持ちます。OS の WebView 依存をモバイルに取り込まないためです。変更時は同ディレクトリで `cargo fmt --check`、`cargo test --locked`、`cargo clippy --locked --all-targets -- -D warnings` を実行します。Linux では [WebKitGTK などの開発パッケージ](desktop/README.md#linux) が必要です。

## PC 版 UI の変更とレビュー

macOS・Windows・Linux の画面を改修・追加するときは、[PC 版 UI の共通化規約](docs/02-bridges/03-ui/README.md#pc-版-ui-の共通化規約)に従います。入口から遷移先まで、次の点を設計時とレビュー時に確認してください。

1. **役割と層**　各部品を役割で命名し、[Overlay・Controls・Content のどの層](docs/02-bridges/03-ui/README.md#表示の3層構造)に属するかを決めます。位置や配色を変えても操作対象、キーボード操作、読み上げ名が保たれることを確認します。
2. **共通化の範囲**　通常の画面と遷移先は [共通テンプレート](desktop/ui/templates/)を使います。OS 固有の項目は利用可能な機能に応じて出し分けます。ネイティブの処理を追加する場合は、共通側との境界、必要な理由と未対応 OS での動作を説明します。
3. **カスタムとの互換性**　部品の追加・変更時は [部品定義](desktop/ui/src/layout.rs)、標準 HTML・CSS、[操作の検査](desktop/ui/src/protocol.rs)、[プレビュー](desktop/ui/src/host/review.rs)、[CLI・MCP](desktop/ui/src/cli.rs) と [部品一覧](docs/02-bridges/03-ui/README.md#編集できる部品)の整合を取ります。旧デザインでの表示と標準への復帰も確認します。
4. **検証**　[PC の共通 UI の適合試験](docs/06-verification/README.md#pc-の共通-ui)から変更に関わるケースを選び、標準とカスタムの両方で確認します。OS ごとにビルド、操作確認、未確認の範囲を分けて報告します。

## 仕様とドキュメントの更新

仕様の追加・変更・廃止は、**該当する設計資料と検証手順を同じ変更で更新して完了**とします。対象は UI、初期値、対応端末、権限、保存・同期、外部連携、内部 API、上限やエラー処理など、利用者や呼び出し元から見える振る舞いです。実装と説明の不一致はレビュー時に解消します。

1. [設計ドキュメント](docs/README.md)から主な説明を置くページを決めます。操作手順、実行できる端末、前提条件、失敗時の復旧方法のうち変更があるものを記載します。未実装・未検証の範囲を区別し、廃止した仕様や旧手順は取り除きます。
2. 影響する[ブリッジ仕様](docs/02-bridges/README.md)、[権限](docs/01-core/03-permissions/README.md)、[保存範囲](docs/04-data/README.md)、[適合試験](docs/06-verification/README.md)を更新します。入口となるルート・各 OS の README や製品紹介からは、詳しい説明のあるページにリンクします。重複した説明や移動前のリンクを残さないようにします。
3. 新規ページは該当する章の `NN-name/README.md` に作成します。タイトルは先頭の `#`、主な項目は `##`、詳細は `###` にします。既存の親ページから相対リンクを張り、アーキテクチャ図とシーケンス図を用意します。各 SVG の `title`、`desc`、代替テキスト、本文で役割と処理順を説明し、経路が変わったら図も更新します。[エージェントタブ](docs/05-integrations/04-agents/README.md)が例です。
4. ルートで初回に `npm ci`、変更後に `npm run test:doc` を実行します。図や[共通の配色](tools/docs/style.css)を変更した場合は、検査前に `npm run docs:diagrams` を実行し、更新した SVG も含めます。目次・相互リンク・図に加え、エージェントのメソッドや操作と実装の対応も検査します。確認可能な契約を増やす際にはテストも追加します。資料の表示や配信を変えた場合は `npm run test:pages` と `npm run build:pages` を実行し、PC・モバイル幅で両モードの表示を確認します。
5. 変更報告または PR に仕様の差分、更新したページ、実行した試験と残る未確認事項を書きます。振る舞いが変わらない内部整理など、更新不要の場合は理由を記します。レビューではテストだけでは判定できない手順や条件も実際の画面・処理と照合します。

以降は macOS のビルド、署名、プロジェクト更新の詳細です。

## 前提環境

- Rust stable（コアは 1.90 以上、PC 版は 1.92 以上）、Cargo と rustup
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

`make app`は Tauri の共通 UI、ネイティブホスト、CEF Framework、bridge、5種類のCEF Helper、CLI、MCP、standalone agentをまとめます。ad-hoc署名ではTeam IDが存在しないため、preview専用entitlementに限ってLibrary Validationの例外を使用します。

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

`make quality`は XcodeGen、Rust のテストと Clippy、CEF の構成と起動・終了、Swift の警告をエラーとするビルドとテスト、実エンジンの切り替え・障害復帰、ad-hoc Xcode アプリのビルドと署名、共通 UI と両エンジンの組み合わせを検証します。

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
