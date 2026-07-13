# ADR-0002: Chromium 組み込みに CEF を採用する

状態: Accepted（native surface 実装済み、profile host 分離は Provisional）
決定日: 2026-07-11

## Context

macOS native app 内で Chromium/Blink を WebKit と交換可能にし、profile storage、permission、download、automation、DevTools を Browser Core から制御する必要がある。将来 Windows / Linux でも同じ adapter contract を維持したい。

比較対象は CEF、Electron、raw Chromium Content API、自前 Chromium fork、外部 Chrome CDP sidecar だった。

## Decision

配布版の Chromium engine は **Chromium Embedded Framework (CEF)** を使用する。CEF binary distribution を exact revision と SHA-256 で固定し、Swift からは Gargantua 所有の C ABI を介して Objective-C++ bridge を呼ぶ。

CEF は third-party application への Chromium embedding を目的とし、stable API、Chromium release を追う branch、binary distribution を提供する（[CEF project](https://github.com/chromiumembedded/cef)）。macOS arm64 / x86_64 の automated build も提供される（[CEF Automated Builds](https://cef-builds.spotifycdn.com/index.html)）。

外部 Chromium / CDP sidecar と screenshot surface は採用しない。CEF artifact がない開発環境では Chromium capability を unavailable とし、WebKitへ暗黙置換しない。

## 比較

| 方式 | native Swift shell | Browser embedding API | process/profile control | 更新負担 | 結論 |
|---|---:|---:|---:|---:|---|
| CEF | 良い | C/C++ stable layer | request context + Chromium multiprocess | 中 | 採用 |
| Electron | shell を置換 | Electron API | Electron session/process model | 中 | 不採用 |
| raw Content API | 可能 | internal embedder API | 最大 | 非常に高い | 不採用 |
| Chromium fork | 可能 | 自由 | 最大 | 極めて高い | 初期不採用 |
| CDP sidecar | 別 window | automation only | temporary user-data-dir | 低 | 不採用・削除済み |

CEF3 は Chromium Content API 上の multiprocess architecture を使い、Blink / JavaScript を render process、必要に応じ GPU process に分ける（[CEF General Usage: Processes](https://chromiumembedded.github.io/cef/general_usage#processes)）。raw Content API は Chromium source と同じ cadence で embedder integration を追う必要があり、Gargantua の初期規模に見合わない。

Electron は Chromium/Node.js を含む application shell であり（[Electron process model](https://www.electronjs.org/docs/latest/tutorial/process-model)）、AppKit shell の一 engine adapter として入れると lifecycle、IPC、update、sandbox が二重になる。また arbitrary remote content と Node 権限の組合せは security 面で不利である（[Electron security](https://www.electronjs.org/docs/latest/tutorial/security)）。

## Integration shape

### 1. C ABI

bridge の外形は次の責務に限定する。

- library / host initialize、protocol handshake、shutdown
- profile request context create / destroy
- tab create / navigate / native `NSView` acquire / resize / input / close
- event subscribe / acknowledge
- surface frame token / damage notification
- engine-specific command dispatch

C ABI header は ABI version と structure `size` を持つ。native surface はopaque `NSView` pointer、control plane はbounded JSON messageとする。callback は CEF thread 上で Swift actor を直接呼ばず、main queueへ移してからSwift側へ通知する。

### 2. Profile

永続 profile ごとに `CefRequestContextSettings.cache_path` を `Profiles/<id>/CEF` の下へ割り当てる。CEF は空の cache path を incognito と扱い、request context が異なる browser を同じ render process に置かないという isolation behavior を持つ（[CefRequestContext](https://cef-builds.spotifycdn.com/docs/150.0/classCefRequestContext.html)）。

同一 profile の tab は同じ request context を共有し、Cookie / localStorage / cache を共有する。異なる profile の context を `CreateContext(other)` で storage-share しない。private profile は空 path の ephemeral context とし、process 終了時に memory state を破棄する。

### 3. Process / surface

CEF の通常 macOS layout では framework と Helper app が必要で、Helper が renderer 等を実行する（[CEF macOS application layout](https://chromiumembedded.github.io/cef/general_usage#macos)）。初期 bring-up は in-process browser host + native child `NSView` を許すが、配布 hardening の目標は profile ごとの `GargantuaChromiumHost` process である。

現在はmain app内のCEF browser hostがnative child `NSView`を直接埋め込み、renderer/network/GPUはCEF Helper subprocessとして動く。将来のprofile host分離では別processのnative viewを直接共有せず、CEF off-screen renderingをIOSurface/shared textureへ変換してmain appが合成する。input、IME、accessibility、drag、popup、cursor、HiDPI、color spaceはfeasibility suiteを通過するまで`outOfProcessSurface` capabilityをrelease扱いにしない。

CEF 自身の renderer/GPU/site process model に tab isolation を委ねる。Gargantua host を tab ごとに増やすと profile store の共有、GPU、memory cost が悪化するため、host は profile 単位を既定とする。high-risk agent tab は ephemeral context + dedicated host を選べる policy にする。

### 4. Message loop

macOS CEF message loop は main run loop integration が必要である。in-process bridge は scheduled `CefDoMessageLoopWork` を AppKit run loop に統合し、busy polling しない。out-of-process host は host 自身の run loop に閉じ込め、SwiftUI main actor を CEF thread callback で block しない。

### 5. Network / DevTools / extension

- Network Service を `--proxy-server` または request-context preference で設定する。CEF の proxy flags は HTTP / SOCKS / PAC を扱える（[CEF Proxy Resolution](https://chromiumembedded.github.io/cef/general_usage#proxy-resolution)）。
- request interception / response filtering は CEF capability として L2 cache、test capture に利用できる（[CEF Request Handling](https://chromiumembedded.github.io/cef/general_usage#request-handling)）。
- remote-debugging port は開かない。開発者ツールはCEFのnative `ShowDevTools`を明示操作時だけ生成する。
- CEF v150の公開`CefRequestContext`には旧`LoadExtension` APIがない。Gargantua custom CEFは、Chromiumの`UnpackedInstaller`と`ExtensionRegistrar`へ接続するversioned private C ABIだけを1本のCEF patchで追加する。Gargantua側がmanaged package、profile binding、permission、enabled集合を所有し、起動時にcommand-line/unpacked extensionを一度無効化してから許可済み集合だけを再適用する（[固定CEF header](https://github.com/chromiumembedded/cef/blob/b88780525f76c1c1d67d30b87e3b16bb37955175/include/cef_request_context.h)、[Chromium `UnpackedInstaller`](https://chromium.googlesource.com/chromium/src/+/refs/tags/150.0.7871.115/extensions/browser/unpacked_installer.h)）。Chrome Extension API の全機能互換は仮定せず、manifestごとにsupported API probeを行う。

## Version / supply-chain policy

- `cef.version.json` に CEF revision、Chromium revision、platform archive URL、SHA-256、license digest を固定する。
- custom artifactでは`Chromium/source.json`、ordered patch seriesのdigest、private ABI IDも固定し、upstream binaryとcustom buildをmanifest上で区別する。
- custom artifactは、各architectureのexact framework digestに紐づくnative conformance receiptを必須とする。conformanceはprivate ABI symbolの存在だけでなく、実CEF profileでのMV3 content script実行、別profileへの非漏洩、個別disable/re-enable、全unpacked reset後の停止を確認する。arm64/x86_64のreceiptが揃わないmanifestは拒否する。
- main / Helper / framework / resources を同一 release から揃え、混在を拒否する。
- release CI で arm64 と x86_64 を別に smoke test し、universal packaging を検証する。
- CEF/Chromium security release を監視し、critical patch は通常 release cadence を待たない。
- SBOM と CEF BSD license / Chromium notices を配布物に含める。CEF binary distribution も license text を配布に含めるよう案内している（[CEF binary distributions](https://chromiumembedded.github.io/cef/general_usage#using-a-binary-distribution)）。
- code signature、Hardened Runtime、notarization、Helper bundle identifier、entitlement を release test する。
- macOS cookie暗号鍵が他のCEF/Chromium appと衝突しないよう、検証済みframeworkをcopyした後、署名前にexact 1件の`Chromium Safe Storage` markerを同長の`Gargantua Browser Key`へ置換する。markerの件数または長さが変わるCEF更新はfail-closedにする。

## Consequences

- Chromium と WebKit を同じ native app から扱える。
- CEF の大きな artifact、C++ build、頻繁な security update が必要になる。
- windowless composition と IME/accessibility は大きな実装項目になる。
- CEF が未同梱の通常Swift buildでもCore contractを検証できるが、Chromium capabilityは公開しない。
- Google Chrome 固有 service / API key 機能は Chromium/CEF だけでは得られない。必要な capability として個別評価する。

## Rejected shortcuts

- `no_sandbox=true` を通常 build で使わない。
- `ignore_certificate_errors` を通常 profile で使わない。
- global CEF request context を全 profile で共有しない。
- user の既存 Chrome remote-debugging endpoint へ暗黙 attach しない。
- CEF callback から synchronous に Browser Core / SQLite を待たない。
