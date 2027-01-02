# macOS 版の実装状況

最終更新: 2027-01-01

この表は、コードで動作する初期macOS実装、同梱済みCEFの境界、release前のhardeningを区別する。未同梱のServoを利用可能と偽装せず、対応adapterが実際に接続されたときだけcapabilityを公開する。

## マルチデバイス移行

共通のドメイン判定と保存を [Rust コア](../../core/README.md) へ移しました。`GargantuaCore` と `GargantuaData` は同じ接続を共有する Swift の型付きクライアントです。アプリは `~/Library/Application Support/Gargantua-v2`、単独サーバーは `Gargantua-StandaloneAgentServer-v2` に新しい DB を作成します。旧版の DB を上書きしません。

`make native-probe` は同じタブの WebKit と CEF の往復、切替中のタイトル変更と元ページの移動、プライベートタブの破棄、Rust サービス終了後の復元、履歴の重複防止を検査します。`make cef-lifecycle` は別のプロフィールの Cookie とローカルストレージ、ダウンロード、終了を確認します。[他の端末の適合試験](../../docs/06-verification/README.md) も参照してください。

`make universal-preview` は Apple Silicon と Intel を含む検証用 ZIP を作ります。両 CPU のネイティブバイナリ、CEF の起動資源、署名を検査し、展開した状態で Rust サービス、CLI、読み取り専用 MCP の試験を実行します。配布用の署名と公証は別途必要です。

## PC の共通 UI

[Tauri の外枠と内部画面](../../docs/02-bridges/03-ui/README.md)を既定にしました。WebKit と Chromium の表示面は引き続きネイティブビューです。`DesktopUI` と `DesktopSnapshot` がタブ状態と操作を Swift 側に接続します。編集対象は 4 画面の HTML と CSS です。ヘッダー中央に移動ボタンとアドレス欄をまとめ、タブ一覧を表示・非表示にできます。タブ一覧で種類を選んで「開く」を押します。設定とエージェントも複数開けます。すべてのタブの ID と順序はコアが管理し、アドレス欄からの遷移は選択中のタブに反映します。タブやアドレス欄の配置は、標準の外枠をもとに HTML と CSS で変更できます。通常プロフィールごとに表示モードを保存し、標準ではシステムに追従します。ライトとナイトの両方の配色を保持し、未編集の標準ホームにも表示時に反映します。ダッシュボードの資産や権限とは別に管理します。

設定一覧の右上で、使用中のプロフィール（10 項目）と「グローバル」（8 項目）を切り替えます。一覧と「ほかの設定」は同じ対象の項目を表示します。全 18 ページを Tauri の同じ Settings WebView で開きます。見出し、ナビゲーション、絞り込みと本文を HTML と CSS で変更できます。パスワードや登録キーの入力、権限の確認にはホストの専用画面を使います。[設定一覧と管理ページの移動](../../docs/02-bridges/03-ui/README.md#設定タブ内の移動)は `BrowserAppModel` が管理し、Web サイトの履歴やセッションから独立しています。署名済みアプリの試験で、対象ごとの項目、各項目のアドレス、HTML と CSS の差し替え、旧デザインの互換性、ER図、表示位置、タブ数、シートの有無、戻る・進む、タブを閉じたときの履歴破棄を検査します。

`make quality` は署名したアプリを使って標準の縦タブ、AppKit の操作ボタンとアドレス欄の位置、設定の編集導線と CSS を変えた外枠のプレビュー、システムの外観への追従と固定、両配色のプレビュー、標準ホームとフォルダタブ、閲覧セッションの保持、複数の設定タブの移動履歴、エージェントの選択と下書きの分離、URL 入力後のタブ ID、タブの並び替えも検査します。

## エンジンとBrowser Core

| 要件 | 初期実装 | 状態 |
|---|---|---|
| WebKit adapter | `WKWebView`、profile別`WKWebsiteDataStore`、native surface、navigation、permission、download、automation | 動作。ephemeral profileは全tabで一つのnon-persistent storeを共有し、dashboardは通常閲覧storeと分けたrevision別non-persistent storeで描画する |
| Chromium adapter | 固定・検証済みCEF、versioned C ABI、native child `NSView`、profile別`CefRequestContext`、navigation、input、automation | 動作。外部Chrome、headless screenshot surface、CDP sidecarは使わない。dashboard revisionは通常profileのpersistent contextから分けたin-memory contextで描画する |
| 配布版Chromium | CEF Framework、Objective-C++ bridge、5種類のHelper app、license、nested signing、capability gate | ad-hoc previewと安定したApple Development署名buildが動作。Universal 版の Developer ID 署名と公証、App Sandbox適用範囲がrelease gate |
| engine plugin | manifest DTO、ABI version、length-prefixed message codec、bundle外path拒否、Servo promotion gate | schema/codecのみ。`signatureRequirement`検証、digest list、code identity、host launcher/handshakeは未実装で、discovery結果はEngineRegistryへ接続しない |
| engine非依存Core | profile、window、tab、history、bookmark、download、permission、dashboard、extension、routing | 動作 |
| capability | opaqueな`EngineCapability`とformat固有load capability。未接続機能はmanagerで明示拒否 | 動作 |
| engine switch | sourceを維持した二相commit、同URL、L2参照metadata、失敗rollback、履歴抑止 | HTTP(S)とdashboardで動作。dashboardはlogical URLを維持したままWebKit/Chromium間で再構築する。L2参照はpin/leaseではなく、HTTP proxy cache hitを利用するbest-effort metadata。page単位reuse reportは未実装 |
| 二層cache | engine native L1 + profile partition付き認証loopback proxy/L2 HTTP cache | HTTP GETの限定実装。`no-store`/private/credential、freshness、対応可能な`Vary`を検査し、206/未知`Vary`は保存しない。top-level-site partition、validator再検証、完全なRFC 9111 corpusは未実装。blind HTTPS CONNECT bodyは共有しない |

## プロフィール、ダッシュボード、データ

| 要件 | 初期実装 | 状態 |
|---|---|---|
| 任意数profile | 作成、名前変更、preferred engine、削除、profile別native store/DB/cache/dashboard/extension | 動作。削除中tombstoneで新規tab/data/workspace/processを拒否し、進行中session/proxy/editor/terminalをdrainしてからprivate stateを消す。失敗時はprofileを残してgateを解除し再試行可能。export付き多service transactionとaudit retention policyは未実装 |
| URL routing | exact/origin/host/path/scheme rule、明示default、競合時chooser | 動作 |
| 外部URL chooser | app URL event、Finder Internet Location、アプリ内gatewayへ接続したCLI/MCPで、明示rule/defaultがなければchooser。HTTP(S)/host/長さ/credentialをbrokerで再検証し、cancel、0-profile作成導線、要求元表示、queue上限/期限を持つ | アプリ内flowで動作。standalone headless serverにはchooser UIがない |
| dashboard customization | `index.html`を含むHTML/CSS/JS directoryを検証し、profile専用revisionへ取り込み、profile別loopback originから選択engineへ配信 | WebKit/Chromium双方で動作。WebKit固有内部ページではなく指定engineの通常HTML/JSとして描画する。logical/physical URL mapping、private renderer storage、Host/token/openat/size/deadline/CSP/navigation gateを持つ。asset digestとowner書換不能なimmutable manifestは未実装 |
| dashboard API | bookmark、history、profile内tab、structured data、workspace tree/read/search/write、agent statusを個別grantでbroker | WebKit reply bridge／Chromium Runtime bindingで動作。live tab/session、profile、dashboard ID、asset revisionを検証し、asset revision更新時はgrantを継承しない。agent invoke、data quotaは未実装 |
| SQLite | Rust のスキーマ v4 とチェックサム、foreign key、profile query boundary、owner/namespace/schema version/permission metadata付き任意JSON | owner/profile/namespaceとoperation scopeは強制。recordごとに任意ACLを設定するAPI、quota/CASは未実装。`data.list/query`はnamespace必須 |
| 履歴とダウンロード | 履歴と取得状況を同じ設定ページで切り替える | 初期表示は履歴。履歴の消去操作は履歴の表示中に限る |
| ブックマーク | 一覧と設定を切り替える | 一覧からブックマークやフォルダを追加し、設定で保存先の選択と既存項目の編集を行う。保存後は一覧に戻る |
| 設定のデータベース | テーブルの定義とリレーションを読み取り専用で表示 | カードの上の「表示形式」で、ER図の 1 枚（初期表示）とテキストの 2 枚を切り替える。図で選んだテーブルの列定義と CREATE 文をテキストで確認できる |
| browser library | history transition、bookmark、download metadata、権限のprofile永続化と設定UI | 動作 |

## Workspace、外部操作、拡張機能

| 要件 | 初期実装 | 状態 |
|---|---|---|
| Workspace Broker | NSOpenPanel、security-scoped bookmark、root FD固定、`openat(O_NOFOLLOW)` component walk、device/inode/hardlink検査、tree/read/write/search/diff | 動作。root device/inodeを永続化し、metadata更新とrevoke rollbackでも元FD authorityを保持する。復元時にidentityを証明できないgrantはstickyな再選択必須状態にし、同pathの別inodeへ自動再bindしない。writeは固定parent FD内のowner-private tempを`fsync`して`renameat`し、既存modeからset-id bitsを除いて保持する。cross-device mountは別root grantがない限り辿らない |
| terminal | shellを介さないallowlist command、cwd/env/output/time limit、専用grant、workspace/profile別process・子孫追跡とshutdown/revoke回収 | 動作。権限縮小時は新規起動を先にgateして既存processを回収し、再付与の永続化後だけgateを解除する。PIDとkernel start timeを照合して無関係な再利用PIDをsignalしない |
| OpenVSCode Server | user-selected executableのSHA-256 pin、workspace別process、loopback/random token、`0600` token file、専用アプリ内surface | 動作。binaryの自動取得はしない。起動待機中、権限縮小、shutdown/revoke中の再起動を拒否して確認済み子孫だけを回収する |
| HTTP/WebSocket | IPv4 loopback、Bearer、instance ID、Host/Origin/peer検査、scope/resource/origin boundary、connection/in-flight/body/frame/assembly/idle/lifetime上限 | 動作。principal/operation別rate quota、handler execution deadline/cancellation、Keychain token rotationは未実装 |
| CLI/MCP | owner-only token、CLI、read-only MCP既定、mutation tool opt-in | アプリ内gatewayはdiscovery可能。standaloneの別rootは明示endpointが必要。短期step-up token発行は未実装で、`--allow-mutations`だけでは権限を増やさない |
| page agent | HTML取得、evaluate、click/type/scroll、screenshot、engine capability gate | 動作 |
| audit | request単位の認証・認可・開始・成功・失敗をSQLiteへ保存し、専用`audit.read` commandで照会 | phase/command/principal ID/remoteは保存。Runtime解決済みのprincipal kind、transport、profile、具体resourceを一つのcanonical traceへ結ぶ処理は未実装で、現状のaction/resource/profile filterは手動追加event以外では限定的 |
| extension manager | Chromium/WebKit/Gargantua manifest取込、managed copy、profile binding、enable、権限、互換性、update再同意。data/page/workspace/DevToolsとnetwork/agent authorization gateをprofile単位でbroker | manager/brokerは動作。external network/agentの具体clientとGargantua extension hostは未実装 |
| native extension execution | Chromeはcustom CEF private ABI、WebKitは`WKWebExtensionController`へ接続するformat adapter gate | Chrome側はprofile別設定、managed package同期、全unpacked無効化後の許可済み集合再適用、CEF patch/build/package provenance、実CEF profileでload/実行/profile分離/disable/re-enable/resetを確認するarchitecture別conformance hostとreceipt gateまで実装。現行`cef.version.json`はupstream binaryのためloader capabilityは明示unavailableで、arm64/x86_64 custom artifactの実ビルドとconformance実行後に切替える。WebKit native loaderは未実装 |

## プロセス境界

初期previewで実際に別processになるもの:

- WebKit renderer/network process（WebKit管理）
- CEF管理のChromium renderer/network/GPU/storage Helper process
- workspace単位のOpenVSCode Server
- isolated headless root専用のstandalone Automation/Agent Server、CLI、MCP
- main appへ動的linkされるCEF bridgeと、署名済みの5種類のCEF Helper app

Core/Data は `Contents/Helpers/gargantua-core` で動作します。ヘルパーの署名、識別子、実行中プロセスを照合してから、専用パイプでバージョン付き JSON-RPC を交換します。Network Service とアプリ内 Automation Gateway は Swift の actor です。CEF の描画・ネットワーク・GPU・ストレージは CEF Helper が担当します。詳細は [ADR-0006](ADR-0006-rust-core-and-native-hosts.md) にあります。

CEFの外部trafficは認証付きloopback proxyを通す。Chromium Network Serviceがbrowser生成前に接続して認証callbackを発火できない場合に限り、socketのTCP tuple、main appの直接child PID、bundle内Helperのexact path、designated code requirement、running code validityを照合してcredentialless requestを許可する。headerがある場合は常にtokenを検証する。

primary data rootにはowner-only process leaseを置き、同一processを含む二つ目のRuntime openを
SQLite接続・download recovery・cache初期化より前に拒否する。standalone serverのdefault rootは
アプリrootと分離され、`Gargantua.app`のrootを指定しての起動も拒否される。live browser stateの
外部操作は必ずアプリ内gatewayへ接続する。

`make app`が生成するartifactはInfo.plistで`GargantuaBuildFlavor=cef`、
`GargantuaEmbeddedCEF=true`と明示する。CEF revision/SHA-256、license digest、Framework/Helper、
Keychain service marker、nested signatureをbuildと検証scriptで強制する。Developer ID/notarization、
Universal 版の配布確認、App Sandbox適用範囲、engine pluginの署名・digest gateはrelease blockerである。

`Gargantua.xcodeproj`はexact pinしたXcodeGenから生成するnative Application targetを持ち、Cmd+Bで
UI本体とdashboard資源を含む`Gargantua.app`を生成する。`project.yml`とSwiftPMのApp依存モデル、
二回生成の決定性、commit対象projectとの差分、実際の`xcodebuild`をCI gateにする。CLI/MCP、
standalone agent、CEF bridge/Framework/Helperを同梱してnested signingまで検証する完全なbuildは`make app`が担う。
Team IDを持たないad-hoc Hardened Runtime署名では、Xcodeの分割`debug.dylib`だけでなく個別署名した
CEF bridge/framework/Helperもlibrary validationが同一teamと認識しない。native targetは
`ENABLE_DEBUG_DYLIB=NO`で単一実行ファイル化し、Xcodeと`make app`のローカルpreviewに限って
Library Validation例外をmain appとCEF Helperへ付与する。`SignedDebug`と`make development-app`は
Apple Developmentの同じsigning identityでnested codeを署名し、このpreview例外を使わない。
Developer ID buildも同じ署名境界を引き継ぐ。

## 意図的な非目標

- DOM、JavaScript heap、WebSocket、file input、POST bodyをengine間で移送しない。
- TLSを終端して全HTTPS responseを強制共有しない。
- Chrome Web Store/Safari extensionの完全互換を名乗らない。
- userの既存Chrome profileやDevTools sessionへattachしない。
- 未検証ServoをWebKit/Chromiumと同格表示しない。
