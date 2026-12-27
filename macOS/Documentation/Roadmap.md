# 実装ロードマップ

この文書は最終アーキテクチャを一度に完成したものとして扱わないための実装順序である。各段階は前段の security invariant を弱めず、完了条件を test で示す。

## 現在の構成

[ADR-0006](ADR-0006-rust-core-and-native-hosts.md) で Rust コアを採用し、macOS、iPhone、iPad、Android、Windows、Linux の接続を追加しました。現在の試験範囲は [適合試験](../../docs/06-verification/README.md) にあります。以下は当初の段階計画です。Swift の DB ラッパー、XPC を前提とするコア接続、プロセス間の描画面共有は現在のコアの前提から外しました。

## Phase 0: Contract / build skeleton

目的: target boundary と共通 model を compile 可能にする。

- Swift Package target を Core / Engine / Data / Network / Automation / Extension / Workspace / App に分割
- `Sendable & Codable` identifier / model
- engine descriptor と opaque capability
- JSON-RPC request / response / error envelope
- principal、scope、resource boundary、deny-by-default policy
- system `libsqlite3` module boundary
- Network Service request / response / cache policy model
- architecture docs と CI build/test

完了条件:

- `swift build` / `swift test` が clean checkout で成功
- Core target が AppKit / WebKit / SQLite / CEF を import していないことを CI で検査
- unknown RPC method と missing scope が deny される unit test
- cache key に profile partition が必須の unit test

この段階の localhost server、CEF、OpenVSCode は production ready を意味しない。

## Phase 1: WebKit-first browser vertical slice

目的: 一つの profile/window/tab を native UI で安全に browse する。

- SwiftUI App lifecycle、AppKit browser surface bridge
- window/tab lifecycle、address bar、back/forward/reload/stop
- `WKWebsiteDataStore.dataStore(forIdentifier:)` による profile backing store
- private non-persistent profile
- navigation/history/download/permission delegate -> Browser Core event
- tab crash / process termination recovery
- engine capability-driven menu
- unit test + WKWebView integration test

完了条件:

- profile A/B で Cookie / localStorage / cache data が混ざらない
- private profile close 後に website data が永続化されない
- camera/microphone 等が Permission Broker を通らず許可されない
- window close/reopen で Core tab state と engine lifecycle が整合

## Phase 2: Profile / routing / data / dashboard

目的: 無制限 profile と明示的 routing、profile-isolated local data を完成する。

- primary browser DB migration/repository（profile_id / foreign key / repository boundary）
- history、bookmark、download metadata
- namespace / owner / schema version / quota / CAS
- explicit default profile と structured URL rules
- external URL profile chooser
- profile dashboard logical URL、profile別loopback asset origin、asset revision、CSP
- dashboard permission bridge
- profile export/delete state machine

完了条件:

- default/rule がなければ AirDrop/Finder/CLI 相当 external open は chooser を必ず表示
- ambiguous rule は chooser へ戻る
- profile/owner/namespace cross-access negative matrix が全て deny
- dashboard A から profile B の asset/data/history が読めない
- migration kill/disk-full test で元 DB が保持される

## Phase 3: Network Service / external operation

目的: 二層 cache と同一 permission model の HTTP / WS / CLI / MCP を提供する。

- loopback forward proxy、WebKit proxy configuration、CEF proxy contract
- RFC 9111 metadata/body cache、validator、Vary、partition、lease、GC
- engine switch coordinator と reuse report
- localhost HTTP API / WebSocket events
- owner-only UDS CLI
- MCP stdio、opt-in Streamable HTTP
- Keychain-backed scoped bearer token
- Origin/Host validation、rate/size/time limits、audit

完了条件:

- HTTP cache conformance corpus と cross-profile isolation
- HTTPS CONNECT が `reused` と誤報されない
- malicious Origin / DNS rebinding / unauthenticated WS/MCP test が 403/401
- token を URL/log/discovery file に残さない
- WebKit -> Chromium -> WebKit switch 失敗時に source tab を失わない
- POST/form/file input を自動 replay しない

## Phase 4: Embedded CEF

目的: 配布可能な Chromium engine を WebKit と同列にする。

- CEF exact-version artifact manifest / checksum / license / SBOM
- Objective-C++ -> C ABI bridge
- profile `CefRequestContext` / cache path / Cookie manager
- navigation、popup、permission、download、screenshot、DevTools capability
- macOS Helper bundle、sandbox、signature、notarization
- initial native surface integration
- profile-scoped out-of-process host + IOSurface feasibility
- credentialed loopback proxy + signed CEF Network Service peer検証
- Gargantua専用Keychain service brandingとcookie暗号鍵分離

完了条件:

- arm64 / x86_64 smoke test
- profile storage separation と renderer crash isolation
- CEF absent build が unavailable capability を明示し、WebKitへ勝手に置換しない
- `no_sandbox` / global certificate ignore が release build で検出・拒否
- Helper/framework/resources の version mismatch を起動前に拒否
- IME、drag、clipboard、accessibility、HiDPI、GPU reset test

out-of-process surface が全 test を通るまでは in-process bridge を明示した preview status にできるが、process isolation 完了とは扱わない。

## Phase 5: Workspace / Extension

目的: VS Code 系 development feature と三形式 extension を profile grant 下で提供する。

- OpenVSCode Server pinned subprocess / digest / update pipeline
- security-scoped bookmark、Workspace Broker、one-time local token
- file/search/edit/diff/terminal scope 分離
- Gargantua bridge extension
- extension common manager
- CEF extension capability probe
- macOS 15.4+ WebKit WebExtension adapter と macOS 14 capability gate
- Gargantua Extension Host / namespace / permission prompt

完了条件:

- OpenVSCode port は loopback only、unauthenticated access 不可
- root escape、symlink traversal、stale bookmark、terminal env leakage test
- remote page から workspace server/tokenへ到達できない
- extension update の permission increase が pause + re-consent になる
- extension A/profile A から別 owner/profile data を読めない
- macOS 14 で WebKit extension UI が利用可能と誤表示されない

## Phase 6: Hardening / XPC / agent isolation

目的: prototype transport を production privilege boundary へ引き上げる。

- Data/Permission、Workspace、Automation、Network を優先順に NSXPC 化
- code signing requirement / audit token validation
- App Sandbox / Hardened Runtime entitlement minimization
- Agent Host per task/trust class
- resource/time/process quotas
- protocol / parser fuzz、fault injection、crash recovery
- profile secure deletion / retention UX
- external security review

完了条件:

- UDS/TCP compromise から raw DB / workspace bookmark / engine handle に直接到達できない
- helper tamper / wrong signer / wrong protocol version を拒否
- process crash matrix で別 profile / engine / workspace を継続
- security release checklist を満たし、未review experimental feature が既定 off

## Phase 7: Servo / additional platforms

目的: plugin architecture が engine 固有 hard-code でないことを実証する。

- signed out-of-process Engine Plugin manifest / handshake
- macOS IOSurface platform adapter
- Servo pinned LTS build / Rust bridge
- proxy/cache/SiteData integration
- selected WPT / top-site / dashboard corpus
- unsupported capability UX
- Windows named-pipe + shared texture adapter、Linux UDS + DMA-BUF adapter の spike

完了条件は [ADR-0005-workspace-extensions-servo.md](ADR-0005-workspace-extensions-servo.md) の Servo promotion gate に従う。満たさない限り experimental profile だけで opt-in とする。

## Cross-cutting release gates

各 phase で次を継続する。

- architecture boundary / dependency test
- profile isolation negative test
- permission decision matrix
- migration forward/backward compatibility（binary downgrade は安全に拒否）
- audit redaction snapshot
- SBOM / license / signature / vulnerability scan
- accessibility / keyboard-only UI
- performance budget（startup、tab create、switch、memory/profile）
- observability（request ID、engine/profile/tab correlation、secret redaction）

## Non-goals for the first stable macOS release

- DOM / JavaScript heap を engine 間移送すること
- HTTPS 全 response の透明かつ byte-identical な cross-engine cache
- Chrome Web Store / Safari extension の完全互換
- unrestricted raw SQLite endpoint
- remote network からの無設定 access
- user の既存 Chrome profile / DevTools session の takeover
- Servo を WebKit/Chromium と同等と表示すること
- Mac App Store 配布と unrestricted development terminal を同時に保証すること
