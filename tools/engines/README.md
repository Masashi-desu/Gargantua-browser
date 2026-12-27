# エンジンの更新候補を確認する

通常のビルドはリポジトリに固定した版を使います。次のコマンドはリポジトリ直下から実行します。Python 3 の標準ライブラリだけを使います。

## 通常の検査

```sh
python3 tools/engines/check.py
python3 -m unittest discover -s tools/engines
```

ネットワーク接続なしで、対象 CPU の組み合わせ、配布元、版とアーカイブ名、ハッシュの書式、Windows・Linux のホストと親プロセスの CEF API 版を検査します。実ファイルの SHA-256 は各 OS のビルド時に検証します。

## 更新候補を取り出す

```sh
python3 tools/engines/check.py --upstream
python3 tools/engines/check.py --upstream --stage .temp/engine-review
```

`--upstream` は [CEF の公開一覧](https://cef-builds.spotifycdn.com/index.json) と各配布物の SHA-256、[GeckoView の公開一覧](https://maven.mozilla.org/maven2/org/mozilla/geckoview/geckoview/maven-metadata.xml) と対象版の Gradle メタデータを HTTPS で読みます。版とダイジェストを比較し、固定版と同じ名前でハッシュが異なる場合や、取得できた版が古い場合は停止します。`--component macOS`、`--component desktop`、`--component android` で対象を限定できます。

`--stage` を指定した場合だけ、新しいディレクトリにレビュー用の JSON を出力します。既存のディレクトリやビルド設定は変更しません。次回の検査では別名を指定します。

| 出力 | 選定方法 | 更新する場所 |
|---|---|---|
| `macOS.cef.version.json` | macOS arm64 と x86_64 の両方に標準アーカイブがある安定版 | [macOS の固定版](../../macOS/cef.version.json) |
| `desktop.cef.version.json` | Windows と Linux の x86_64 と ARM64 すべてに minimal がある安定版 | [Windows・Linux の固定版](../../desktop/cef.version.json) |
| `android.gecko.json` | GeckoView の release と、その版に含まれる AAR の SHA-256 | [Gradle の geckoVersion と geckoSha256](../../android/app/build.gradle.kts) |

CEF の一覧は順不同です。各組み合わせの共通部分から Chromium と CEF の版を数値順に比較します。一部 CPU だけに届いた新版は別に報告します。macOS のカスタム CEF を使う構成では、公式版への自動切り替えを避けるため、[専用の検査と昇格手順](../../macOS/CEFBridge/README.md) に任せます。

## 採用時の確認

1. 候補と固定版の差分、公開元の変更履歴、対応 OS、既存プロフィールのデータ形式を確認します。macOS のライセンスは現在の期待値を引き継ぐため、変更があれば内容を確認してから更新します。
2. 必要な構成だけを更新します。CEF の安定 API を変更する場合は [CMake](../../desktop/CMakeLists.txt) と [Rust のハンドシェイク](../../desktop/supervisor/src/process.rs) の版、ブリッジと各 Helper のビルドを確認します。WebKit は対応 OS と SDK ごとに動作を確認します。
3. [適合試験](../../docs/06-verification/README.md) を実行し、実際のプロフィール分離、遷移、フォーム送信、ダウンロード、再起動まで確認します。データ形式の後退を避け、古いエンジンを新しいプロフィールの保存先で起動しません。
4. 配布用の署名と審査は、採用するバイナリ一式を決めた後に行います。動作中のアプリにダウンロードしたコードを差し込む経路はありません。
