# Gargantua アーキテクチャ

状態: Accepted（未実装部分は [Roadmap.md](Roadmap.md) に記載）
最終更新: 2026-07-11

## 1. 目的と原則

Gargantua は、WebKit と Chromium をプロフィール／タブ単位で選べるローカルファーストのブラウザである。エンジン差を隠すことではなく、共通にできるブラウザ状態だけを Browser Core が所有し、差分は capability として正直に公開することを設計原則とする。

次を不変条件とする。

1. Web ページ、ダッシュボード、拡張機能、CLI、MCP agent はすべて principal として認証・認可される。
2. プロフィールをまたぐ Cookie、権限、履歴、任意データ、キャッシュの暗黙共有をしない。
3. エンジン切替は DOM / JavaScript heap の移送ではない。同じ論理プロフィール、URL、再利用可能な取得済み表現から新しい browsing context を再構築する。
4. エンジン固有 API を lowest-common-denominator に押し込めない。利用側は capability を問い合わせる。
5. ローカルファイルと terminal は Web ページから直接見えない。Workspace Broker が security-scoped bookmark と grant を検証する。
6. 外部 URL を、ユーザーが明示していない既定プロフィールへ勝手に入れない。
7. すべてのプロセス間契約を versioned message とし、macOS 固有 IPC を Core の public model に漏らさない。

## 2. レイヤー

```text
macOS UI (SwiftUI App lifecycle + AppKit bridges)
  ├─ Browser Core (pure Swift actors, engine/OS independent policy)
  ├─ Rendering Engine SPI
  │    ├─ WebKitAdapter -> WKWebView / WKWebsiteDataStore
  │    ├─ ChromiumAdapter -> C ABI -> Objective-C++ -> CEF host
  │    └─ EnginePluginAdapter -> versioned out-of-process plugin protocol
  ├─ Data Service -> system libsqlite3
  ├─ Network Service -> loopback forward proxy + shared HTTP cache
  ├─ Dashboard Service -> profile別loopback asset origin + volatile URL mapping
  ├─ Workspace Service -> OpenVSCode Server + scoped bridge
  └─ Automation Gateway -> HTTP / WebSocket / CLI / MCP
```

依存方向は常に外側から内側である。`GargantuaCore` は AppKit、WebKit、CEF、SQLite、HTTP server を import しない。OS adapter は Core の command / event / value object に依存できるが、Core が OS adapter に依存してはならない。

### 2.1 初期ターゲットの責務

| ターゲット | 所有するもの | 所有しないもの |
|---|---|---|
| `GargantuaCore` | profile、window、tab、history、bookmark、download、route、permission policy | `NSView`、Cookie DB、CEF handle、SQLite handle |
| `GargantuaEngine` | adapter protocol、engine session、capability、engine event | profile routing、永続化、権限判断 |
| `GargantuaData` | migration、repository、任意データ namespace | UI、engine object、raw external SQL |
| `GargantuaNetworkService` | RFC 9111 cache policy、partition、proxy、resource lease | Cookie、認証 token、navigation policy |
| `GargantuaAutomation` | JSON-RPC envelope、principal、scope、audit context | command の業務ロジック |
| `GargantuaWorkspace` | workspace grant、file/search/diff/terminal bridge | 任意の home directory access |
| `GargantuaExtensions` | install metadata、format adapter、grant mapping | 無条件の page / filesystem access |
| `GargantuaApp` | window lifecycle、profile chooser、composition root | 永続化ロジックの直書き |

## 3. macOS UI

アプリ lifecycle と宣言的な chrome（toolbar、tab strip、profile chooser、settings）は SwiftUI を使う。実ブラウザ surface、first-responder、menu、drag-and-drop、複数 window、CEF の native bridge は AppKit を使う。Apple は `NSHostingView` を AppKit view hierarchy に SwiftUI を載せる bridge として提供しているため、この混成は公開 API 上の通常構成である（[NSHostingView](https://developer.apple.com/documentation/swiftui/nshostingview)）。

`BrowserSurfaceView` は SwiftUI から見える単一 abstraction だが、内部では次を切り替える。

- WebKit: `NSViewRepresentable` が `WKWebView` を所有する。
- CEF 初期 bridge: Objective-C++ wrapper が返す `NSView` または開発用 placeholder。
- CEF 分離後: engine host の off-screen rendering を `IOSurface` / Metal view に合成し、入力 event を IPC で戻す。

SwiftUI の view identity を tab identity と混同しない。tab actor が engine session handle を所有し、view の再生成だけで navigation context を破棄しない。

## 4. Browser Core

Browser Core は Swift 6 の actor で mutable state を直列化する。モデルは `Codable & Sendable` に限定し、将来の Kotlin / Rust / TypeScript client から扱える JSON schema を併記できる形にする。

主要 actor は次のとおり。

- `BrowserCoordinator`: command の入口、window / tab lifecycle
- `ProfileManager`: profile、明示的 default、URL rule、engine preference
- `NavigationCoordinator`: policy、popup、download、history commit
- `EngineRegistry`: descriptor / capability / plugin protocol negotiation
- `PermissionBroker`: principal、grant、resource boundary、consent
- `DataBroker`: repository と namespace API の唯一の入口
- `WorkspaceBroker`: bookmark、path containment、terminal grant
- `AutomationBroker`: transport-independent command dispatch と audit

UI からの直接 repository 呼び出しも避け、ユーザー UI を `principal.kind=user` として同じ policy path に通す。ただしユーザー click であることは `userGesture` として伝え、agent と同じ扱いに偽装しない。

## 5. Rendering Engine Adapter

adapter は lifecycle と最小限の navigation surface を共通化し、それ以外を capability と namespaced operation で公開する。

```swift
protocol RenderingEngineAdapter: Sendable {
    var descriptor: EngineDescriptor { get }
    func makeSession(configuration: EngineSessionConfiguration) async throws -> EngineSession
}

protocol EngineSession: Sendable {
    var events: AsyncStream<EngineEvent> { get }
    func makeTab(_ request: CreateEngineTabRequest) async throws -> EngineTabHandle
    func close() async
}
```

実際の protocol は payload size、cancellation、timeout、protocol version を含める。engine-specific operation は例えば `chromium.devTools.attach` や `webkit.contentRuleList.install` とし、存在しない機能を疑似実装しない。

### 5.1 capability

最低限、以下を独立に advertise する。

- embedded surface / off-screen surface
- JavaScript evaluation
- screenshot / PDF / print
- page automation / accessibility tree
- developer tools / CDP
- request interception / response filtering
- proxy configuration
- WebExtension format (`chromium.mv3`, `webkit.web-extension`)
- content blocking
- media / WebRTC / DRM
- download interception
- profile-persistent storage / ephemeral storage

capability には単なる Boolean だけでなく、version と制約を持たせる。例: `screenshot: {formats:[png], maxPixels:...}`。

### 5.2 WebKit

プロフィールごとに UUID を固定し、`WKWebsiteDataStore.dataStore(forIdentifier:)` を使う。Apple は persistent profile store として identifier 付き data store を明示している（[WKWebsiteDataStore](https://developer.apple.com/documentation/webkit/wkwebsitedatastore)）。private profile は `nonPersistent()` を使う。Cookie は同 data store の `WKHTTPCookieStore` に残り、Core DB に平文複製しない（[WKHTTPCookieStore](https://developer.apple.com/documentation/webkit/wkhttpcookiestore)）。

`WKURLSchemeHandler` は WebKit が扱わない custom scheme 用であり、通常の HTTP(S) を万能に横取りする API として設計しない（[WKURLSchemeHandler](https://developer.apple.com/documentation/webkit/wkurlschemehandler)）。permission prompt は `WKUIDelegate` から Permission Broker へ移譲する。WebKit が提供する camera / microphone 等の delegate callback も profile grant を確認してから応答する（[WKUIDelegate](https://developer.apple.com/documentation/webkit/wkuidelegate)）。

### 5.3 Chromium / CEF

配布版の Chromium adapter は CEF を固定 revision で同梱する。CEF は Chromium/Blink の複雑さを C/C++ API と release branch / binary distribution の背後に隠し、third-party embedding を主目的にしている（[CEF project](https://github.com/chromiumembedded/cef)、[General Usage](https://chromiumembedded.github.io/cef/general_usage)）。Swift は CEF header を直接 import せず、versioned C ABI の薄い wrapper を呼ぶ。

プロフィールごとに `CefRequestContext` と固有 `cache_path` を作る。空 path は incognito になるため、永続 profile で空を許可しない（[CefRequestContext](https://cef-builds.spotifycdn.com/docs/150.0/classCefRequestContext.html)）。CEF の macOS bundle は framework と Helper app を要求し、renderer / GPU 等を複数 process で動かすため、その構造を署名・notarization pipeline に含める。詳細は [ADR-0002-chromium.md](ADR-0002-chromium.md)。

CEFを同梱したappだけがChromium capabilityを公開する。通常のSwift build/testは大きなCEF artifactを取得せず、CEFがない実行面ではChromiumをunavailableとして扱う。外部Chrome、既存user profile、remote-debugging endpointにはattachしない。

## 6. Profile と routing

profile は任意数作成でき、次を論理的に所有する。

- engine preference と engine ごとの backing store
- Cookie / login state / site permission
- history / bookmark / download metadata
- extension installation binding と grant
- dashboard assets / grant / arbitrary data namespace
- workspace bookmark と agent grant

外部 URL の選択順は固定する。

1. 呼出元が profile と engine を明示し、その principal に権限があれば採用。
2. ユーザーが有効化した URL rule に一意に一致すれば採用。
3. ユーザーが明示的 default profile を設定していれば採用。
4. それ以外は profile chooser を表示し、cancel 可能にする。

「最初に作った profile」や「最後に使った profile」を暗黙 default にしない。rule は exact URL、origin、host suffix、path prefix の構造化 matcher とし、曖昧な regex の自動実行を初期版では許可しない。同 priority で競合した場合も chooser に戻す。

### 6.1 Cookie と login state

各 engine の native store が authoritative である。engine 切替時に Cookie の同期を選べる `CookieBridge` を profile 内だけに設けるが、初期版は既定で off とする。WebKit は cookie の列挙・設定 API を持つ一方（[WKHTTPCookieStore](https://developer.apple.com/documentation/webkit/wkhttpcookiestore)）、partitioned cookie や engine 固有 policy は完全に round-trip できないためである。

同期を有効にした profile でも、対象 URL に一致する RFC cookie 属性だけを memory 上で移送し、SQLite / audit log に値を残さない。IndexedDB、service worker、Cache Storage、TLS client certificate、password manager は同期しない。切替後に login が維持される保証ではなく best effort と UI に表示する。

## 7. エンジン切替

切替は compatibility 回避と開発テスト向けであり、通常 navigation の推奨操作にはしない。

```text
source tab
  -> navigation を freeze
  -> URL / profile / GET-safe navigation metadata / resource leases を snapshot
  -> target capability と profile backing store を検証
  -> target engine tab を新規作成
  -> 同じ URL を load（利用可能な L2 cache representation を pin）
  -> load 完了後に scroll position を best effort 復元
  -> 成功後 source surface を破棄、失敗時 source を resume
```

次は移送しない。

- DOM、JavaScript heap、WebSocket、WebRTC、service worker 実行状態
- unsaved form、file input、ページ内 permission prompt
- POST body、streaming upload、download の途中状態
- DevTools session

最後の navigation が POST 等の非冪等操作なら自動 replay を禁止し、同 URL の GET 再読込になることとデータ消失の可能性を確認する。target 作成が失敗するまでは source tab を破棄しない。

実装では各navigationにUUID、transition、history record policy、`safeGET / requiresUserConfirmation / prohibited` replay safetyを付与する。WebKitは`WKNavigationType`、HTTP method、server redirectから、Chromiumは`Network.requestWillBeSent`、`Page.frameNavigated`、`Page.navigatedWithinDocument`、lifecycle eventから同じ契約へ正規化する。未知methodと旧形式tabは安全と推測せず、engine switchをfail-closedにする。

完了eventのUUIDをhistory IDとして使い、tab payloadとhistory rowを単一SQLite transactionでupsertする。同じnavigationの遅延title callbackは同じrowを更新するため、重複historyを作らない。address barは外部openのdefault profileを流用せず、明示承認済みURL ruleの最高priority outcomeが一意な場合だけprofile/engineを変更する。同一profile内ではdashboardから検索へ移る場合も現在のtab engineを維持し、別profileへrouteする場合だけtarget profileのpreferred engineを使う。

## 8. 二層 cache と Network Service

L1 は各 engine の標準 cache である。WebKit の `WKWebsiteDataStore` と CEF の profile `cache_path` を維持する。L2 は profile partition 付きの shared local HTTP cache / forward proxy である。

```text
WebKit L1 ─┐
           ├─ loopback forward proxy ─ L2 metadata/body store ─ origin
CEF L1 ────┘
```

macOS 14 以降は `WKWebsiteDataStore.proxyConfigurations` と Network framework の `ProxyConfiguration(httpCONNECTProxy:)` を設定できる（[WK data-store proxy](https://developer.apple.com/documentation/webkit/wkwebsitedatastore/proxyconfigurations-6g21z)、[ProxyConfiguration](https://developer.apple.com/documentation/network/proxyconfiguration)）。CEF は `--proxy-server` または request context preference を使う（[CEF proxy resolution](https://chromiumembedded.github.io/cef/general_usage#proxy-resolution)）。fail-open は既定で禁止し、Network Service が停止したときは UI で再起動または明示的 direct mode を選ぶ。

L2 は [RFC 9111](https://www.rfc-editor.org/rfc/rfc9111.html) に従い、method、status、`Cache-Control`、`Vary`、validator、freshness を評価する。cache key は少なくとも profile partition、top-level site partition、URL、method、`Vary` 対象 header を含む。`no-store`、private response、Authorization 付き request は仕様上許可された場合を除き保存しない。Cookie / Authorization 値を key や log にそのまま書かない。

重要な制約として、HTTPS の HTTP CONNECT は blind tunnel である。RFC 9110 も CONNECT 成功後を双方向の blind forwarding と定義し、RFC 9111 は tunnel が cache として働けないことを明記する（[RFC 9110 §9.3.6](https://www.rfc-editor.org/rfc/rfc9110.html#name-connect)、[RFC 9111](https://www.rfc-editor.org/rfc/rfc9111.html)）。従って通常 mode で「すべての HTTPS body を engine 間で byte-identical に再利用する」とは約束しない。

- HTTP と Network Service 自身が取得した cacheable GET は L2 body を再利用できる。
- CEF request interception で観測可能な response は、policy が許す範囲で L2 を populate できる。
- 公開 WebKit APIでは通常 HTTP(S) の任意 response substitution を前提にしない。target WebKit が L2 body を利用できない場合は同 URL を revalidate / refetch する。
- TLS 終端による capture/replay は、system-wide CA を導入しない test-only feasibility 項目とする。certificate pinning、client certificate、HSTS、private/no-store response を壊し得るため通常 browsing では無効にする。

この制約は「同じ URL と取得済み資源を使う」という目標を、利用可能な資源について決定論的に実施し、不可能な場合を telemetry / switch report に明記するという意味で満たす。黙って安全境界を下げない。

## 9. データ層

詳細は [ADR-0004-data-and-network.md](ADR-0004-data-and-network.md)。初期版は system `libsqlite3` を薄い Swift actor repository で包み、外部 ORM を必須にしない。

初期 repository は、transaction をまたぐ profile / window / tab 更新を単純にするため primary DB を一つにする。profile 境界は全対象 table の `profile_id`、foreign key、repository query、Permission Broker の四層で強制する。engine native store と Network cache body は別 directory / store に置く。

```text
Application Support/Gargantua/
  browser.sqlite                         # profiles, tabs, history, grants, arbitrary data, audit
  Profiles/<profile-id>/WebKit/...        # WebKit identifier mapping only; native filesはWebKit管理
  Profiles/<profile-id>/CEF/...           # CEF request-context root
  Network/cache.sqlite                    # cache metadata
  Network/bodies/<sha256>                 # content-addressed bodies
```

単一 file は暗号学的隔離ではないため、Data Service と authorization が強制境界である。profile 別 file sharding は export/delete 性能、database size、threat model が必要性を示した時点で migration を追加する。secret token、private key、raw cookie 値は Keychain に置く。Apple は Keychain を小さな secret の暗号化 storage として提供している（[Keychain Services](https://developer.apple.com/documentation/security/keychain-services)）。

primary DB の論理 table は以下を基準とする。

| table | 主な列 |
|---|---|
| `schema_migrations` | `version`, `name`, `checksum`, `applied_at` |
| `profiles`, `windows`, `tabs` | identity、`profile_id`、query columns、encoded payload |
| `history` | `id`, `profile_id`, `url`, `title`, `visited_at`, payload |
| `bookmarks` | `id`, `parent_id`, `title`, `url`, `sort_order`, timestamps |
| `downloads` | `id`, `tab_id`, `source_url`, destination broker token, state, byte counts |
| `permission_grants` | principal, scope, resource selector JSON, decision, expiry |
| `dashboards` | id, entry point, asset revision, schema version |
| `extensions` | id, format, version, manifest digest, enabled state |
| `workspaces` | id, bookmark reference, display name, granted operations |
| `arbitrary_data` | profile、namespace、owner kind/id、key、schema version、payload |
| `audit_log` | append-only sequence、actor/action/resource/profile/outcome、redacted payload |

任意データは `profile + owner principal + namespace + key` を必須境界にする。raw SQL endpoint は通常 API に出さず、namespace 内の get/list/put/delete と parameterized query DSL を提供する。明示的 developer grant の read-only SQL も別 connection / authorizer / timeout / row limit を通し、Core table と `ATTACH`、PRAGMA、filesystem function を拒否する。

## 10. Dashboard

dashboard asset はprofile directory内にrevision単位で保存する。dashboardはWebKit専用の「内部ページ」ではなく、選択されたRendering Engineが通常のHTML/CSS/JavaScriptとして描画する。Browser Core、SQLite、履歴、address barには安定した論理URL `gargantua-dashboard://<profile-id>/...` だけを保持する。描画時は`GargantuaDashboard`がprofileごとに別のephemeral `127.0.0.1` portと256-bit path capabilityを発行し、WebKit/Chromium Adapterが論理URLと物理URLを双方向変換する。navigation eventはAdapter境界で必ず論理URLへ戻すため、port/capabilityを履歴、監査、shared cache metadataへ流さない。

dashboard rendererのstorageは通常閲覧profileから分ける。WebKitはdashboard revision専用のnon-persistent `WKWebsiteDataStore`、Chromiumはdashboard revision専用hostとthrow-away `--user-data-dir`/incognito contextを使う。これによりloopback CookieとChromium標準History DBにも物理URL/capabilityを残さない。address barから検索・URL移動する場合は同じprofile/engineの通常閲覧sessionを二相で起動してからdashboard sessionを閉じるため、選択engineと通常profileのlogin stateを維持する。

asset brokerはGET/HEAD、exact Host/port/capability、起動時にpinしたroot FD、component単位の`openat(O_NOFOLLOW)`、regular file、16 MiB上限、接続数とrequest deadlineを検査する。CSP sandbox、`no-store`、`no-referrer`、`nosniff`、CORP、frame/popup/top-navigation denyをresponse headerとadapter policyで強制する。dashboard endpointはprofileのforward proxyを迂回し、共有HTTP cacheへcredential URLを残さない。

dashboard JavaScript は直接 native object を得ない。狭い asynchronous bridge だけを利用する。

```js
await gargantua.call("bookmarks.list", { folder: null })
await gargantua.call("data.get", { namespace: "dashboard.weather", key: "layout" })
```

bridgeは共通の`window.gargantua.call`契約を、WebKitではreply付きscript message、ChromiumではCEF Message Routerへ写像する。main frame、exact transport origin/path、tab、live session、profile、dashboard ID、asset revisionをnative contextから検証し、request payload内の`profileId`は権限根拠にしない。engine-switch targetは二相commitでlive sessionへinstallされるまでbridge authorityを持たず、asset revisionもCore内のcommit条件として原子的に照合する。default CSPは`default-src 'self'`と`connect-src 'none'`を基準とし、外部navigation/popupも拒否する。外部通信は将来`network.connect:<origin>` grantを追加した場合だけbroker経由で開く。

完全な HTML/CSS/JS customization は認めるが、権限は別管理する。asset 編集が permission grant を書き換えることはできない。dashboard の agent 起動も `agent.invoke:<agent-id>` と input/output disclosure confirmation を要求する。

## 11. Workspace / VS Code

初期統合は OpenVSCode Server を pinned subprocess として起動し、Gargantua 内の専用 tab に loopback URL を表示する。OpenVSCode Server は upstream VS Code を browser から利用可能にする目的の OSS distribution である（[OpenVSCode Server](https://github.com/gitpod-io/openvscode-server)）。Microsoft の VS Code Server は別 license で、hosting as a service を許さないため同梱基盤にはしない（[VS Code Server](https://code.visualstudio.com/docs/remote/vscode-server)）。

Workspace Host は workspace ごと、少なくとも profile ごとに process を分ける。起動時に security-scoped bookmark から解決した root だけを渡し、loopback port、one-time token、allowed parent PID を設定する。Apple の sandbox では user-selected location と security-scoped bookmark を用いて永続 access を管理できる（[Accessing files from App Sandbox](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox)）。

Gargantua bridge extension は file tree / search / edit / diff / terminal の command を Workspace Broker に紐付ける。VS Code web extension は browser sandbox のため Node API や child process を直接使えないという制約があり（[Web Extensions](https://code.visualstudio.com/api/extension-guides/web-extensions)）、terminal と native extension host は OpenVSCode subprocess 側に留める。Web ページへ VS Code server token や terminal socket を公開しない。

## 12. 外部操作

Automation Gateway は同一 command vocabulary を HTTP、WebSocket、CLI、MCP に投影する。

- HTTP: `/v1/profiles`, `/v1/tabs`, `/v1/data/...`, `/v1/workspaces/...`
- WebSocket: `/v1/events` と request/response（backpressure 必須）
- CLI: owner-only Unix domain socket を優先
- MCP: local は stdio、必要時のみ `/mcp` Streamable HTTP

内部の初期契約は versioned JSON-RPC 2.0。JSON-RPC は transport agnostic な軽量 RPC である（[JSON-RPC 2.0](https://www.jsonrpc.org/specification)）。外部 REST path は gateway で同 command に変換し、別の権限実装を持たない。

MCP の現行 stable transport に合わせ、Streamable HTTP では Origin validation、localhost bind、authentication を必須にする（[MCP 2025-11-25 transports](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)）。2026-07-28 仕様は調査時点で release candidate のため、protocol negotiation の試験対象にはしても既定にはしない。

## 13. 拡張機能

共通管理画面は「同じ extension が全 engine で動く」とは表示しない。installation と profile binding は共通管理し、runtime adapter は format ごとに分ける。

- Chrome: Gargantua custom CEFのprofile-scoped private ABIとmanifest subsetをcapability probeする。upstream CEF artifactではloader capabilityを公開せず、Chrome MV3 API全互換とは仮定しない（[custom CEF source boundary](../Chromium/README.md)、[Chrome Extension API](https://developer.chrome.com/docs/extensions/reference/api)）。
- WebKit: macOS 15.4+ の `WKWebExtensionController` / context permission を利用し、macOS 14 では unavailable capability とする（[WKWebExtensionController](https://developer.apple.com/documentation/webkit/wkwebextensioncontroller)、[WKWebExtension permissions](https://developer.apple.com/documentation/webkit/wkwebextension/permission)）。
- Gargantua: engine-independent command/event/data API。別 extension host process で動かし、page injection は adapter と Permission Broker が実行する。

manifest permission を Gargantua grant へ自動的に昇格させない。install 時に requested permission を表示し、profile ごとに grant / deny / expiry を保存する。local file、external network、agent、DevTools は通常 page permission より強い別 scope にする。

## 14. 将来 engine plugin

plugin を main app に `dlopen` しない。署名済み Engine Host を別 process で起動し、versioned manifest と handshake を行う。

```json
{
  "id": "org.servo.servo",
  "engineVersion": "0.x",
  "protocol": {"min": 1, "max": 1},
  "architectures": ["arm64", "x86_64"],
  "minimumOS": "14.0",
  "capabilities": ["offscreen-surface", "screenshot", "http-proxy"],
  "executableDigest": "sha256:..."
}
```

surface transfer は macOS では IOSurface、Windows では shared texture handle、Linux では DMA-BUF を platform adapter が担う。Core protocol は surface token と damage rectangle だけを見る。input、clipboard、download、permission はすべて broker message に戻し、plugin が直接 AppKit / filesystem / database authority を得ない。

Servo は 2026-04 に初めて `servo` crate 0.1.0 を公開し、public embedding API がまだ 1.0 ではない（[Servo 0.1.0](https://servo.org/blog/2026/04/13/servo-0.1.0-release/)）。LTS も best effort、6か月 cadence / 9か月 support である（[Servo LTS](https://book.servo.org/embedding/lts-release.html)）。従って初期配布 engine ではなく experimental plugin として評価する。proxy、SiteDataManager、NetworkManager が進展している点は adapter 適性がある（[Servo proxy/cache update](https://servo.org/blog/2026/01/23/december-in-servo/)）。

## 15. Process isolation の到達像

```text
Gargantua.app (UI, no raw DB/file authority)
  ├─ Core/Data service (single writer, policy-enforced repositories)
  ├─ Network service (loopback proxy, cache bodies)
  ├─ Automation gateway (localhost/UDS, no direct engine handle)
  ├─ Workspace host per workspace/profile
  ├─ Agent host per agent execution class
  ├─ CEF engine host per profile
  │    └─ CEF renderer/GPU/utility processes (CEF/Chromium managed)
  └─ WebKit web/content/network processes (WebKit managed)
```

初期 repository では actor と独立 executable + JSON-RPC contract を先に成立させる。macOS の強い privilege boundary は NSXPC に移す。XPC は launchd による lifecycle、crash recovery、個別 sandbox、privilege separation を目的としている（[XPC](https://developer.apple.com/documentation/xpc)、[Creating XPC Services](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingXPCServices.html)）。詳細は [ADR-0003-process-and-ipc.md](ADR-0003-process-and-ipc.md)。

## 16. 可観測性と失敗設計

- command、principal、scope decision、resource class、result、latency を audit する。URL query、header、body、Cookie、token は既定 redact。
- tab crash は engine / profile / tab ID と renderer termination reason を記録し、他 profile を落とさない。
- Network Service 停止、CEF host crash、Workspace Host crash はそれぞれ独立 circuit breaker を持つ。
- protocol version mismatch は明示 error。互換性のない helper を黙って起動しない。
- engine switch report は reused / revalidated / refetched / unavailable resource counts と非移送 state を返す。
- profile deletion は engine session を閉じ、native store、DB、cache partition、Keychain item を順序付きで削除し、途中失敗を再実行可能にする。

## 17. 配布方針

初期配布は Developer ID 署名 + Hardened Runtime + notarization を前提とする。main app と helper の code signing identity、entitlement、CEF framework / Helper app、OpenVSCode assets の digest を release manifest に固定する。runtime に取得した未署名 engine binary を実行しない。

配布版ではApp Sandboxをmain UIと可能なhelperで有効化する。ただしCEF、terminal、任意compiler、engine pluginの完全な機能とMac App Store制約は別feasibility項目である。現在のDeveloper ID向けbuildはHardened RuntimeとLibrary Validationを有効にしつつ非App-Sandboxで、CEF HelperはCEF sandboxを有効にする。sandboxを外すhelperが必要な場合、明示的opt-in serviceとし、配布版UI processに同じ権限を広げない。Apple は App Sandbox が file、network、hardware access を entitlement で制限し、Mac App Store では必須としている（[App Sandbox](https://developer.apple.com/documentation/security/app-sandbox)）。
