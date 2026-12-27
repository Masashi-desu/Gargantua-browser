# 適合試験と現行版

同じコアを各 OS のシェルから操作します。コアの結果、ネイティブ画面に反映された状態、プロセス終了後に残る記録の 3 点を照合します。

## アーキテクチャ図

![「同じ操作を異なる接続で比較する構成」のアーキテクチャ図](architecture.svg)

[FFI](../02-bridges/01-ffi/README.md) と [IPC](../02-bridges/02-ipc/README.md) に同じ操作列を入力します。比較するのはコアが確定した結果、保存先の状態、拒否理由です。各実行の DB とセッションは分離します。

## シーケンス図

![「同じキーを再送して二重保存を検出する」のシーケンス図](sequence.svg)

独立した接続の比較に加え、接続が切り替わる場合も次の順に試験します。

1. FFI から通常・プライベート両方のプロフィールを作成し、完了を確認して接続を閉じます。
2. 同じ DB を IPC で開き、通常のプロフィールの作成を別の要求 ID と同じ冪等性キーで再送します。元の結果と版が返り、別名を指定すると `Conflict` が返ります。プライベートの操作結果は `Unknown` になります。
3. IPC でタブの遷移とブックマークの登録を確定し、子プロセスを終了します。FFI で開き直して両操作を再送しても、プロフィール、タブ、履歴、ブックマークが各 1 件で、保存済み ID と版が変わらないことを確認します。

## 端末ごとの検証

| 対象 | 試験内容 | 検証の範囲 |
|---|---|---|
| Rust | FFI と IPC の照合、再送、破損と競合、期限、権限、切断 | macOS と Linux ARM64 でワークスペースのテスト。macOS では最低対応の Rust 1.90.0 でも確認 |
| macOS | WebKit → CEF → WebKit、転送・時間切れ・手動取消・元タブ移動・タイトル変更、代替の一時選択、POST、ダウンロード、Cookie 分離、CEF Renderer と Rust サービスを個別に停止した後の復帰 | Apple Silicon と Rosetta 上の Intel 版。CPU 別と共通版の ZIP を展開し、全実行ファイルの CPU と署名、CLI、読み取り専用 MCP、再起動を検証 |
| Linux | CEF ホストの強制終了と復帰、別プロフィールの継続、POST と履歴の重複防止 | Ubuntu 24.04 ARM64 仮想マシンと x86_64 の QEMU 上で、それぞれ Xvfb に実際の CEF を表示 |
| Windows | Rust 親プロセス、CEF bootstrap とホスト DLL、CPU・資源の照合 | x64 / ARM64 のクロスビルド。ネイティブ試験は Windows CI 用 |
| iPhone・iPad | WKWebView、Cookie 分離、外部 URL、メモリ解放後の復帰、ダウンロード、再起動 | iPhone と iPad のシミュレーターで各 9 件。WebKit の保存領域が使用中のときの削除取消・解放後の再試行、POST の自動再送防止、両端末での Release 版 ZIP の展開・起動・再起動、実機向け SDK の署名なしビルドも確認 |
| Android | JNI、GeckoView、戻る操作、画面再作成、保存、外部 URL、再起動、メモリ不足と POST | API 36 ARM64 エミュレーターでスマートフォンと大画面・ダークモード各 5 件。APK と AAB の arm64-v8a / x86_64 ライブラリで 16 KB アラインメントを照合 |

実行記録はこの移行時の検証範囲です。将来のビルドの合否は `.github/workflows/multi-device.yml` と `.github/workflows/macos.yml` で判定します。パッケージ検査だけの対象には実行済みの印を付けません。

## 再現手順

| 実行場所 | コマンド |
|---|---|
| リポジトリ直下 | `cargo test --locked --workspace` と `cargo clippy --locked --workspace --all-targets -- -D warnings` |
| `macOS/` | `make xcodegen-check`、`make quality`、`make universal-preview`。展開後は `python3 -B scripts/test-apple-engines.py --app /path/to/Gargantua.app` |
| `iOS/` | `make check`、`make packages`、`python3 scripts/test-devices.py --archive .build/packages/Gargantua-iOS-Simulator-arm64-x86_64.zip`、`make test-devices` |
| `android/` | `./gradlew :app:assembleDebug :app:assembleDebugAndroidTest :app:lintDebug :app:bundleRelease`、`python3 scripts/verify-packages.py`、`./scripts/test-devices.sh` |
| リポジトリ直下 | `desktop/README.md` の CMake 手順と `desktop/tests/verify.py`、専用環境での起動試験 |
| 版の固定と候補選定 | `python3 tools/engines/check.py` と `python3 -m unittest discover -s tools/engines` |
| 設計サイト | `npm ci`、`npm run test:doc`、`npm run doc` |

設計サイトは全ページでアーキテクチャ図とシーケンス図の題名・説明・参照を検査し、[JSON の実例](../02-bridges/README.md)の要求 ID と結果を照合します。図を選択するとスクロールと倍率調整ができます。「全体表示」で図を画面に収められます。

## 共通契約の試験

| ケース | 観測する結果 |
|---|---|
| 同じ入力を FFI と IPC から送る | 受付、確定した版、返すエラー、監査の結果が一致する |
| 旧版の相手、新しい任意フィールド、未知の権限 | 互換情報だけを受け入れ、必要な条件を満たさない接続を拒否する |
| 同じキーを再送し、別の内容でも再送する | 同一内容なら結果が一つに定まり、異なる内容では競合になる |
| 準備中に閉じる、別 URL に移る、権限を取り消す | 候補が確定せず、元の最新状態を保持する |
| 切り替え中に元ページのタイトルだけが変わる | 成功時は切り替え先のタイトル、中止時は元ページの最新タイトルを表示し、履歴を増やさない |
| 接続キューの上限に達する | 差分欠落を検出し、確定済みの状態から再同期する |
| ファイル選択後に対象が変わる | 書き込み前に停止し、既存の内容が変わらない |

## 配布前の実機試験

- Windows x64 / ARM64 では、実際のブラウザ起動、ネイティブの保存ダイアログ、既定アプリからのリンク、入力メソッド、表示倍率と読み上げを検査します。Windows のホスト起動と再起動試験は専用 CI でのみ動かします。Linux は実 GPU とデスクトップ環境での入力と表示も確認します。
- iPhone・iPad と Android は実機のカメラ、マイク、権限取消、メモリ圧迫、保存先アプリ、既定ブラウザの条件を確認します。シミュレーターでの成功を実機での許諾や配布審査の完了と区別します。
- macOS の配布署名、公証、Apple の既定ブラウザ権限、Windows と Android のリリース署名には配布主体の設定が必要です。開発用のビルドに秘密鍵は含めません。

## 機能の範囲

全端末で共通なのは端末内のブラウザ状態と判断です。ダッシュボードの資産管理、ワークスペース、拡張の管理、ローカル自動操作 API は macOS の機能です。代替エンジンを登録していない OS で切り替え操作を提供しません。[クラウド同期](../04-data/04-handoff/README.md) は任意機能で、全端末が同じ暗号化ファイルを扱います。

## 同期の検証

| レベル | 検証する動作 |
|---|---|
| Rust コア | 複数端末がオフラインで編集した結果の収束、フォルダの循環修復、削除の優先、設定の後付け、別端末のタブとプライベートの分離、再取得できない履歴の除外、ホーム適用中の競合、不正なファイルの拒否 |
| Swift | 一時ディレクトリ間の同期、キー入力と再起動、一部のホームが不正な場合の継続と画面更新の再試行、WebDAV の HTTPS・取得先の制限・条件付き読み書き |
| iOS・iPadOS | 専用シミュレーターで C ABI 経由の受信、現在のタブの維持、同名のプロフィール、設定の編集中に届く変更、静的なホームの HTML と CSS、再起動 |
| Android | 専用エミュレーターで JNI、Android Keystore、テスト用 DocumentsProvider、WebDAV の要求、ホームの静的表示とスクリプト無効化を検査 |
| Linux | 使い捨ての D-Bus・鍵保管庫・X サーバーで 2 つの Rust コア、暗号化ファイル、CEF のホーム表示、外部通信の禁止と手動リンクを確認 |
| Windows | PE とパッケージ内容、Rust の権限境界を検査。実機ではフォルダ選択、資格情報マネージャー、CEF の動作も確認 |

実際のクラウドはテスト用のアカウントと専用ディレクトリで確認します。署名済みの Mac と iPhone で同じプロフィールが見えること、未ログインやアカウント変更時に自動送信しないこと、キーの自動取得と手動入力を別々に確認します。追加の同期先を一時的にオフラインにして、一方の障害が他方の更新を妨げないことも確認します。
