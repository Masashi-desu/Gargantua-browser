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
- [MobileFiles](Sources/MobileFiles.swift) はタブごとに「フォルダを開く」で選択した場所へのアクセスを管理します。アドレス欄の `~` はその場所、未選択ならアプリの書類フォルダです。[Mac と共通の処理](../macOS/Sources/GargantuaFiles/) で一覧とパンくずを作り、[LocalFileView](Sources/LocalFileView.swift) で項目の長押しから共有やパスのコピーを提供します。
- [WebSession](Sources/WebSession.swift) は遷移と表示面を管理します。ページの再作成では再読込可能な URL だけを復元し、同じ訪問を履歴に追加しません。ダウンロードは本人の確認後、アプリ内のプロフィール別領域に置きます。外部への書き出しには共有シートを使います。
- Apple 共通の [RustCoreConnection](../macOS/Sources/GargantuaBridge/RustCoreConnection.swift)、[BrowserSessionBridge](../macOS/Sources/GargantuaCore/BrowserSessionBridge.swift)、[GargantuaWebKit](../macOS/Sources/GargantuaWebKit/) を使います。iOS では Rust 静的ライブラリを直接リンクします。

## クラウド同期

通常プロフィールの「設定 → クラウド同期」で「QRコードを読み取る」を押し、PC の登録コードを読み取ります。「この端末を登録」を選び、同期をオンにして PC で 16 桁の確認コードを照合・承認してください。カメラを使えないときは登録コードを手入力できます。iPhone・iPad からの発行はできません。iCloud 対応版同士は同じ Apple Account で「iCloud（アプリデータ）」を自動で使用します。Mac の Xcode では `Gargantua iCloud Development` スキームを使います。Mac の同期先が「iCloud Drive / Gargantua Sync」の場合は、初回に「別の同期先を使う」から同じフォルダを選んでください。

[Mac と共通の処理](../macOS/Sources/GargantuaSync/) で iCloud Drive、ファイルアプリから選んだ同期フォルダ、HTTPS WebDAV に対応します。「ほかの端末のタブ」から別タブで続きを開けます。[確認したホーム](Sources/MobileHome.swift)は端末内の保護された領域に保存します。スクリプトと外部通信は無効です。[参加方法と対象データ](../docs/04-data/04-handoff/README.md)も参照してください。

[ほかの端末のファイル](Sources/DeviceFolders.swift) で PC を選びます。受信データはプレビュー用の一時ファイルに分割して書き込みます。画面下部の[ファイル操作](Sources/DeviceCommands.swift)から、PC へのファイル追加・置き換え、テキスト編集、フォルダ作成ができます。項目を長押しすると、名前変更、PC 内の移動・コピー、PC のゴミ箱への移動ができます。「端末に保存…」で「ファイル」の保存先を選びます。大きな UTF-8 テキストは下のページ番号で移動し、「このページを編集」で開いた箇所を書き換えます。[接続と共有の手順](../docs/04-data/04-handoff/README.md) を参照してください。

実機向け SDK では [iCloud.entitlements](iCloud.entitlements) が既定です。Mac と同じ開発チームで [iCloud Documents](https://developer.apple.com/documentation/xcode/configuring-icloud-services) の `iCloud.org.gargantua.browser` を許可するプロビジョニングを用意します。対応する権限を持たない検証ビルドは `GARGANTUA_BROWSER_ENTITLEMENTS=` と `GARGANTUA_ICLOUD_CONTAINER=` を空にしてビルドできます。シミュレーターでは専用コンテナを要求しません。専用コンテナを使わない場合も「ファイル」から選んだ同期フォルダとPC の登録コードを使えます。

## エージェントタブ

通常プロフィールで「エージェントタブを開く」を選びます。左にプロジェクトとセッション、右に会話を表示します。狭い画面では一画面ずつ移動します。[Mac と共通の UI](../macOS/Sources/GargantuaSync/AgentTabView.swift) が、クラウド同期で登録した管理 PC に LAN・VPN 経由で接続します。入力欄の下のモデル名をタップして、[管理 PC で表示するように設定したモデル](../docs/05-integrations/04-agents/01-models/README.md#モデルの選択と設定)から選べます。既存の会話では、選び直すまでそのセッションの設定を使います。一覧上部では Codex・Grok Build・OpenCode を切り替えます。OpenCode を選ぶと、[モデル選択](../macOS/Sources/GargantuaSync/OpenCodeModelPicker.swift)で提供元ごとにまとまった一覧を検索できます。導入・認証・アップデートは PC の「エージェントハーネス」で行います。端末の登録とは別に、PC の「外部操作」で「自分の端末として登録…」を許可してください。一時共有では接続できません。[操作の詳細](../docs/05-integrations/04-agents/README.md) を参照してください。

## 配布前の確認

実機ではチームとプロビジョニングプロファイルを指定して署名します。通常のビルドはデフォルトブラウザ用の権限を要求しません。[Apple の要件](https://developer.apple.com/documentation/xcode/preparing-your-app-to-be-the-default-browser) を満たし承認を受けた構成だけ、`GARGANTUA_BROWSER_ENTITLEMENTS=iCloudDefaultBrowser.entitlements` で [両方の権限ファイル](iCloudDefaultBrowser.entitlements) を指定します。専用コンテナなしでは [DefaultBrowser.entitlements](DefaultBrowser.entitlements) を選択し、`GARGANTUA_ICLOUD_CONTAINER` を空にします。実機での既定アプリ選択やカメラ・マイクの許諾はシミュレーターでの試験と分けて確認します。
