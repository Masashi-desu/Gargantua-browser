# Gargantua for Android

Android 8.0（API 26）以降に対応する Kotlin アプリです。通常のブラウザページは Mozilla GeckoView で表示します。エンジン ID は `org.gargantua.engine.gecko` です。GeckoView とビルドツールの版は [app/build.gradle.kts](app/build.gradle.kts) と [build.gradle.kts](build.gradle.kts) に固定しています。

## ビルド

Linux または macOS で JDK 21、Python 3、Android SDK Command-line Tools、Rust stable と rustup を用意し、`ANDROID_HOME` に SDK の場所を設定します。`android/` で実行します。

```sh
rustup target add aarch64-linux-android x86_64-linux-android
"$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" \
  "platforms;android-37.2" "build-tools;37.0.0" "ndk;29.0.14206865" "platform-tools"
./gradlew :app:assembleDebug :app:assembleDebugAndroidTest :app:lintDebug :app:bundleRelease
python3 scripts/verify-packages.py
```

Gradle が [NDK スクリプト](scripts/build-rust.sh) を起動し、Rust と JNI の共有ライブラリを arm64-v8a と x86_64 向けに作ります。生成先は `app/build/outputs/apk/debug/app-debug.apk` と `app/build/outputs/bundle/release/app-release.aab` です。APK はデバッグ署名、AAB は未署名です。Debug と Release のビルドでは、各構成の実行時依存関係に解決された GeckoView AAR のファイル名と SHA-256 を検査し、別の版やハッシュなら停止します。更新候補は [エンジン更新手順](../tools/engines/README.md) で調べます。

[検査スクリプト](scripts/verify-packages.py) はアプリとテスト用 APK の署名と ZIP 内の配置を確認します。APK と AAB の両方で、各 ABI の JNI と GeckoView を含む全共有ライブラリの CPU 種別と 16 KB ページのアラインメントを検査します。

## 実行試験

```sh
# x86_64 ホストでは ABI=x86_64
ABI=arm64-v8a
"$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" "emulator" "system-images;android-36;default;$ABI"
./scripts/test-devices.sh
```

[試験スクリプト](scripts/test-devices.sh) は画面を開かず、専用の一時 AVD を使います。既定では 5584 から空いている偶数ポートを選択します。`GARGANTUA_EMULATOR_PORT` を指定するとそのポートだけを使い、使用中なら終了します。ストレージに十分な空き容量を用意します。SDK の機種一覧に依存せず、スマートフォン（1080 × 2400、420 dpi）の試験後に同じ AVD をタブレット（2400 × 1600、280 dpi、ダークモード）へ切り替え、試験を繰り返します。通常利用の端末を選ぶ処理はありません。

## クラウド同期

通常プロフィールの「設定 → クラウド同期」で、[OS の同期フォルダ](app/src/main/java/org/gargantua/browser/CloudTree.kt) または [HTTPS WebDAV](app/src/main/java/org/gargantua/browser/CloudDAV.kt) を追加します。[Storage Access Framework](https://developer.android.com/training/data-storage/shared/documents-files) では利用者が選択したツリーの許可を保持します。iCloud を使う Apple 端末とつなぐには、両方で利用できるフォルダや WebDAV を Apple 端末にも追加し、同じ同期キーで参加します。[設定と復元手順](../docs/04-data/04-handoff/README.md)を参照してください。

[CloudManager](app/src/main/java/org/gargantua/browser/CloudManager.kt) は前面にある間だけ同期します。[端末の鍵保管庫](app/src/main/java/org/gargantua/browser/CloudStorage.kt)で設定や確認済みのホームを暗号化し、バックアップ対象外に置きます。ホームはブラウザセッションと分離した静的なビューに表示します。[同期テスト](app/src/androidTest/java/org/gargantua/browser/CloudTests.kt)と [フォルダ操作テスト](app/src/androidTest/java/org/gargantua/browser/CloudTreeTests.kt) は一時データとテスト用のプロバイダを使います。

## 境界と復帰

- [BrowserActivity](app/src/main/java/org/gargantua/browser/BrowserActivity.kt) と [BrowserPanels](app/src/main/java/org/gargantua/browser/BrowserPanels.kt) が OS の画面、戻る操作、プロフィールと設定を所有します。HTTP(S) の外部リンクは `route.open` で処理します。
- [BrowserModel](app/src/main/java/org/gargantua/browser/BrowserModel.kt) は画面再作成をまたいでセッションを持ち、[EngineSession](app/src/main/java/org/gargantua/browser/EngineSession.kt) が GeckoView の通知をコアへ渡します。プロフィール別の `contextId` とプライベートモードを設定します。保存先はアプリの `noBackupFilesDir/Gargantua/Browser.sqlite3` です。
- [CoreBridge](app/src/main/java/org/gargantua/browser/CoreBridge.kt) は [JNI](app/src/main/cpp/core_jni.c) と [C ABI](../core/bridge/include/gargantua_core.h) を通して Rust に要求します。Web の通信・描画・ダウンロード本体はこの接続を通りません。同期操作ではキー、暗号化ファイル、確認用のホームを内部接続だけで扱います。
- [PlatformBroker](app/src/main/java/org/gargantua/browser/PlatformBroker.kt) はシステムのファイル選択と権限ダイアログを扱います。ダウンロードは通常プロフィールで 1 件ずつ処理し、受信後に本人が選んだ保存先にコピーします。保存先の URI を DB に残しません。プロバイダーへの書き込み自体が失敗した場合、OS 側に空または未完成のファイルが残る可能性があります。
- [端末テスト](app/src/androidTest/java/org/gargantua/browser/BrowserTests.kt) は HTTP のループバック配信、Cookie 分離、戻る操作、画面の再作成、保存中の操作、外部 URL の選択、再起動、メモリ解放後の GET の復帰とフォームの POST が一度だけ送られることを検査します。
