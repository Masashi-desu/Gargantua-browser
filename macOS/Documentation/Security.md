# Security / Permission Model

状態: Accepted baseline
最終更新: 2026-07-11


> 共通コアの境界を [ADR-0006](ADR-0006-rust-core-and-native-hosts.md) で更新しました。macOS の子プロセスは起動前に署名と識別子、起動後に実行中の署名要件を確認します。専用のパイプだけで接続し、外部の自動操作とコア内部のメソッドを分離します。モバイルの FFI はアプリの権限と障害範囲を共有します。

## 1. Security goals

Gargantua は browser page、dashboard、extension、local development tool、CLI、MCP agent を一つの app に集約するため、通常 browser より privilege crossing が多い。目標は「便利な local API を trust する」ことではなく、すべての caller を識別し、最小 scope と resource boundary を毎回評価し、結果を監査できることである。

守る対象:

- profile ごとの Cookie / login state / history / bookmark / permission / extension / dashboard
- workspace file、terminal、source code、environment variable
- arbitrary structured data と owner namespace
- screenshot、DOM、DevTools、download、clipboard、camera/microphone
- localhost API token、Keychain secret、engine / helper update channel
- 別 profile / 別 principal の existence そのもの

## 2. Trust zones

信頼度の高い順ではなく、互いに異なる zone として扱う。

| zone | 例 | 既定 authority |
|---|---|---|
| user-mediated UI | signed Gargantua chrome の click | requested user action のみ |
| internal service | Core/Data/Network broker | service-specific narrow capability |
| engine content | arbitrary HTTP(S) page | standard web platform permission のみ |
| profile dashboard | user HTML/CSS/JS | declared dashboard grants |
| extension | Chromium/WebKit/Gargantua package | installed profile grants |
| workspace host | OpenVSCode extension host / terminal | selected workspace root |
| local client | CLI / MCP client | bearer/peer identity scopes |
| agent | automation task | issued task scopes + resource boundary |
| engine plugin | Servo / future host | surface + profile storage token + broker APIs |

signed by Gargantua であることと全権限を持つことは同義ではない。internal service も deny-by-default の method allowlist を使う。

## 3. Principal

すべての broker request は server-side に確立した `Principal` を持つ。

```text
Principal {
  id
  kind: user | cli | mcpAgent | extension | dashboard | internalService | enginePlugin
  installation/session identity
  granted scopes
  resource boundary
  issuedAt / expiresAt / revokedAt
}
```

request body の `principalId`, `profileId`, `extensionId` を authentication source にしない。HTTP は bearer token、UDS/XPC は peer identity + session credential、dashboard/extension bridge は engine context 作成時の unforgeable binding、user UI は signed app process 内の interaction context から principal を得る。

## 4. Authorization

authorization decision は次の tuple で行う。

```text
(principal, action, resource, profile, top-level-origin, user-gesture, time, grant-version)
```

decision は `allow`, `deny`, `prompt`。prompt は user-facing Gargantua chrome だけが表示し、page が native consent UI を模倣できないようにする。

### 4.1 Scope vocabulary

初期 scope:

```text
profile.read / profile.write
tab.read / tab.write
page.read / page.interact / page.capture / page.devtools
data.read / data.write
workspace.read / workspace.write / workspace.terminal
network.connect
extension.manage
agent.invoke
server.read / server.control
audit.read
```

scope wildcard は明示的な `tab.*` だけを許し、`tab` を wildcard と解釈しない。`*` は release UI から通常発行しない。

### 4.2 Resource boundary

scope だけでは広すぎるため、grant は制約を持つ。

- profile ID set
- tab ID / current active tab / one-shot tab
- data namespace set
- workspace root ID + relative path prefix
- origin / match pattern / HTTP method
- engine ID / capability
- max operations、max bytes、expiry
- user gesture required / foreground only

path boundary は文字列 prefix ではなく、bookmarkから解決したroot directory FDとrelative componentを使う。Brokerのcontent APIは全componentを`openat(O_NOFOLLOW)`で辿り、`st_dev/st_ino`、regular fileの`st_nlink == 1`、mount changeを検査する。readは検証した同一FDから行い、writeは固定parent FD内のowner-private tempを`fsync`して`renameat`するため、検査後のpath/symlink差替えを追従しない。root device/inodeはgrantと共に永続化し、権限・表示名の更新やrevoke永続化失敗時にもpathnameを再解決せず同じdescriptor authorityを維持する。identity不一致、復元失敗、duplicate ID rebindはfail-closedでstickyな再選択必須状態とし、通常の再起動だけでは解除しない。

### 4.3 Grant lifecycle

- `once`: 一 request / user gesture
- `session`: app、tab、agent task の終了まで
- `until`: 明示 expiry
- `persistent`: user が settings から grant した場合だけ

extension update、dashboard asset publisher change、workspace bookmark change、engine plugin signature change、requested scope increase では grant を再評価する。deny も expiry 付きで保存でき、prompt spam を防ぐ。

## 5. Localhost server

localhost は authentication ではない。remote web page から DNS rebinding、CSRF、WebSocket、browser fetch を通じて到達できる前提で設計する。MCP 仕様も local Streamable HTTP server に Origin validation、127.0.0.1 bind、authentication を要求している（[MCP transports 2025-11-25](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)）。

### 5.1 Bind / discovery

- `127.0.0.1` と必要時 `::1` のみに明示 bind。`0.0.0.0` / LAN advertise は別 feature と security review が必要。
- random high port。port を secret としては扱わない。
- discovery file は user-owned directory、mode `0600`、port / instance ID / protocol version のみ。long-lived token を書かない。
- CLI は可能なら owner-only Unix domain socket を使う。
- server は app lifecycle に従う。明示設定なしに login agent として常駐しない。

### 5.2 Authentication token

- 256-bit 以上の CSPRNG random bearer token。
- Keychain に保存し、UI では作成時だけ表示 / copy する。
- token は principal、audience、scope、boundary、expiry、instance に結び付ける。
- `Authorization: Bearer` header のみ。URL query、fragment、cookie で受けない。
- compare は constant-time、failure response で token existence を区別しない。
- rotate / revoke / list-last-used を提供する。

Apple は Keychain を password、key 等の小さな secret の暗号化 DB として提供する（[Keychain Services](https://developer.apple.com/documentation/security/keychain-services)）。

実装ステータス: 現在の開発ビルドはCLI/MCPとの署名前相互運用のため、Application Support内のowner-only `0600` token fileを使用する。URL・監査log・request bodyには出さない。Keychain-backed token broker、scope別発行、rotation/expiryは署名配布版のrelease gateであり、この移行前のbuildをproduction-readyとは扱わない。

### 5.3 Request validation

- `Host` を literal loopback / issued local hostname + actual port の allowlist と照合。
- `Origin` がある request / WebSocket upgrade / MCP connection は exact allowlist。invalid は 403。
- browser-facing mutating route は CORS preflight を require し、`Access-Control-Allow-Origin: *` と credentials を組み合わせない。
- `Content-Type`、method、body size、header size、JSON depth、URL length、request timeout を制限。
- WebSocket は subprotocol、Origin、auth、max frame、idle timeout、backpressure、ping/pong を検証。
- rate limit は token + connection + operation class ごと。screenshot/DevTools/terminal は低い別 quota。
- error に local path、SQL、stack、token、engine debugging endpoint を出さない。

### 5.4 MCP

local integration は stdio を優先する。HTTP が必要な client だけ Streamable HTTP を enable する。MCP は JSON-RPC を使い、現行 transport は stdio と Streamable HTTP を定義する（[MCP transports](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)）。

MCP tool schema の profile/tab/workspace argument も broker boundary で検証する。model が tool argument を生成した事実は consent にならない。`page.interact`, `workspace.write`, `workspace.terminal`, `page.devtools` は step-up grant または user-confirmed agent policy を要求する。

remote / LAN MCP を将来追加する場合は current MCP OAuth profile に準拠し、local bearer token を network credential として再利用しない（[MCP authorization](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization)）。

## 6. Page automation / DevTools

- page fetch / DOM read / screenshot / input / DevTools は別 scope。
- active tab を引数だけで選ばず、resolved tab が principal の profile/tab boundary 内か検証。
- screenshot には browser chrome、他 window、password manager popup、permission sheet を含めない。
- input は tab surface bounds と frame generation を検証し、stale coordinates を拒否。
- file upload は workspace/file grant から発行した one-time file token だけを使う。
- remote-debugging endpointを開かない。Automationはversioned CEF bridge commandとGargantuaのscope/target検証を通す。
- DevToolsはCEF native `ShowDevTools`をユーザーが明示した場合だけ開き、frontend URLやdebugging tokenをautomation、history、dashboardへ渡さない。
- `Runtime.evaluate`, `Network.getResponseBody`, `Page.setDownloadBehavior` 等は強い scope と audit を要求。
- agent が camera/microphone/location prompt を自動許可しない。

## 7. Dashboard

dashboard は user-owned code でも compromised / buggy になり得る。

- dashboardはWebKit固有の特権ページにせず、選択engineで通常のHTML/CSS/JavaScriptとして描画する。Coreにはlogical `gargantua-dashboard:` URLだけを保持し、profileごとに別portのephemeral loopback asset originを使う。port/path capabilityは履歴、監査、automationへ出さない。
- dashboard rendererは通常閲覧storageから分離する。WebKitはrevision別non-persistent data store、Chromiumはrevision別throw-away user-data-dirを使い、loopback Cookieと物理URLをprofileのCookie/History DBへ混ぜない。
- remote pageとは別のWebKit message context / Chromium Runtime bindingでbridgeを公開し、pending engine-switch sessionでは無効化する。
- generic `native.call(method,args)` だけを出さず、method allowlist と schema validation を server-side 実施。
- CSP sandboxでdirect network、form、frame、popup、script由来top-level navigationを拒否し、adapter/CEF request gateでも外部document navigationをfail-closedにする。MIME sniff prevention、root FDからの`openat(O_NOFOLLOW)`、request deadlineと接続上限を強制する。
- dashboard assets と grant DB は別。HTML を編集しても permission は増えない。
- dashboard bridge messageのmain frame、exact origin/path、tab、live session、profile、dashboard ID、asset revisionを検証。
- arbitrary data は dashboard owner namespace と quota に限定。
- external `fetch` は origin-scoped network grant。localhost Automation API token は渡さない。

## 8. Extensions

- install 前 static manifest scan と permission summary。
- publisher/signature/digest を保存。update で identity/digest を再検証。
- requested permissions を engine native grant と Gargantua grant に分ける。
- content script の message sender tab/frame/origin を検証。
- extension storage は profile + extension owner namespace。
- native messaging は broker allowlist、arbitrary executable path 禁止。
- extension の DevTools、file、external network、agent 操作は個別 high-risk scope。
- uninstall は runtime revoke を先に行い、data delete/retain を user に選ばせる。

WebKit の permission state は application が user の明示 grant 後に保存・復元する責任を持つ（[WKWebExtensionContext grantedPermissions](https://developer.apple.com/documentation/webkit/wkwebextensioncontext/grantedpermissions)）。Chrome extension API の manifest permission も Gargantua authority へ自動変換しない（[Chrome Extension API](https://developer.chrome.com/docs/extensions/reference/api)）。

## 9. Workspace / local file / terminal

Apple App Sandbox は app の file/network/hardware access を entitlement で制限し、user-selected file と security-scoped bookmark で追加 access を管理する（[App Sandbox](https://developer.apple.com/documentation/security/protecting-user-data-with-app-sandbox)、[file access](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox)）。

- root selection は native panel / drag/drop 等の user-mediated operation だけ。
- persisted bookmark は stale check と renew を行い、使用中だけ `startAccessing...`、終了時 `stopAccessing...`。
- process 間は raw path でなく bookmark/broker token。
- read/write/search/diff/terminal を別 scope。
- search は hidden file、`.git`, secret patterns、max bytes の policy を持つ。
- terminal environment から Gargantua bearer token、Keychain values、CEF debugging port を除く。
- PTY output size、process count、CPU/memory/time、child tree termination を制御。
- web page は OpenVSCode server URL/token を直接受け取らず、専用 internal tab だけが load する。
- OpenVSCodeの接続tokenはargvに置かず、owner-only directory内の`0600` token fileで渡す。起動待機中を含むeditor/terminal processをworkspace/profile単位で追跡し、権限縮小、shutdown、revoke、profile deleteでは新規起動を先にgateしてから子孫を段階終了する。権限更新の永続化失敗時は元grantを復元してtransactionが所有するgateだけを解除し、再付与時は永続化成功後に解除する。PIDだけでなくkernelのprocess start timeを照合し、再利用された無関係PIDへsignalしない。

full terminal は本質的に選択 workspace と user account の広い authority を持つ。sandbox で十分に制約できない toolchain は、明示した Developer Tools mode / separate helper / visible indicator の下でのみ動かす。

## 10. Engine / network

- engine profile store は別 directory / data store。異 profile で shared request context を作らない。
- CEF `no_sandbox` / global certificate ignore を release で禁止。
- WebKit/CEF permission callback は Permission Broker に集約。
- forward proxy はloopback client authenticationとexpected engine sessionを検証し、open proxyにしない。CEFがbrowser未関連のpreconnectで407 callbackを処理できない場合だけ、accepted socketのTCP tupleを所有するdirect-child processについて、exact bundled Helper pathとdesignated code requirementを検証してheader省略を許可する。headerが存在する場合は常にtokenを検証する。
- CEFのpersistent cookieはprofile別cache pathに置き、macOS暗号鍵serviceは署名前の検証付きbrandingで`Gargantua Browser Key`へ分離する。固定mock keyや`--use-mock-keychain`は使用しない。
- L2 cache は RFC 9111、profile/top-site partition、private/no-store/Authorization policy を守る。
- TLS capture/replay は通常 off。global root CA install をしない。
- download は temporary quarantine -> digest/metadata -> user-selected destination broker token の順。
- engine/plugin update は signed manifest、digest、rollback protection、SBOM。

## 11. Database / audit

Data Service だけが Core DB を write する。foreign key、transaction、bound parameter、migration checksum を使う。external raw SQL は通常 disable。owner-only root leaseをSQLite open、download recovery、cache初期化より前に取得し、同一processを含む複数Core snapshotが同じrootを同時所有することを拒否する。既存rootがsymlinkまたはowner/mode不正なら、参照先を`chmod`せずfail-closedにする。

audit event:

```text
event_id, time, request_id, principal_id/kind, transport,
action, resource_class, profile_id(hash/ID policy), decision,
reason_code, result_code, latency, bytes
```

記録しないもの:

- bearer token / Keychain value / Cookie value
- Authorization / Cookie header
- request/response body
- URL query / fragment（既定 redact）
- terminal full output / clipboard / form value
- workspace absolute path（workspace ID + relative redacted path を優先）

audit reader も `audit.read` と profile boundary が必要。append-only logical table、rotation、retention、export、user deletion policy を持つ。security incident 用 log と browsing history を混同しない。

## 12. Threat matrix

| threat | primary control | verification |
|---|---|---|
| remote site -> localhost DNS rebinding | loopback bind、Host/Origin allowlist、bearer | malicious-origin integration test |
| stolen low-scope token | scoped/bounded/expiring grant | cross-profile/namespace negative tests |
| extension XSS -> filesystem | no direct bridge、workspace grant | sender/origin fuzz |
| dashboard asset traversal | custom origin、canonical asset root | encoded path/symlink corpus |
| compromised CEF renderer | Chromium sandbox、brokered IPC | renderer exploit simulation / method deny |
| CEF host crash | per-profile host、Core identity separate | crash/restart test |
| agent screenshot leakage | tab boundary、chrome exclusion | multi-window capture test |
| terminal token leakage | sanitized environment | env snapshot test |
| cache cross-profile leak | partition key、authorization metadata | timing/content isolation test |
| malicious plugin | signed out-of-process host、method allowlist | signature/protocol/fuzz test |
| SQLite corruption | transaction、single writer、backup/recovery | kill/fault injection |
| helper replacement | bundle digest + code identity | tamper test |

## 13. Release security gates

1. all network listeners enumerate bind addresses and authentication in an automated test。
2. scope × resource boundary の deny matrix を table-driven test。
3. malformed JSON-RPC / WebSocket / MCP / engine IPC fuzz。
4. profile deletion / ephemeral profile で DB、Keychain、cache、native engine store 残存確認。
5. helper / CEF / OpenVSCode / plugin signature と notarization 検証。
6. dependency SBOM、known vulnerability scan、CEF/Chromium update SLA。
7. App Sandbox / Hardened Runtime entitlement diff review。
8. log redaction snapshot test。
9. crash recovery / partial migration / disk full / cache poisoning test。
10. security review 未完了の feature は capability flag で off。
