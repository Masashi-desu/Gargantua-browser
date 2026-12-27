# Gargantua for iPhone and iPad

iOS / iPadOS 17 以降の SwiftUI アプリです。iPhone は片手で使える下部バー、iPad は横幅に応じたサイドバーを使います。ページとタッチ操作は WKWebView、状態と権限は [Rust コア](../core/README.md) が担当します。アプリと Safari のログイン状態は別々です。

## ビルド

Xcode と iOS Simulator のランタイム、Rust stable と rustup、Python 3 が必要です。Apple Silicon では `iOS/` で次を実行します。

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
make check
make simulator
make device
make test-devices
```

Intel Mac のシミュレーターは `x86_64-apple-ios` を使います。`make device` は実機向け SDK で未署名のアプリを作ります。`make test-devices` は専用の iPhone と iPad を 1 台ずつ作成し、試験後に作成した端末だけを削除します。単体の試験は `python3 scripts/test-devices.py iPad` などで実行できます。テストは一時 DB とループバック HTTP サーバーを使います。使用中の保存領域を削除したときの取消と再試行も、実際の WKWebView を 8.5 秒間保持して検証します。

### ローカル検証用のパッケージ

`make packages` は Release 構成の実機向け未署名版とシミュレーター用の ZIP を `.build/packages/` に出力します。テストバンドルは含めません。シミュレーター用は既定で両 CPU を含みます。単一 CPU が必要なときは `make packages SIMULATOR_ARCHS=arm64` も使えます。

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
make packages
python3 scripts/test-devices.py --archive .build/packages/Gargantua-iOS-Simulator-arm64-x86_64.zip
```

各端末に ZIP のアプリをインストールし、初回のプロフィールとタブが終了・再起動をまたいで同じ ID で残ることを確認します。

Xcode からは `GargantuaMobile.xcodeproj` の共有スキーム `GargantuaMobile` を選びます。プロジェクトの正本は [project.yml](project.yml) です。変更時には `make generate` で生成し、`make check` で差分を調べます。XcodeGen は macOS と同じ固定版です。Rust のビルドは [ビルドフェーズ](scripts/build-rust.sh) が SDK と CPU に合わせて行います。

## モジュール

- [GargantuaMobile](Sources/GargantuaMobile.swift) と [StartPage](Sources/StartPage.swift) は端末の幅、フォーカス、外部 URL、ライフサイクルを扱います。[LibraryPanel](Sources/LibraryPanel.swift) からタブ、プロフィール、履歴、ブックマーク、保存ファイルと設定を操作できます。
- [BrowserStore](Sources/BrowserStore.swift) は操作を直列化し、`Library/Application Support/Gargantua/Browser.sqlite3` を開きます。`WKWebsiteDataStore` の選択はプロフィール単位です。プライベート用には非永続ストアを使います。
- [WebSession](Sources/WebSession.swift) は遷移と表示面を管理します。ページの再作成では再読込可能な URL だけを復元し、同じ訪問を履歴に追加しません。ダウンロードは本人の確認後、アプリ内のプロフィール別領域に置きます。外部への書き出しには共有シートを使います。
- Apple 共通の [RustCoreConnection](../macOS/Sources/GargantuaBridge/RustCoreConnection.swift)、[BrowserSessionBridge](../macOS/Sources/GargantuaCore/BrowserSessionBridge.swift)、[GargantuaWebKit](../macOS/Sources/GargantuaWebKit/) を使います。iOS では Rust 静的ライブラリを直接リンクします。

## 配布前の確認

実機ではチームとプロビジョニングプロファイルを指定して署名します。通常のビルドはデフォルトブラウザ用の権限を要求しません。[Apple の要件](https://developer.apple.com/documentation/xcode/preparing-your-app-to-be-the-default-browser) を満たし承認を受けた構成だけ、ビルド設定 `GARGANTUA_BROWSER_ENTITLEMENTS=DefaultBrowser.entitlements` で [権限ファイル](DefaultBrowser.entitlements) を指定します。実機での既定アプリ選択やカメラ・マイクの許諾はシミュレーターでの試験と分けて確認します。
