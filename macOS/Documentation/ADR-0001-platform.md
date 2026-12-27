# ADR-0001: macOS platform stack と Core 言語

状態: Accepted
決定日: 2026-07-11

> 2026 年 12 月 27 日にコア言語の選定を [ADR-0006](ADR-0006-rust-core-and-native-hosts.md) で更新しました。以下は当初の判断です。

## Context

macOS の native window / menu / responder chain と WKWebView に自然に統合しつつ、CEF の C++ API、将来の Windows / Linux / mobile adapter、外部操作 API を分離する必要がある。UI 技術だけでなく、Browser Core の concurrency model と dependency boundary を決めなければならない。

候補は次だった。

1. Swift + SwiftUI のみ
2. Swift + AppKit のみ
3. SwiftUI App lifecycle + AppKit bridge
4. Rust Core + thin Swift UI
5. Electron / TypeScript shell

## Decision

macOS 14+、Swift 6 を baseline とし、次を選ぶ。

- app lifecycle と通常 UI: SwiftUI
- window、menu、responder、browser surface bridge: AppKit
- Browser Core / policy / model: pure Swift actor
- WebKit adapter: Swift / Objective-C
- CEF adapter: versioned C ABI を境界にした Objective-C++
- cross-process / cross-platform wire model: versioned JSON-compatible value object

Apple は SwiftUI と AppKit の相互統合を公式に提供し、`NSHostingView` は AppKit view hierarchy で SwiftUI view を管理する（[NSHostingView](https://developer.apple.com/documentation/swiftui/nshostingview)、[SwiftUI](https://developer.apple.com/documentation/swiftui)）。この構成なら `WKWebView` / CEF の `NSView`、first responder、native drag-and-drop を AppKit に残しながら、profile chooser や settings を SwiftUI で記述できる。

Core は `Foundation` までに留める。公開型は原則 `Sendable & Codable` とし、mutable aggregate は actor が所有する。engine object、database handle、security-scoped URL、AppKit object は identifier / broker token に変換して境界を越える。

## 理由

### SwiftUI only を選ばない

ブラウザは keyboard focus、menu validation、window restoration、drag session、native child view、CEF message loop といった AppKit lifecycle に強く依存する。SwiftUI wrapper の内側で AppKit を使うこと自体は必要なので、依存を隠さず platform layer として明示する方が保守しやすい。

### AppKit only を選ばない

profile / permission sheet、settings、sidebar、state-driven toolbar は SwiftUI の data flow と preview が適する。将来 mobile shell でも view model と interaction policy を再利用しやすい。

### Rust Core を初期版にしない

Rust は Servo adapter や将来の cross-platform service に適する一方、初期版の Core は WKWebView delegate、macOS lifecycle、Swift concurrency との往復が多い。FFI DTO、async cancellation、error mapping、build toolchain を最初から二重化すると、まだ変化の大きい product model の反復を遅くする。

Core が AppKit / WebKit を import しないこと、wire model を明示することで、安定した subsystem から Rust へ抽出できる余地を残す。Network Service や policy evaluator を Rust に移しても adapter protocol は変えない。

### Electron shell を選ばない

Electron は Chromium と Node.js を bundle した cross-platform application framework である（[Electron introduction](https://www.electronjs.org/docs/latest/)）。しかし Gargantua は任意の untrusted web を表示するブラウザで、WebKit も同時に native surface として扱う。Electron 自身も「web browser ではない」とし、untrusted remote content の表示は重大な risk だと警告している（[Electron security](https://www.electronjs.org/docs/latest/tutorial/security)）。Node-enabled main shell を新たな高権限面に加える利点がない。

## Boundary rules

1. `GargantuaCore` の source に `import AppKit`, `import WebKit`, CEF header, SQLite header を入れない。
2. UI は repository の concrete type を直接保持しない。Core command を呼ぶ。
3. callback API は adapter 内で `async` / `AsyncStream` に変換し、actor isolation を崩さない。
4. C ABI は owned buffer の allocator / deallocator を同じ側に置き、Swift と C++ の heap ownership を混ぜない。
5. wire timestamp は UTC epoch milliseconds、identifier は UUID string、URL は canonical string とする。
6. unknown enum/capability を落とさず opaque raw value として保持し、minor version の forward compatibility を確保する。

## Consequences

- macOS 初期開発は Apple toolchain だけで開始できる。
- UI と Core の両方が Swift なので model 変更が速い。
- Windows / Linux では UI と engine platform adapter を作り直す必要がある。
- pure Swift Core の cross-platform build を CI に追加し、AppKit dependency の混入を検出する必要がある。
- CEF integration だけ CMake/Xcode と Objective-C++ toolchain が加わる。

## Revisit triggers

- Core の 70% 以上が Windows / Linux と共有され、Swift runtime 配布が主要な障害になる。
- Network / Data service が独立 process として安定し、Rust 化の security / performance benefit が FFI cost を上回る。
- Apple platform API が SwiftUI native browser embedding を提供し、AppKit bridge が不要になる。
