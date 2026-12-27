# Gargantua のマルチデバイス設計案

> 移行前のコミット `2d997cf` を対象にした調査記録です。移行後の構成と動作確認の範囲は[全体アーキテクチャ](../../docs/README.md)と[適合試験](../../docs/06-verification/README.md)を参照してください。

**各端末に共通の Rust コアを置き、描画は OS とエンジンに、外部ファイルへのアクセスは OS ごとの権限管理に任せる構成を推奨する。** タブを開ける条件や保存する内容は全端末で揃える。画面の操作方法、プロセスの分け方、更新経路は各端末に合わせる。

全端末で Chromium と WebKit を常に切り替えられ、どちらもアプリ側で随時更新できるという保証はできない。端末で利用可能なエンジンを明示し、選択・権限・復旧の規則を共通にするところまでなら現実的だ。

2026-12-27 時点の調査・提案。対象は macOS、Windows、Linux、iOS、iPadOS、Android と仮定した。完成時の品質だけで比較した。現行の設計決定（ADR）は維持している。

![OS 別の UI とエンジンが直接表示と入力を処理し、Rust が権限と状態遷移を管理する構成。内部データ、外部ファイル、Web サイトデータの所有者が異なる。](architecture.svg)

図は**端末 1 台の論理構成**を示す。各端末は単独で起動・閲覧・保存できる。端末間同期は独立した追加機能とする。

## 1. 提案の評価

| 完成形 | 端末間の一貫性 | 更新の独立性 | 障害・権限の分離 | 操作感 |
|---|---|---|---|---|
| ご提案を広く適用。Rust にバックエンドを集約し、表示とディスク操作を OS ごとに実装 | ブラウザの判断は揃う。DB 更新や復旧まで OS ごとに持つ場合、保存結果に差が出る | エンジン差をアダプターに閉じ込められる | ファイル操作を汎用 API にすると権限が広がる。言語の分離だけではクラッシュを隔離できない | 画面は最適化できる。描画や入力までブリッジを往復させると遅延要因になる |
| **推奨。Rust の状態管理と共通データサービスを分け、用途別の権限を OS に委ねる** | 操作の意味、確定条件、保存・復旧規則が共通 | エンジンと OS が各自の更新経路を持つ。機能単位で互換性を判定 | デスクトップでは権限別プロセスを使える。モバイルは OS の隔離に合わせる | 入力、IME、描画、読み上げは端末内で完結 |
| 各 OS でブラウザ本体を実装し、仕様と適合テストだけを共有 | 規則が実装ごとに分かれ、未知の競合時に差が出る | 各 OS の新機能には直接対応できる | 同じ権限・削除要件を各実装で個別に保証する必要がある | 各 OS の標準操作に最適化できる |
| Chromium のブラウザ層を製品の中心に置き、WebKit を別系統で統合 | Chromium 内の挙動は揃う。WebKit 端末との状態共有には独立の契約が要る | Chromium 内部の仕様変更がタブ・設定・権限にも波及しやすい | Chromium の分離機構を利用できる。WebKit 側との分離規則は別途必要 | Chromium 固有の機能を深く統合しやすい |

Gargantua の特徴は、同じプロフィールでエンジンを選べることにある。そのため、**あるエンジンを丸ごと停止しても、プロフィール、ブックマーク、他のエンジンのタブを使えること**を選定基準にした。Chromium 固有の拡張機能やブラウザ UI の完全な再現が最優先なら、最後の案が有力になる。

## 2. 何を共通化するか

| 責任を持つ場所 | 所有するもの | 境界を越えるもの |
|---|---|---|
| Rust コア | プロフィール、タブの論理状態、URL ルール、権限の判断、切り替え・削除の状態遷移 | 操作要求、確定した状態の差分、実行すべき処理とその結果 |
| Rust のデータサービス | 履歴、ブックマーク、設定、保存可能なタブ情報、スキーマ移行、トランザクションと復旧 | 「この遷移と履歴を一緒に確定する」などの用途別要求。DB ハンドルや任意の SQL は渡さない |
| OS 別 UI | ウィンドウ、タブの見せ方、フォーカス、メニュー、IME、読み上げ、ジェスチャー | 選択中のタブ、実行可能な操作、無効理由、ユーザーの選択。色や余白などのデザイントークンは共通資産にする |
| エンジンアダプター | 実ページ、戻る・進むの実履歴、DOM、JavaScript、通信、Cookie、サイトデータ、ページ表示面 | セッション生成・遷移・終了、確定 URL、障害、許可要求、対応機能。実際に表示中のオリジンはエンジンの確定通知に従う |
| OS 別の権限ブローカー | アプリ用保存領域の確保、ユーザーが選んだファイル、秘密情報、OS 権限、共有・通知 | 目的・対象・有効期限を限定した参照、実行結果、取消・失効。ページにファイルパス、鍵、恒久的な権限を渡さない |

コアは直接ディスクや画面に触れず、実行してほしい処理を返す。例えばダウンロードの「保存」では、Rust がプロフィールと許可を確認し、OS が保存先を選ばせ、エンジンは限定された一時領域へ出力する。OS 側が権限と出力を再確認して保存し、Rust は成功通知を受けてから完了を記録する。権限失効や容量不足なら未完了として扱い、既存ファイルを保護する。

一方、履歴を記録するときは、OS が割り当てたアプリ専用の領域で、Rust のデータサービスが SQLite への書き込みを完結させる。低水準のファイル操作を一つずつ OS 側に転送する必要はない。プライベート閲覧では、履歴・復元情報を永続化する経路自体を使わない。

### 接続方法とプロセスの分け方

- **共通の契約**はバージョン付きのコマンド、イベント、状態差分。要求 ID、プロフィール ID、タブ ID、セッションの世代、期待する状態の版を関連付ける。遅れて届いた旧セッションのイベントを破棄し、重複要求の二重保存を防ぐ。購読再開時に差分が欠けていれば最新状態を取り直す。
- **同一プロセス**では型付きの言語バインディング（FFI）を使う。非同期処理の期限、取消、メモリ所有者を定義し、UI スレッドで応答を待たない。**別プロセス**では接続相手を検証した IPC を使い、送信者の自己申告で権限を決めない。FFI はプロセス隔離を提供しない。
- **デスクトップ**では UI、コアとデータ、独自のエンジンホスト、外部操作、ワークスペースの権限を分ける。特に CEF はプロフィール単位のホストを目標とする。描画面の共有、IME、ドラッグ、読み上げ、GPU 障害復帰の適合確認が前提。WebKit は UI 側でビューを保持し、Web コンテンツのプロセスは WebKit に委ねる。[WebKit のプロセス構成](https://docs.webkit.org/Getting%20Started/Introduction.html)・[Apple の権限分離の考え方](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingXPCServices.html)
- **モバイル**では Rust をアプリ内ライブラリとして組み込み、OS が許すプロセス構成に合わせる。常駐サーバーや任意の子プロセスを必須にしない。中断・強制終了後は確定済み状態から復元する。Rust 部品をネイティブ言語から利用する実例に [Mozilla Application Services](https://mozilla.github.io/application-services/book/index.html) がある。

## 3. 端末別のエンジン選定

Safari と Gargantua は別のブラウザ製品で、Apple 端末ではどちらも WebKit を利用できる。Gargantua には **WKWebView** を組み込む。Chromium 側はデスクトップ向けの **Chromium Embedded Framework（CEF）** と、Android 向けのブラウザ実装を分ける。既存の Safari や Google Chrome のプロフィール、拡張機能、ログイン状態は引き継がない。[WebKit の概要](https://docs.webkit.org/Getting%20Started/Introduction.html)・[CEF の配布対象](https://github.com/chromiumembedded/cef/blob/master/docs/general_usage.md#using-a-binary-distribution)

| 端末 | 推奨する構成 | 成立条件と更新経路 |
|---|---|---|
| macOS | WKWebView ＋ CEF | 両方使う版は署名・公証した直接配布を想定。WebKit は Apple の更新、CEF は Gargantua の検証済み配布物に追従。現行の公証・配布は未完了 |
| Windows | CEF | Chromium 系を標準とし、WebKit は提供を前提にしない。CEF 本体、ホスト、補助プロセス、リソースを一組で検証 |
| Linux | CEF ＋ 適合した環境では WebKitGTK | [WebKitGTK](https://webkitgtk.org/) は独立した移植版。GTK との表示統合、プロフィール分離、配布元の更新状況を個別に確認 |
| iPhone | WKWebView を標準 | 日本は iOS 26.2 以降、EU も条件付きで代替エンジンを申請可能。承認と専用の統合が必要 |
| iPad | WKWebView を標準 | EU の条件には iPadOS を含む。日本向け iOS の許可を iPadOS に拡張解釈しない |
| Android | Chromium を優先する場合は Chromium の Android ブラウザ層を専用に統合 | デスクトップ CEF の流用を前提にしない。上流変更の影響とセキュリティ更新の到達時間を独立して検証。別系統の候補は GeckoView |

**Apple の配布条件**　App Store の審査ガイドライン 2.5.6 を基準とする。代替エンジンは対象 OS・地域、既定ブラウザ用の権限、Web 標準への適合、継続的なセキュリティ対応を満たし、Apple の承認を得た場合に限る。特定地域で許可を得ても、既製の CEF をそのまま搭載できることや、同一アプリで自由に切り替えられることまでは保証されない。[審査ガイドライン](https://developer.apple.com/app-store/review/guidelines/#software-requirements)・[日本の要件](https://developer.apple.com/support/alternative-browser-engines-jp/)・[EU の要件](https://developer.apple.com/support/alternative-browser-engines/)

**Android の分岐**　Chromium 公式は、一般の Web を閲覧するブラウザの基盤として Android WebView を推奨していない。Chromium 系の互換性を守るには、Android 向けブラウザのビルドを基にし、危険サイト対策、権限、セッション分離といったブラウザ層の機能まで検証する。これは独立した安定版 SDK の採用とは性質が異なり、上流との結合が最も強い箇所になる。**エンジンの独立性を Chromium 互換性より優先できるなら、Android はブラウザ向けの GeckoView を第一候補に切り替える。** Gecko は別のエンジンであり、プロフィール単位の分離要件は同様に検証する。[Chromium のセキュリティ FAQ](https://chromium.googlesource.com/chromium/src/+/main/docs/security/custom-tabs-faq.md)・[Android 向けビルドの区別](https://chromium.googlesource.com/chromium/src/+/main/docs/android_build_instructions.md)・[Chromium の機能分担](https://chromium.googlesource.com/chromium/src/+/main/content/README.md)・[Mozilla GeckoView](https://mozilla.github.io/geckoview/)

### 選択できる機能の決め方

コアには「希望するエンジン系統」と「必須の機能」を記録する。端末側は署名・配布条件、アダプターの版、実機で確認した機能から候補を報告する。コアが候補とプロフィールの規則を照合して選択する。例えばカメラなら、エンジンの対応、サイトへの許可、端末の OS 権限の三つが揃って初めて利用できる。

- **必須条件**はプロフィール分離、必要な一時セッション、許可要求の仲介など。一つでも欠ければその用途に提供しない。
- **追加機能**は拡張機能の形式別実行、ページ操作、開発者ツール、プロキシなど。使えない機能と理由を表示する。JavaScript の評価や画面取得は明示的な権限が必要な追加機能にする。
- **例**として、Chromium 指定のタブを日本の iPad で開く場合を考える。未対応なら希望設定を残し、WebKit で今回だけ開くか、閉じたままにするかを提示する。特定エンジンを必須にした規則や、再送できない内容なら開かない。

## 4. 更新追従を可能にする条件

**独立して更新できる範囲はエンジンごとに異なる。** 共通コアを変更せずアダプター単位で新版を評価できることを目標にする。配布版を更新する経路と、アプリ内のモジュール境界は分けて考える。

| 更新対象 | 方式 | 不具合発生時 |
|---|---|---|
| Apple の WebKit | OS と Safari の提供経路に追従。対応 OS の現行版とベータ版で回帰を調べ、起動時に利用可否を確認 | アプリから WebKit の版を戻せる設計にはしない。問題のある機能を停止し理由を表示 |
| デスクトップ CEF | 対応範囲内で Stable API の版を明示。上流の更新を検知し、版・ハッシュを固定した候補一式を作り、適合試験、署名、段階配布、再起動を経て有効化 | 配布停止、問題機能の無効化、修正版へ更新。旧版へ戻すのはデータ互換性と安全性を確認した場合に限る |
| Android や許可された iOS の同梱エンジン | アプリに同梱し、対象のストア・配布経路で更新。エンジンのネイティブコードを外から随時取得する方式を前提にしない | 更新が届かない端末では危険な版を利用不可にする。別エンジンへの移動には本人の選択が必要 |

CEF の Stable API は対応範囲内のバイナリ互換性を提供する。ページ動作、プロフィール形式、拡張機能の互換性には別途確認が要る。標準の閲覧機能は公開 API に寄せ、独自 CEF の拡張ローダーが新しい版に間に合わない場合は、その機能だけを止めて安全な閲覧版を配布できるようにする。[CEF API Versioning](https://github.com/chromiumembedded/cef/blob/b88780525f76c1c1d67d30b87e3b16bb37955175/docs/api_versioning.md#overview)・[Apple の提供経路](https://webkit.org/blog/17333/)・[App Store 2.5.2](https://developer.apple.com/app-store/review/guidelines/#software-requirements)・[Google Play の配布条件](https://support.google.com/googleplay/android-developer/answer/16559646?hl=en)

## 5. 故障時にも守る規則

**エンジン切り替えの例**　macOS で WebKit のタブを Chromium に変えるとき、同じプロフィール内で新しい閲覧セッションを作る。元のタブは切り替えが確定するまで保持する。

1. Rust がユーザーの指定、タブの版、必要な機能、ダウンロードの有無、再読み込みの安全性を確認する。自動再実行は安全と判定した GET に限る。POST、送信中のフォーム、ファイル入力、未保存の編集、状態不明のページは自動移送しない。
2. アダプターは別の領域で対象 URL を開く。準備中のセッションにダッシュボードの権限を渡さず、履歴も二重記録しない。ログインし直す必要がある場合は切り替え前に伝える。
3. 準備完了時にプロフィール、タブの版、セッション、権限を再確認する。通常タブは保存先の変更をトランザクションで確定し、表示を切り替えてから元のセッションを閉じる。確定前に失敗したら候補を破棄する。確定後に中断したら次回起動時に確定済みの記録から再構成する。

**保存領域**　サイトデータは端末、プロフィール、エンジン実装、用途（通常、プライベート、ダッシュボード）で分割する。ダッシュボードはさらに ID と資産の版で分ける。通常の同一プロフィール・同一エンジン内ではタブ間のログインを共有できる。プライベート時は一時セッションの範囲だけで共有し、履歴、復元、同期、共有キャッシュ、診断ログにも閲覧内容を残さない。ユーザーが明示的に保存したファイルは別に扱う。[WKWebsiteDataStore](https://developer.apple.com/documentation/webkit/wkwebsitedatastore)・[現行の CEF 保存境界](../../macOS/CEFBridge/README.md)

**ネットワークと外部操作**　通常のページ通信とサイトキャッシュはエンジンが所有する。現在の共有 HTTP キャッシュは、分離条件を満たす場合だけ使うオプションとし、HTTPS の復号やキャッシュ共有を切り替えの成立条件にしない。CLI、MCP、拡張機能、ダッシュボード、ワークスペースには個別の許可を与え、すべての要求をコアで再確認する。通常ページには汎用のネイティブ API を公開しない。ターミナルと外部操作サーバーは全 OS の必須機能に含めない。

**端末間の引き継ぎ**　必要なら、同意したプロフィールのブックマーク、表示名、希望エンジン、再度開けるタブの URL などを対象に、任意の同期サービスを接続する。URL に秘密を含む可能性があるため、引き継ぐタブは本人が選択し、対象を制限する。変更 ID と削除記録で重複適用・削除済みデータの復活を防ぐ。Cookie、秘密鍵、認証情報、ファイル参照、サイトへの許可、プライベートタブ、DB ファイルは同期しない。オフライン閲覧を同期の成否に依存させない。

## 6. 現行 macOS 実装からの根拠

調査対象はコミット `2d997cf`。以下はコードと設計文書から読める範囲で、実機試験の結果を含まない。

| 確認した現状 | 完成形への示唆 |
|---|---|
| [ADR-0001](../../macOS/Documentation/ADR-0001-platform.md) は初期コアに Swift を採用。[Package.swift](../../macOS/Package.swift) は macOS 14 向けで、Core のターゲットは独立している | Rust 採用は新たな設計判断。現在の状態モデルと既存の契約を評価の起点にする |
| [BrowserState.swift](../../macOS/Sources/GargantuaCore/BrowserState.swift#L387) に再送可否・切り替えの準備と確定、[BrowserAppModel.swift](../../macOS/Sources/GargantuaApp/BrowserAppModel.swift#L811) に切り替え条件・候補の起動、[Runtime](../../macOS/Sources/GargantuaRuntime/GargantuaRuntime.swift#L402) に永続化と復旧が分かれている | 画面から呼ばれた場合も CLI から呼ばれた場合も同じ条件で切り替えを確定する。画面は表示面の着脱に集中する |
| [EngineContracts.swift](../../macOS/Sources/GargantuaEngine/EngineContracts.swift#L649) はセッションとアダプターを定義。[MacEngineSurface.swift](../../macOS/Sources/GargantuaEngine/MacEngineSurface.swift) が表示面を分離。一方、[コアの設定](../../macOS/Sources/GargantuaCore/BrowserModels.swift#L60) は WebKit と Chrome に固有の項目を持つ | 共通の選択条件と、実装ごとの設定を別管理にする。エンジン追加でコアの分岐を増やさない |
| [SQLite リポジトリ](../../macOS/Sources/GargantuaData/SQLiteBrowserRepository.swift#L301) はタブと履歴を一括保存。[WorkspaceService](../../macOS/Sources/GargantuaWorkspace/WorkspaceService.swift#L96) は macOS の権限付き参照とファイルの同一性を検証する | 前者の整合性を共通化し、後者の権限と実行を OS に残す。保存先ごとに書き込みの責任者を一つに決める |
| [WebKit](../../macOS/Sources/GargantuaEngine/WebKitEngineAdapter.swift#L78) は一時ストアをプロフィールで再利用。[CEF](../../macOS/CEFBridge/Sources/GargantuaCEFBridge.mm#L435) は一時コンテキストを呼び出しごとに生成。[プロフィール保存](../../macOS/Sources/GargantuaRuntime/GargantuaRuntime.swift#L180) と [ナビゲーション保存](../../macOS/Sources/GargantuaRuntime/GargantuaRuntime.swift#L340) は別経路 | 一時タブ間の共有範囲と、アプリ側の非永続化を別々に検証する。エンジンの一時モードだけで、履歴や復元データが残らないとは判断できない |
| [CEF 配布版](../../macOS/cef.version.json) は upstream 150.0.11 を固定。[独自 C ABI](../../macOS/CEFBridge/include/GargantuaCEFBridge.h#L17) は v3。[ビルドスクリプト](../../macOS/scripts/build-cef-bridge.sh) と [CMake 設定](../../macOS/CEFBridge/CMakeLists.txt) に CEF の Stable API 版の明示指定は見当たらず、[Keychain 名の置換](../../macOS/scripts/brand-cef-keychain.sh) にも依存 | 独自 ABI、CEF の API 版、実際の配布物の版を区別する。上流の既定は Experimental。新版での鍵・ログイン保持と独自拡張の動作は別々に確認する |
| [実装状況](../../macOS/Documentation/ImplementationStatus.md) と [ADR-0002](../../macOS/Documentation/ADR-0002-chromium.md) によれば、CEF の補助プロセスはあるがプロフィール別ホスト分離は未確定。汎用プラグインも契約・符号化の段階 | Rust コアや専用ホストを現行機能と扱わない。権限の分離と独立更新は、それぞれ別の試験で確認する |

## 7. 採用を判定する実機試験

| 試験 | 合格条件 |
|---|---|
| 同一の操作列を各 OS で実行 | URL ルール、外部 URL のプロフィール選択、許可・拒否、確定したタブの結果が対応機能の範囲で一致する |
| プロフィール A・B、プライベート、ダッシュボードを並行使用 | Cookie、サイトデータ、権限、履歴、キャッシュが意図した範囲を越えず、終了・再起動後も同じ規則が成立する |
| 切り替え中に候補を強制終了し、古い通知を遅延送信 | 元タブを保持し、履歴を重複させず、POST を再送しない。確定後の再起動結果も一意に決まる |
| CEF の更新、OS の更新、独自拡張の不適合を別々に再現 | 適合する機能は継続し、不適合な機能は明示して停止する。既存プロフィールの鍵とデータが維持される |
| 保存中の権限取消、容量不足、端末の中断・復帰 | 許可外の書き込みや成功の誤表示がなく、保存状態と UI が再び一致する |
| 実機で IME、読み上げ、ドラッグ、タッチ、GPU 復帰を確認 | 文字入力やスクロールがコアの応答待ちにならず、エンジン障害が他のプロフィールに伝播しない |

最も不確実なのは、Android で Chromium の更新とブラウザ機能を両立できるか、デスクトップで CEF ホストを分離しても入力とアクセシビリティを維持できるかの二点。Apple の代替エンジンは、これらの技術検証と別に配布許可が成立条件になる。
