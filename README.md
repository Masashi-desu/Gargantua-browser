# Gargantua Browser

Gargantua は、プロフィール／タブごとに描画エンジンを選べるローカルファーストのマルチエンジンブラウザです。初期実装は [`macOS/`](macOS/) にあり、WebKitは`WKWebView`、Chromeはnative child `NSView`を埋め込むCEFとして動作します。外部Chrome、headless screenshot surface、CDP sidecarは使用しません。

ローカルbuild、Apple Development署名、Xcode scheme、変更後の検証手順は[`CONTRIBUTING.md`](CONTRIBUTING.md)にまとめています。

```sh
cd macOS
swift build
swift test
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

証明書を必要としないad-hoc署名のnative CEF preview `.app` は次で組み立てられます（Developer ID配布・notarization・universal packagingはrelease gateです）。

```sh
cd macOS
make app
open .build/app/Gargantua.app
```

安定したKeychainアクセス主体を持つローカル開発版は、repository rootの`.env`と`.env.d/MAC_APP_DEVELOPMENT_CERTIFICATE.p12`を設定したうえで`make development-app`を使用します。Xcode向けには共有scheme `Gargantua Signed Development`を用意しています。詳細は[`macOS/README.md`](macOS/README.md)を参照してください。

XcodeのApp targetはUI本体、dashboard資源、固定・検証済みCEF framework、Objective-C++ bridge、CEF Helper appsをビルドします。CLI／MCP／standalone agentも同梱した完全なpreview bundleが必要な場合は、`make app`の成果物を使用してください。

## リポジトリ境界

```text
macOS/
  Sources/GargantuaCore             OS/engine非依存Browser Core
  Sources/GargantuaData             SQLite repository/migration
  Sources/GargantuaEngine           Rendering Engine Adapter / plugin ABI
  Sources/GargantuaNetworkService   profile partition付き共有HTTP cache
  Sources/GargantuaDashboard        profile別dashboard asset origin / URL mapping
  Sources/GargantuaAutomation       HTTP/WebSocket/JSON-RPC認証・認可
  Sources/GargantuaWorkspace        scoped file/search/diff/terminal/editor
  Sources/GargantuaExtensions       共通extension metadata/permission bridge
  Sources/GargantuaRuntime          各層のcompositionとautomation command
  Sources/GargantuaApp              macOS固有SwiftUI/AppKit UI
  CEFBridge/                        配布版Chromium bridgeのC ABI
  Documentation/                    ADR、脅威モデル、roadmap
```

将来の `Windows/`、`Linux/`、`Mobile/` はOS shellとengine surfaceだけを持ち、Coreのcommand/value schemaとversioned IPC契約を共有する方針です。採用理由、CEF/OpenVSCode Server/Servo評価、HTTPS共有cacheの制約は [`macOS/Documentation/Architecture.md`](macOS/Documentation/Architecture.md) を参照してください。動作済み機能と、CEF/NSXPCなど配布artifact側の境界は [`macOS/Documentation/ImplementationStatus.md`](macOS/Documentation/ImplementationStatus.md) に明記しています。
