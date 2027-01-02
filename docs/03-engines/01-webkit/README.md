# WebKit 系アダプター

Apple 端末は `WKWebView` をシェル内に保持し、WebKit が管理するプロセスに Web コンテンツの実行を委ねます。Safari の既存タブやログイン状態は利用しません。

## アーキテクチャ図

![「WebKit のビューと保存領域」のアーキテクチャ図](architecture.svg)

[エンジン制御](../../02-bridges/04-engine/README.md)で指定された用途に合わせ、ビュー作成前にストアを決めます。[表示面](../../02-bridges/05-surface/README.md)を受け取る画面にはストアの管理権限を渡しません。

## シーケンス図

![「プライベート閲覧用のビューを開く」のシーケンス図](sequence.svg)

一時グループを分離できないときはビューの作成前に停止します。最後のセッションを閉じたらグループの参照を破棄し、[通常の履歴](../../04-data/README.md)には記録しません。

## 実装

`macOS/Sources/GargantuaWebKit/` が Apple 共通のデータストア管理とメディア要求元の検査を担当します。macOS の `WebKitEngineAdapter.swift` と iOS の `WebSession.swift` がネイティブの通知を `BrowserSessionBridge` へ渡します。プロフィール消去時はビューと関連処理を解放し、ストアが一時的に使用中の場合だけ回数を制限して再試行します。

## セッションの構築

| 用途 | ストアのキー | 終了条件 |
|---|---|---|
| 通常 | プロフィール UUID ごとの永続ストア | 削除時に対象 ID のセッションを閉じて消去 |
| プライベート | プロフィールと一時グループごとの非永続ストア | 最後の参照が閉じたら破棄 |
| ダッシュボード | プロフィール、ダッシュボード、資産の版 | 更新・失効時に旧版の接続を停止し破棄 |

ビュー生成前に対象のストア、コンテンツ設定、必要なプロキシを構成します。必須の分離機能を利用できなければ `Unavailable` を返します。すべてのタブを既定ストアへ集約する代替処理は設けません。

## アダプターの役割

メインスレッドでビューを生成し、ナビゲーション通知を [共通イベント](../../02-bridges/04-engine/README.md)に変換します。許可ダイアログは要求元のフレームと確定オリジンを確認してコアに渡し、終了・期限切れの場合も元のコールバックへ拒否を 1 回返します。

macOS では、メインフレームの隔離された `WKContentWorld` で `link[rel~="icon"]` の候補と変更を調べ、最後に同じサイトの `/favicon.ico` を試します。ページの読み込み制限や CORS で画像を利用できない場合は次の候補に進みます。描画できた画像は 32 × 32 px の PNG に変換し、該当する遷移のタブだけに反映します。

通常プロフィールの削除時は、該当する全セッションと表示面を閉じ、識別子を指定して WebKit の保存領域を削除します。使用中の応答には、再試行の間隔を 30 ミリ秒から最長 1 秒まで延ばし、30 秒を上限に処理を続けます。成功するまでコアのプロフィールは削除しません。取消や継続的な失敗があっても、別のプロフィールや標準の保存領域には処理を広げません。

Web コンテンツのプロセス終了時は表示面とセッションを失効させ、安全に復元可能なタブだけ再作成します。OS の版による機能差を確認し、WebExtension の管理 API が利用可能でも、実際のローダーが未接続なら実行機能を表示しません。

## 配布と移植の条件

iPhone と iPad の通常構成は WebKit です。日本の代替エンジン制度は iOS 26.2 以降が対象で、EU は iOS と iPadOS が対象です。代替版は対象地域、権限、継続的な安全性要件を満たす場合に別の実装として評価します。

Linux の WebKitGTK は独立したアダプターにします。ネイティブなビューやストアの表現は共用せず、同じ分離・権限・入力試験に合格した機能だけを提供します。

[WebKit の構成](https://docs.webkit.org/Getting%20Started/Introduction.html)・[WKWebsiteDataStore](https://developer.apple.com/documentation/webkit/wkwebsitedatastore)・[日本の条件](https://developer.apple.com/support/alternative-browser-engines-jp/)・[EU の条件](https://developer.apple.com/support/alternative-browser-engines/)・[WebKitGTK](https://webkitgtk.org/)
