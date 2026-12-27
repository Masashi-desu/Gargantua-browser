# Android の統合

独立した組み込み API とプロフィール分離を優先し、GeckoView を採用しました。`BrowserModel.kt` がセッションと選択中のプロフィールを持ち、`EngineSession.kt` がページの通知を変換します。`CoreBridge.kt` と `core_jni.c` が Rust との境界です。

## アーキテクチャ図

![「Android の画面とセッションを分ける」のアーキテクチャ図](architecture.svg)

画面から [FFI](../../02-bridges/01-ffi/README.md) で Rust コアに問い合わせるのはタブの状態です。フレームやタッチ操作は[描画ブリッジ](../../02-bridges/05-surface/README.md)と端末側のアダプターで扱います。

## シーケンス図

![「画面の再作成後も同じページを表示する」のシーケンス図](sequence.svg)

図はアプリのプロセスが生きている場合です。プロセスも終了していた場合は、同じセッション ID を再利用せず、保存済みの通常タブから再構成します。

## 採用判断

現在の同梱版は `android/app/build.gradle.kts` の `geckoVersion` で決まります。ビルドでは実際の AAR と `geckoSha256` を比較します。候補版はルートで `python3 tools/engines/check.py --component android --upstream` を実行して確認できます。`contextId` をプロフィール単位で固定し、プライベートでは追加で非永続のセッション設定を使います。端末テストは実際の Cookie の有無を同じループバック配信元で比較します。

| 候補 | 評価する点 | 提供条件 |
|---|---|---|
| Android 向け Chromium | Chromium 側の実ブラウザ機能、通知の完全性、安全性更新に追従できるか | 内部 API の変更をアダプターに閉じ込め、プロフィールとサイトを分離できる |
| GeckoView | ブラウザ向けの埋め込みとセッション管理 | Gecko 系と明示し、保存領域・拡張・再開の適合試験を満たす |
| Android WebView | 特定用途の Web コンテンツ表示 | 任意サイトを閲覧する主エンジンには採用しない |

Chromium 公式は汎用ブラウザの構築に Android WebView を推奨していません。Android 用 Chromium のビルドが可能でも、独立して更新できる安定した埋め込み API が得られるとは限りません。

## 接続と復帰

ネイティブ UI から Rust への操作は [FFI](../../02-bridges/01-ffi/README.md) を使います。画面の再作成で `surfaceGeneration` を更新し、セッションが生きていれば表示面のみを再接続します。プロセスも終了していた場合は確定した通常タブだけを読み込み、プライベートセッションを復元しません。

戻る操作は画面内のダイアログ、現在のページ履歴、タブまたは画面の終了の順で解決します。履歴の有無はエンジン通知に従い、戻るジェスチャーの途中で二重に確定しないようにします。

## 更新経路

Google Play 配布時は同梱したネイティブエンジンをアプリの更新として提供します。対応外の版を検出したときは対象機能を停止し、利用者の明示選択がある場合だけ別エンジンで開き直します。

[Chromium のセキュリティ FAQ](https://chromium.googlesource.com/chromium/src/+/main/docs/security/custom-tabs-faq.md)・[Android 向けビルド](https://chromium.googlesource.com/chromium/src/+/main/docs/android_build_instructions.md)・[GeckoView](https://mozilla.github.io/geckoview/)・[Google Play の条件](https://support.google.com/googleplay/android-developer/answer/16559646?hl=en)
