# Chromium と CEF

デスクトップの Chromium は CEF を通して統合します。Gargantua の制御仕様、ネイティブブリッジ、CEF 公開 API、配布バイナリをそれぞれ独立に識別します。

## アーキテクチャ図

![「プロフィールごとに分離する CEF ホスト」のアーキテクチャ図](architecture.svg)

端末ごとの CEF ホスト分離を前提とした設計案です。[制御 IPC](../../02-bridges/02-ipc/README.md) と[表示面の経路](../../02-bridges/05-surface/README.md)を分け、プロセスの外にビューのアドレスを出しません。

## シーケンス図

![「更新後のホストと互換性を確認する」のシーケンス図](sequence.svg)

ホストとの制御仕様、ネイティブ ABI、CEF の API 版を別々に検査します。必須条件が合わなければ、既存プロフィールの保存域を開く前に起動を中止します。

## 互換性の境界

| 対象 | どこで確認するか | 不一致の場合 |
|---|---|---|
| 共通制御プロトコル | ホストとの `system.hello` | セッション作成前に切断 |
| Gargantua の C ABI | ブリッジの版と必須関数。macOS は v4 | 不適合なブリッジを呼び出さない |
| CEF の公開 API | 対応範囲内の Stable API 版を選び、ラッパーとホストで揃える | 適合する組み合わせを再ビルドして試験 |
| CEF と Chromium の配布物 | 本体、Helper、リソース、CPU、署名、ダイジェストの一致 | 混在した一式の起動を停止 |
| 独自拡張 API | 追加 ABI の版、実行試験の結果 | 拡張の実行だけを停止できる配布物に分ける |

## プロフィールとホスト

macOS は `GargantuaCEFBridge.mm` と `ChromiumEngineAdapter.swift` が CEF のブラウザをアプリ内の NSView に組み込みます。Renderer、GPU などには種類に応じた署名済み Helper を指定します。通常のコンテキストはプロフィールごとに用意し、プライベートやダッシュボードの領域と分離します。

Windows と Linux は `desktop/supervisor` がプロフィールごとに `gargantua-host` を起動します。各ホストが C++ オブジェクト、メッセージループとウィンドウを持ちます。Rust の親プロセスは専用パイプで操作と結果を受け取ります。別プロセスに `NSView` やフレームのポインターを渡しません。

各 PC 版で `OnFaviconURLChange` が通知する候補を優先し、サイトの `/favicon.ico` も試します。対象ブラウザの `DownloadImage` に `is_favicon` を指定して Cookie を送受信せずに取得し、サイズを制限した PNG をタブ一覧に渡します。遷移やタブの終了で未完了の取得結果を無効にします。

## 更新の判定

ルートで `python3 tools/engines/check.py --upstream` を実行すると、macOS の 2 種類、Windows と Linux の 4 種類をそれぞれ揃えられる最新の安定版と固定版を比較します。公開一覧にある一部の CPU にしか届いていない版は別に表示します。`--stage .temp/engine-review` を付けると、レビュー用に各配布物の SHA-256 を含む候補だけを新しいディレクトリへ書き出します。受け入れはビルドと実際の起動試験を通してから決めます。

`macOS/cef.version.json` と `desktop/cef.version.json` で公式 CEF 158.0.7（Chromium 158.0.8127.108）を固定し、CPU ごとの SHA-256 を照合します。カスタム拡張向けのソース定義は独立して管理します。候補の評価には macOS の `make cef-lifecycle` と `make native-probe`、デスクトップのパッケージ検査・起動試験を使います。

互換性、サンドボックス、ログイン維持、入力、障害復帰の確認後に一式を署名し、再起動時に有効化します。データ形式の互換性が不明なら古い実行物で同じ保存領域を開きません。独自拡張の遅れで閲覧エンジンの安全性更新を止めない構成にします。

[CEF の配布対象](https://github.com/chromiumembedded/cef/blob/master/docs/general_usage.md)・[CEF API Versioning](https://github.com/chromiumembedded/cef/blob/b88780525f76c1c1d67d30b87e3b16bb37955175/docs/api_versioning.md)
