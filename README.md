# Gargantua Browser

Gargantua は、端末ごとに専用の UI とブラウザエンジンを持つローカルファーストのブラウザです。[Rust コア](core/README.md) がプロフィール、URL 振り分け、タブ、履歴、ブックマーク、ダウンロードの状態、権限の判定を管理します。描画・入力・ファイル選択・秘密情報はプラットフォーム側で扱います。

| 端末 | UI とエンジン | コアとの接続 | 開発手順 |
|---|---|---|---|
| macOS 14 以降（Apple Silicon / Intel） | SwiftUI / AppKit、WKWebView と Chromium（CEF） | 署名を検証した Rust 子プロセスと専用パイプ | [macOS](macOS/README.md) |
| Windows x64 / ARM64 | CEF Views、Chromium | Rust 親プロセスとプロフィール別ホスト | [Windows](desktop/README.md#windows) |
| Linux x86_64 / ARM64 | CEF Views、Chromium | Rust 親プロセスとプロフィール別ホスト | [Linux](desktop/README.md#linux) |
| iPhone / iPad、OS 17 以降 | SwiftUI、WKWebView | C ABI で静的リンク | [iOS / iPadOS](iOS/README.md) |
| Android API 26 以降 | Kotlin、GeckoView | JNI と C ABI | [Android](android/README.md) |

macOS ではタブ単位で両エンジンを切り替えられます。Apple 端末の WebKit は OS の更新に、同梱する CEF と GeckoView は各アプリの更新に追従します。エンジン間でログイン情報を転送しません。通常の閲覧は端末内で完結し、別端末との同期やアカウントは必要ありません。

### データについて

開発中の旧 DB の互換変換は行いません。macOS は新しい `~/Library/Application Support/Gargantua-v2` を使用します。旧版のデータはそのまま残ります。新しい DB はスキーマの版と内容を照合し、未知の形式であれば起動を停止します。検証用に `GARGANTUA_HOME` を使う場合は専用の空ディレクトリを用意してください。

プライベートの閲覧記録はメモリ上で扱い、通常の復元対象から除外します。カスタムダッシュボード、ワークスペース、拡張機能の管理、CLI / MCP と自動操作サーバーは macOS 版の機能です。端末ごとの動作範囲と未検証項目は [適合試験](docs/06-verification/README.md) にまとめています。

## クラウド同期

同期は任意です。Mac は「設定 → グローバル → クラウド同期」、iPhone・iPad・Android は「設定 → クラウド同期」、Windows・Linux は `Ctrl+Shift+S` から開きます。Apple 端末の既定の同期先は iCloud Drive です。専用コンテナが使えないプレビュー版では、iCloud Drive 内の専用フォルダを選択します。各 OS の同期フォルダを複数追加でき、Apple 端末と Android は HTTPS WebDAV にも直接接続できます。

1. 1 台目で同期先と項目を確認して、同期をオンにします。同期キーは安全な場所に保存してください。
2. 2 台目で同じ同期先を使います。iCloud キーチェーンでキーを共有できない場合は、同期をオンにする前に 1 台目のキーを入力します。
3. 受信したプロフィールを選ぶと履歴、お気に入り、ブックマーク、対応する設定を使えます。ほかの端末のタブは選んで開きます。カスタムホームは両端末で対象に加え、受信側で内容を確認して適用します。

プライベート閲覧、Cookie、閲覧先の認証情報、端末固有の権限は同期に含めません。全同期先で同じ暗号化キーを使います。同期を止めても既存のデータは残ります。[初期設定・データの範囲・復旧・設計図](docs/04-data/04-handoff/README.md) を参照してください。

## 共通の開発環境

Rust stable（1.90 以上）と Cargo、ホストの C コンパイラが必要です。端末別の SDK や署名は上の各手順を参照してください。Rust の検証をリポジトリ直下で実行できます。

```sh
cargo fmt --all --check
cargo test --locked --workspace
cargo clippy --locked --workspace --all-targets -- -D warnings
```

変更後の検証、Apple Development 署名、Xcode のスキームについては [CONTRIBUTING.md](CONTRIBUTING.md) を参照してください。

## アイコンの更新

原版は [Gargantua.iconyard.json](design/Gargantua.iconyard.json) です。[IconYard](https://masashi-desu.github.io/IconYard/) の左上でプロジェクト名を押し、「JSONから読み込む」で開きます。降着円盤は一本の閉じたパスで、中央を塗りつぶしています。上下の内縁は中心が同じ真円の一部です。輪郭が途切れたところは背景が透けます。手前の帯は左下から右上への対角線に合わせ、400マスの原版で各辺から32マスの余白を取っています。

編集後は「保存」→「JSONをダウンロード」で原版を置き換えます。リポジトリ直下で初回に `npm ci`、次に `npm run icons` を実行すると、[書き出しスクリプト](tools/export-icons.mjs) が原版内の SVG から macOS、Windows、Linux、iOS・iPadOS、Android の画像を生成します。小さなアイコンでは線幅を補正します。`npm run icons -- --check` で再生成結果とファイルの一致を確認できます。Mac 版の `.icns` の生成と検証には macOS 標準の `iconutil` を使うため、全種類を更新するときは Mac で実行してください。

## マルチデバイス設計の閲覧

[アーキテクチャの概要](docs/README.md)と[ブリッジの仕様](docs/02-bridges/README.md)をローカルで閲覧できます。Node.js 20.19 以降と npm を用意し、リポジトリ直下で実行します。

```sh
npm ci
npm run doc
```

`npm ci` は初回と依存関係の変更時に実行します。起動時に `127.0.0.1` の空きポートが割り当てられます。ターミナルに表示される URL を開いてください。終了は Ctrl+C、資料とリンクのテストは `npm run test:doc` です。

左の目次は `docs/` 以下の各ディレクトリの `README.md` からページの読み込み時に生成します。例えば `docs/02-bridges/01-ffi/README.md` の URL は `/02-bridges/01-ffi/` です。先頭の `# 見出し` をリンク名に使い、同じ階層は NFC 正規化したディレクトリ名の UTF-8 バイト順で並べ、親から深さ優先で表示します。順序の指定には `01-`、`02-` のように桁を揃えた接頭辞を使います。

中間ディレクトリに `README.md` がなければ、子ページは最も近い上位ページの配下に表示します。ドットで始まる項目とシンボリックリンクは無視します。ページ間は相対パスで `README.md` にリンクし、図は `docs/` 以下の SVG を参照します。ナビゲーション用の一覧ファイルは不要です。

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

XcodeのApp targetはUI本体、Rust サービス、dashboard資源、固定・検証済みCEF framework、Objective-C++ bridge、CEF Helper appsをビルドします。CLI／MCP／standalone agentも同梱した完全なpreview bundleが必要な場合は、`make app`の成果物を使用してください。

## 変更箇所の探し方

| 変更する内容 | 主な場所 |
|---|---|
| 操作の型・エラーと入力検証 | [contracts](core/contracts/src/)・[domain](core/domain/src/) |
| セッション・権限・一貫性 | [runtime](core/runtime/src/)・[store](core/store/src/) |
| 言語境界とサービスのフレーム | [bridge](core/bridge/)・[Apple 共通トランスポート](macOS/Sources/GargantuaBridge/) |
| Windows / Linux のプロセス、操作範囲、表示 | [supervisor](desktop/supervisor/src/)・[host](desktop/host/) |
| モバイルの UI と OS 連携 | [SwiftUI](iOS/Sources/)・[Kotlin](android/app/src/main/java/org/gargantua/browser/) |
| macOS の UI、プラットフォームサービス、外部操作 | [Swift パッケージ](macOS/Sources/)・[CEF ブリッジ](macOS/CEFBridge/) |
| 更新候補の比較 | [CEF と GeckoView の版と SHA-256](tools/engines/README.md) |
| 更新試験 | [複数端末の CI](.github/workflows/multi-device.yml)・[macOS の CI](.github/workflows/macos.yml) |

各エンジンの選定理由は [設計資料](docs/03-engines/README.md)、macOS の詳細は [アーキテクチャ](macOS/Documentation/Architecture.md) と [実装状況](macOS/Documentation/ImplementationStatus.md) で確認できます。
