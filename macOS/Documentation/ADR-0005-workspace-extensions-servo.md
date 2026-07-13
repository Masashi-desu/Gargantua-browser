# ADR-0005: Workspace、Extension、Servo plugin

状態: Accepted（Servo は Experimental）
決定日: 2026-07-11

## Context

file tree、search、edit、diff、terminal を VS Code 系基盤で統合しつつ、通常 web page へ local file authority を渡してはならない。Chromium / WebKit / Gargantua extension を共通画面で管理し、将来 Servo のような OSS engine を追加できる必要もある。

## Decision 1: OpenVSCode Server を分離 process で再利用

初期 workspace UI は **OpenVSCode Server** の pinned release と Gargantua bridge extension を使う。OpenVSCode Server は upstream VS Code を modern browser から使う distribution である（[OpenVSCode Server](https://github.com/gitpod-io/openvscode-server)）。

Microsoft の standalone VS Code Server は product license で「hosting it as a service is not allowed」と説明されるため、Gargantua の組み込み server として再配布しない（[Visual Studio Code Server](https://code.visualstudio.com/docs/remote/vscode-server)）。`code-server` は成熟した代替だが、初期選定では upstream との差分が小さい OpenVSCode Server を優先する。code-server の security docs が localhost bind と認証なし公開を避けるよう警告している点は、どちらの server にも適用する（[code-server secure access](https://coder.com/docs/code-server/guide)）。

### Runtime boundary

1. ユーザーが `NSOpenPanel` で directory を選ぶ。
2. main app が security-scoped bookmark と workspace ID を作る。
3. Workspace Broker が profile grant と path containment を検証する。
4. Workspace Host を workspace / profile 単位で起動し、解決済み root、ephemeral loopback port、one-time token を渡す。
5. Gargantua の internal tab が server UI を開く。
6. bridge extension / terminal request は Workspace Broker の principal として audit される。

Apple の App Sandbox では open/save panel で user-selected URL の access が拡張され、永続 access には security-scoped bookmark を使う（[Accessing files from the macOS App Sandbox](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox)）。bookmark data は path 文字列の代わりに broker が保持し、dashboard / page JavaScript へ返さない。

### Feature mapping

| feature | 実装 | required scope |
|---|---|---|
| file tree / read | VS Code workbench + scoped root | `workspace.read` |
| search | Workspace Host bounded search | `workspace.read` |
| edit / save | VS Code file service | `workspace.write` |
| diff / SCM | VS Code/extension host | `workspace.read`; mutation は write |
| terminal | PTY in Workspace Host | `workspace.terminal` |
| task / debugger | extension-specific | dedicated execute/debug scope |

terminal grant は workspace write を自動的に含めないが、実際の shell は同 root 内で書き込み得ることを consent UI に明示する。command allowlist と full terminal は別 mode にする。agent は user-facing terminal session を hijack せず専用 PTY/task を使う。

VS Code web extension は browser worker sandbox で動き、Node API / child process を直接使えない（[VS Code Web Extensions](https://code.visualstudio.com/api/extension-guides/web-extensions)）。そのため UI-only bridge は web extension にできるが、terminal / native language server / git は Workspace Host の extension host で動かす。

### Rejected alternatives

- VS Code source を即 fork: patch maintenance が大きい。必要な hook が bridge extension で不可能と実証されてから fork する。
- VS Code desktop process の remote control: window embedding と profile permission が不安定で、ユーザー既存 session を侵害する。
- editor を一から実装: file/search/diff/terminal/extension ecosystem の要件に見合わない。

## Decision 2: Extension management と runtime を分離

共通管理画面は installation metadata、profile enablement、grant、update、error を一元管理する。実行形式は adapter を分ける。

### Chromium extension adapter

CEF v150には旧`CefRequestContext::LoadExtension`がないため、Gargantua custom CEFのversioned private ABIを使って、検証済みunpacked packageをprofileのChrome extension systemへ登録する。manifest version、background mode、requested API、native messaging を static scan し、custom CEF build の probe 結果と突き合わせる。Chrome Web Store の全 extension を互換と表示しない（[固定CEF header](https://github.com/chromiumembedded/cef/blob/b88780525f76c1c1d67d30b87e3b16bb37955175/include/cef_request_context.h)、[Chrome Extension API](https://developer.chrome.com/docs/extensions/reference/api)）。

native messaging は extension から直接任意 executable を起動せず、Gargantua Extension Broker の allowlisted application ID に変換する。

### WebKit extension adapter

macOS 15.4+ では `WKWebExtensionController` を profile ごとに構成できる（[WKWebExtensionController](https://developer.apple.com/documentation/webkit/wkwebextensioncontroller)）。`WKWebExtensionContext` が permissions と injection / background logic を管理するが、permission は user が明示 grant して保存する必要がある（[grantedPermissions](https://developer.apple.com/documentation/webkit/wkwebextensioncontext/grantedpermissions)）。macOS 14 では adapter capability を unavailable とし、Safari App Extension など別形式へ黙って変換しない。

### Gargantua extension

engine-independent extension は separate Extension Host で JavaScript/Wasm または将来 Swift/Rust worker として動かす。page DOM access は `page.read` / `page.interact` を持つ adapter command、local data は assigned namespace、filesystem は workspace grant、external network は origin-scoped grant を通す。

package は manifest、assets、code digest、publisher identity、requested scopes を持つ。署名なし local development package は Developer Mode profile だけで有効にし、persistent warning を出す。

### Permission mapping

engine manifest permission と Gargantua scope は同義ではない。

```text
engine permission request
  -> format adapter translates requested capability
  -> Permission Broker displays engine/profile/resource constraints
  -> user grant persisted with expiry
  -> runtime adapter receives only approved subset
```

extension update で requested permission が増えたら自動付与せず pause する。profile binding は extension package 共通でも grant は profile ごとに持つ。

## Decision 3: engine plugin は out-of-process protocol

engine plugin package は次を含む。

- signed/notarized host executable
- manifest（engine ID/version、protocol range、arch、min OS、capabilities）
- resource/license/SBOM
- digest list
- optional platform surface adapter

main app は code signature / digest / protocol を検証してから起動し、dynamic library を同一 process に load しない。plugin host は direct DB / Keychain / arbitrary file access を持たず、profile storage directory token、Network Service endpoint、surface endpoint、Permission Broker client だけを得る。

protocol は create session/tab、navigate、input、frame、permission request、download、DevTools、shutdown を定義する。unknown capability は opaque に保持し、required capability がない tab を作らない。

## Servo evaluation

Servo は Rust 製 embeddable web engine として有力だが、初期 production engine にはしない。

肯定材料:

- 2025年に WebView handle / delegate / off-screen rendering context が整備された（[Servo embedding API update](https://servo.org/blog/2025/03/10/this-month-in-servo/)）。
- 2026-04 に `servo` crate 0.1.0 が初めて crates.io へ公開された（[Servo 0.1.0](https://servo.org/blog/2026/04/13/servo-0.1.0-release/)）。
- basic HTTP proxy、SiteDataManager、NetworkManager/cache API が追加された（[Servo December 2025 update](https://servo.org/blog/2026/01/23/december-in-servo/)）。
- macOS arm64/x64 nightly がある。

留保:

- embedding documentation はまだ sparse と公式 book 自身が説明する（[Embedding Servo overview](https://book.servo.org/embedding/overview.html)）。
- API は 1.0 未満で regular monthly release に breaking change があり得る。
- LTS は best effort、6か月ごと・9か月 support で保証ではない（[Servo LTS](https://book.servo.org/embedding/lts-release.html)）。
- nightly app は macOS で未署名と案内されるため、そのまま配布 artifact にできない（[Servo download](https://servo.org/download/)）。
- web compatibility、DRM、accessibility、multiprocess sandbox、IME、print、extension が WebKit/Chromium と同等ではない。

### Promotion gate

Servo adapter を `Experimental` から通常選択肢へ昇格するには次を満たす。

1. pinned LTS を reproducible build し、署名/notarization/SBOM を生成できる。
2. multiprocess mode と plugin host sandbox で profile isolation test を通す。
3. selected WPT、top-site corpus、dashboard corpus の threshold を4週間継続して満たす。
4. keyboard/IME/clipboard/drag/accessibility/color/HiDPI/off-screen surface を macOS test する。
5. Network Service proxy、cache report、download、permission broker を adapter contract に統合する。
6. crash recovery、memory limit、GPU reset、malformed IPC fuzz を通す。
7. unsupported capability を UI が正しく隠し、WebKit/Chromium の挙動へ偽装しない。

## Consequences

- VS Code ecosystem を再利用しながら workspace authority を page から隔離できる。
- OpenVSCode Server / Node runtime の update と supply-chain 管理が必要になる。
- extension の共通管理 UI と実行互換性を分けるため、capability matrix が必要になる。
- Servo を早期評価できるが、未成熟 engine を通常 user に誤提供しない。
