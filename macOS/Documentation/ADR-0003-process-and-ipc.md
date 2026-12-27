# ADR-0003: Process isolation と IPC

状態: Accepted（NSXPC hardening は Provisional）
決定日: 2026-07-11

> 2026 年 12 月 27 日にコアとエンジンホストの実際の接続を [ADR-0006](ADR-0006-rust-core-and-native-hosts.md) で更新しました。以下は当初の判断です。

## Context

engine crash、malicious page、extension、workspace terminal、agent、localhost server を一つの process / authority に置けない。一方、初期段階から macOS 固有 NSXPC model だけで契約を作ると Windows / Linux helper と共有できず、CEF C++ / OpenVSCode Node process との接続も複雑になる。

## Decision

control-plane contract は **versioned JSON-RPC 2.0** とし、初期 transport は次を使う。

- same-user local helper: Unix domain socket（owner-only mode）
- localhost gateway: HTTP / WebSocket 上の framed JSON-RPC または REST mapping
- MCP local child: stdio
- engine high-frequency data: shared surface / fixed binary frame + JSON-RPC control

macOS の privilege boundary は段階的に `NSXPCConnection` / XPC service へ移す。public command model は維持し、XPC adapter で typed Foundation DTO に変換する。XPC は lightweight IPC、launchd lifecycle、privilege isolation を提供し、Foundation app では `NSXPCConnection` が high-level remote method dispatch を提供する（[XPC](https://developer.apple.com/documentation/xpc)、[NSXPCConnection](https://developer.apple.com/documentation/foundation/nsxpcconnection)）。

## Process topology

| process | 単位 | 権限 | crash の影響 |
|---|---|---|---|
| `Gargantua.app` | user session | UI、broker client | window UI。helper state は再接続可能 |
| Core/Data service | app instance | profile metadata / DB | navigation control。engine process は停止要求 |
| Network Service | app instance | outbound network、cache dir | cache/proxy unavailable。direct fallback は明示式 |
| Automation Gateway | app instance | broker command のみ | external control unavailable。DB/fileへ直接不可 |
| CEF Engine Host | profile（高リスク時 tab） | profile CEF dir、network proxy | 同 profile の Chromium tabs。別 profile/WebKitは継続 |
| CEF children | CEF managed | Chromium sandbox | site/render/GPU 範囲 |
| WebKit processes | WebKit managed | data store policy | WebKit が再生成。Core/UI は継続 |
| Workspace Host | workspace または profile | granted root、tool execution | 対象 workspace tab のみ |
| Agent Host | task / trust class | issued scopes の broker client | 対象 agent task のみ |
| Engine Plugin Host | engine/profile | surface + broker API | plugin tabs のみ |

「tab を process 分離する」は各 engine の renderer/site isolation と request context に委ねる。Browser Core が tab process PID を lifecycle identity として扱わない。PID は diagnostic metadata であり、再起動後も tab ID は変わらない。

## Protocol envelope

request は最低限以下を持つ。

```json
{
  "jsonrpc": "2.0",
  "id": "uuid",
  "method": "tab.navigate",
  "params": {},
  "meta": {
    "protocolVersion": 1,
    "requestId": "uuid",
    "deadlineUnixMs": 0,
    "traceId": "hex",
    "idempotencyKey": "optional"
  }
}
```

JSON-RPC 2.0 は transport agnostic で request / response / notification を定義する（[JSON-RPC specification](https://www.jsonrpc.org/specification)）。Gargantua は標準 field を変更せず `meta` extension を使う。method は `<domain>.<verb>`、engine-specific は `engine.<engine-id>.<verb>` とする。

### Handshake

最初の message は `system.hello` とし、protocol min/max、build ID、capabilities、max message size、peer nonce を交換する。range が交差しなければ接続を閉じる。helper executable path / code identity / expected parent PID も transport adapter で検証する。

### Cancellation / timeout

- request は absolute deadline を持つ。
- long operation は operation ID を返し、`operation.cancel` と event stream で進捗を扱う。
- synchronous IPC を UI main actor、CEF UI thread、WebKit delegate callback から呼ばない。
- payload 上限、in-flight 上限、event queue 上限を peer ごとに設ける。
- overflow では古い critical event を黙って捨てず、snapshot resync を要求する。

### File / surface transfer

大きな body、screenshot、download、frame pixel を base64 JSON に入れない。

- same-host: file descriptor / temporary broker token / shared memory handle
- CEF surface: IOSurface token + generation + damage rect
- external HTTP: bounded stream、content type、digest

token は path を明かさず、一回性・expiry・principal binding を持つ。

## Why not gRPC / protobuf initially

gRPC は streaming と schema generation に優れるが、Swift、Objective-C++、Node、Rust の toolchain と runtime dependency を同時に追加する。まだ command model が変化する初期版では JSON-RPC の inspectability が勝る。protocol が安定し traffic profiling で必要性が示された data-plane だけ protobuf 化できる。

## Why not NSXPC only

NSXPC は macOS helper には適するが、CEF C++、OpenVSCode Node、Windows named pipe、Linux UDS と同じ contract にならない。また XPC encoding は永続 ABI として扱えない。Apple も underlying XPC encoding は opaque で変更され得るため直接扱わないよう説明している（[Creating XPC Services](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingXPCServices.html)）。

macOS の高権限 helper では NSXPC を transport/authentication boundary とし、その内側の domain message を versioned DTO に保つ。

## XPC migration order

1. Data/Permission service: DB と grant の強制境界
2. Workspace Host broker: security-scoped resource と terminal
3. Automation Gateway -> Core: localhost compromise の containment
4. Network Service: cache directory と outbound network
5. Engine Plugin Host: code identity と surface endpoint

CEF internal IPC と WebKit internal process は再実装しない。

XPC service は on-demand / stateless を優先する。Apple は XPC service が launchd により demand launch、idle termination、crash restart され、minimal state が推奨されると説明している（[Creating XPC Services](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingXPCServices.html)）。長寿命 state は SQLite / engine native store に置き、再接続可能にする。

app を閉じても動く明示的 service が必要になった場合だけ、macOS 13+ の `SMAppService` で user-approved LaunchAgent を登録する（[SMAppService](https://developer.apple.com/documentation/servicemanagement/smappservice)）。初期 localhost server は app lifecycle に従い、勝手に login item を作らない。

開発用`gargantua-agent-server`は、明示的に分離されたheadless rootだけを所有する。liveな
`Gargantua.app`のdata rootを再openして別Core snapshotを作ることは拒否する。アプリのtab、page、
profileを外部操作するときのauthoritative endpointはアプリ内Automation Gatewayであり、standalone
binaryはその代替ownerや暗黙background serviceではない。

## Security requirements

- UDS directory は user-only、socket mode は `0600`、symlink / owner を作成前後に検査する。
- TCP peer の source address だけを認証に使わない。Bearer token + Origin / Host validation を必須にする。
- token、bookmark、raw path を JSON log に出さない。
- helper は allowlisted method だけを expose し、arbitrary selector / shell command RPC を作らない。
- XPC migration 後は code signing requirement と audit token を検証する。
- main app が compromised helper の path を request params から受け取って起動しない。bundle manifest の digest と照合する。

## Consequences

- 初期実装を Swift / C++ / Node / Rust のどこからでも検査しやすい。
- JSON parsing と runtime validation が必要で compile-time safety は弱い。
- UDS permission だけでは code identity を保証できず、production hardening に XPC 移行が必須。
- protocol version を Core model と同時に保守する discipline が必要。
