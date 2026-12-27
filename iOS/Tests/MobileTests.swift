import Foundation
import GargantuaBridge
import GargantuaCore
import GargantuaSync
import Network
import UIKit
import WebKit
import XCTest
@testable import GargantuaMobile

@MainActor
final class MobileTests: XCTestCase {
    func testEncryptedReplicaThroughMobileFFIDoesNotReplaceTheActiveTab() async throws {
        struct Key: Decodable, Sendable { let key: String }
        struct File: Decodable, Sendable { let fileName: String; let payload: String }
        let a = try RustCoreConnection()
        let b = try RustCoreConnection()
        let profile = BrowserProfile(name: "Mac", preferredEngine: .webkit)
        let first = EngineIndependentBrowserState(connection: a)
        try await first.addProfile(profile)
        let url = try XCTUnwrap(URL(string: "https://example.org/mobile"))
        _ = try await first.openTab(profileID: profile.id, url: url, engineID: .webkit)
        try await a.perform("launcher.toggle", ["profileId": .init(profile.id), "url": .init(url)])
        let phone = EngineIndependentBrowserState(connection: b)
        let local = BrowserProfile(name: profile.name, preferredEngine: .webkit)
        try await phone.addProfile(local)
        let existing = try await phone.openTab(profileID: local.id, url: nil, engineID: .webkit)
        let key: Key = try await a.request("sync.key")
        var parameters: CoreParameters = [
            "key": .init(key.key), "sections": .init(["tabs", "favorites"]), "deviceName": .init("Mac")
        ]
        let file: File = try await a.request("sync.export", parameters)
        XCTAssertFalse(file.payload.contains("example.org"))
        parameters["fileName"] = .init(file.fileName)
        parameters["payload"] = .init(file.payload)
        parameters["deviceName"] = .init("iOS")
        for _ in 0..<2 { try await b.perform("sync.import", parameters) }
        let snapshot = try await phone.checkedSnapshot()
        XCTAssertEqual(snapshot.profiles.count, 2)
        XCTAssertEqual(profile.displayName(in: [profile]), "Mac")
        XCTAssertEqual(Set(snapshot.profiles.map(\.name)), ["Mac"])
        XCTAssertNotEqual(profile.displayName(in: snapshot.profiles), local.displayName(in: snapshot.profiles))
        XCTAssertEqual(snapshot.tabs.map(\.id), [existing.id])
        XCTAssertEqual(snapshot.launcherItems.map(\.url), [url])
        let library: SyncLibrary = try await b.request("sync.library", parameters)
        XCTAssertEqual(library.groups.first?.tabs.first?.url, url)
        XCTAssertEqual(library.groups.first?.profileId, profile.id)
    }

    func testSavingOneEditedPreferenceKeepsIncomingNameAndUnrelatedOptions() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = BrowserStore(root: root, defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        try await store.start()
        let original = try XCTUnwrap(store.profile)
        var incoming = original
        incoming.name = "Remote"
        incoming.browserSettings.webKit.linkPreviewsEnabled.toggle()
        try await store.changeSettings(incoming, original: original)
        var draft = original
        draft.browserSettings.webKit.javaScriptEnabled.toggle()
        try await store.changeSettings(draft, original: original)
        let saved = try XCTUnwrap(store.profile)
        XCTAssertEqual(saved.name, incoming.name)
        XCTAssertEqual(saved.browserSettings.webKit.linkPreviewsEnabled, incoming.browserSettings.webKit.linkPreviewsEnabled)
        XCTAssertEqual(saved.browserSettings.webKit.javaScriptEnabled, draft.browserSettings.webKit.javaScriptEnabled)
    }

    func testApprovedHomeIsStaticAndSeparateFromBrowserSessions() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = BrowserStore(root: root, defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        try await store.start()
        let owner = try XCTUnwrap(store.profileID)
        let html = """
        <title>Local home</title><link rel="stylesheet" href="style.css">
        <script>document.title = 'Ran script'</script><main>Local content</main>
        """
        let package = HomePackage(name: "Home", files: [
            "index.html": Data(html.utf8), "style.css": Data("main { color: rgb(12, 34, 56) }".utf8)
        ])
        try store.installHome(package, for: owner)
        let file = try XCTUnwrap(store.homeFile(owner))
        let saved = try JSONDecoder().decode(HomePackage.self, from: Data(contentsOf: file))
        XCTAssertEqual(saved, package)
        let handler = LocalHomePage.Handler(saved) { _ in XCTFail("No automatic navigation") }
        let view = handler.makeView()
        // Match the visible, sized view SwiftUI provides during a cold WebKit launch.
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap {
            ($0 as? UIWindowScene)?.keyWindow
        }.first)
        view.frame = window.bounds
        window.addSubview(view)
        defer { view.removeFromSuperview() }
        let loaded = try await eventually("home (loading: \(view.isLoading), title: \(view.title ?? "nil"))") {
            view.url == LocalHomePage.Handler.entry && !view.isLoading && view.title?.isEmpty == false
        }
        guard loaded else { return } // The timeout was recorded. There is no DOM to inspect.
        XCTAssertEqual(view.title, "Local home")
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        XCTAssertFalse(view.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        let color = try await view.evaluateJavaScript("getComputedStyle(document.querySelector('main')).color")
        XCTAssertEqual(color as? String, "rgb(12, 34, 56)")
        XCTAssertTrue(store.visits.isEmpty)
        try store.removeHome(for: owner)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testRealWebKitAndRustHaveOneCommittedVisit() async throws {
        let server = try await TestSite.start()
        defer { server.listener.cancel() }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let browser = BrowserStore(root: root, defaults: defaults)
        try await browser.start()
        let original = try XCTUnwrap(browser.profile)
        try await browser.submit(server.url.absoluteString)
        try await eventually { (browser.visits.count == 1 && browser.selected?.title == "Gargantua Test") || browser.page?.failure != nil }
        XCTAssertNil(browser.message)
        XCTAssertNil(browser.page?.failure)
        XCTAssertEqual(browser.visits.first?.url, server.url)
        XCTAssertEqual(browser.selected?.url, server.url)
        XCTAssertEqual(browser.selected?.title, "Gargantua Test")
        try await browser.toggleFavorite()
        XCTAssertEqual(browser.favorites.first?.url, server.url)
        let cookieStore = try XCTUnwrap(browser.page?.view.configuration.websiteDataStore.httpCookieStore)
        let cookies = await cookieStore.allCookies()
        XCTAssertTrue(cookies.contains { $0.name == "gargantua_fixture" })
        try await browser.createProfile(name: "Other", isPrivate: false)
        let other = try XCTUnwrap(browser.profile)
        let otherCookies = await browser.page?.view.configuration.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertEqual(otherCookies?.count, 0)
        XCTAssertEqual(browser.favorites.count, 0)
        XCTAssertEqual(browser.visits.count, 0)
        try await browser.activate(original.id)
        XCTAssertEqual(browser.visits.count, 1)
        try await browser.clearHistory()
        XCTAssertTrue(browser.visits.isEmpty)
        try await browser.deleteProfile(other.id)
        XCTAssertEqual(browser.snapshot.profiles.count, 1)
    }

    func testBusyStoreCancellationAndDelayedReleaseDoNotOrphanProfile() async throws {
        let server = try await TestSite.start()
        defer { server.listener.cancel() }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let browser = BrowserStore(root: root, defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        try await browser.start()
        let original = try XCTUnwrap(browser.profileID)
        try await browser.submit(server.url.absoluteString)
        try await eventually { browser.visits.count == 1 }
        // Keep a real view alive beyond its owner's lifetime, as can happen
        // during a view transition or delayed WebKit network shutdown.
        var retained: WKWebView? = try XCTUnwrap(browser.page?.view)
        try await browser.createProfile(name: "Keep", isPrivate: false)
        let other = try XCTUnwrap(browser.profileID)
        let first = Task { try await browser.deleteProfile(original) }
        try await Task.sleep(for: .milliseconds(350))
        first.cancel()
        do {
            try await first.value
            XCTFail("A live WKWebView must block removal")
        } catch is CancellationError {}
        try await browser.refresh()
        XCTAssertTrue(browser.snapshot.profiles.contains { $0.id == original })
        let retry = Task { try await browser.deleteProfile(original) }
        try await Task.sleep(for: .milliseconds(8_500))
        XCTAssertEqual(retained?.configuration.websiteDataStore.identifier, original.rawValue)
        retained = nil
        try await retry.value
        let stores = await WKWebsiteDataStore.allDataStoreIdentifiers
        XCTAssertFalse(stores.contains(original.rawValue))
        XCTAssertEqual(browser.snapshot.profiles.map(\.id), [other])
        XCTAssertEqual(browser.profileID, other)
    }

    func testClosingLastPrivateTabAndRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        var first: BrowserStore? = BrowserStore(root: root, defaults: defaults)
        try await first?.start()
        try await first?.newTab()
        let expected = first?.selected?.id
        try await first?.createProfile(name: "Secret", isPrivate: true)
        XCTAssertEqual(first?.page?.view.configuration.websiteDataStore.isPersistent, false)
        let privateTab = try XCTUnwrap(first?.selected?.id)
        try await first?.close(privateTab)
        XCTAssertEqual(first?.snapshot.profiles.count, 1)
        XCTAssertEqual(first?.selected?.id, expected)
        try await first?.createProfile(name: "Private", isPrivate: true)
        let released = { [weak first] in first == nil }
        first = nil
        try await eventually { released() }
        let second = BrowserStore(root: root, defaults: defaults)
        try await second.start()
        XCTAssertFalse(second.isPrivate)
        XCTAssertEqual(second.snapshot.profiles.count, 1)
        XCTAssertEqual(second.tabs.count, 2)
        XCTAssertEqual(second.selected?.id, expected)
    }

    func testExternalQueueKeepsOriginAndSelectionTogether() async throws {
        let site = try await TestSite.start()
        defer { site.listener.cancel() }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let browser = BrowserStore(root: root, defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        try await browser.start()
        let original = try XCTUnwrap(browser.profileID)
        try await browser.createProfile(name: "Private", isPrivate: true)
        let secret = try XCTUnwrap(browser.profileID)
        try await browser.receive(site.url.appending(path: "first"))
        let first = try XCTUnwrap(browser.incoming)
        XCTAssertEqual(first.availableProfileIDs, [original])
        XCTAssertFalse(first.origin.contains("/test"))
        let second = site.url.appending(path: "second")
        try await browser.receive(second)
        XCTAssertEqual(browser.incoming?.id, first.id)
        XCTAssertNil(browser.selected?.url)
        do {
            try await browser.openExternal(first.id, in: secret)
            XCTFail("Private profile was accepted for an external link")
        } catch { XCTAssertEqual(browser.incoming, first) }
        try await browser.cancelIncoming(first.id)
        let remaining = try XCTUnwrap(browser.incoming)
        XCTAssertNotEqual(remaining.id, first.id)
        try await browser.openExternal(remaining.id, in: original)
        XCTAssertEqual(browser.profileID, original)
        XCTAssertNil(browser.incoming)
        try await eventually { browser.visits.count == 1 }
        XCTAssertEqual(browser.visits.first?.url, second)
        XCTAssertEqual(browser.visits.first?.transition, .external)
        XCTAssertEqual(browser.tabs.count, 2)
    }

    func testWebContentEvictionDoesNotCreateANewVisit() async throws {
        let site = try await TestSite.start()
        defer { site.listener.cancel() }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let browser = BrowserStore(root: root, defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        try await browser.start()
        try await browser.submit(site.url.absoluteString)
        try await eventually { browser.visits.count == 1 }
        let first = try XCTUnwrap(browser.selected?.id)
        let original = try XCTUnwrap(browser.page)
        let visit = try XCTUnwrap(browser.visits.first?.id)
        XCTAssertEqual(browser.visits.first?.transition, .typed)
        try await browser.newTab()
        await browser.removeInactivePages()
        try await browser.select(first)
        XCTAssertFalse(browser.page === original)
        try await eventually { browser.page?.committedURL == site.url && browser.page?.loading == false }
        await browser.waitForPendingActions()
        XCTAssertEqual(browser.visits.map(\.id), [visit])
        XCTAssertNil(browser.message)
    }

    func testMemoryPressureKeepsSubmittedFormAndRestartNeverReplaysIt() async throws {
        let site = try await TestSite.start()
        defer { site.listener.cancel() }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let submitted = site.url.appending(path: "submitted")
        weak var previous: BrowserStore?
        do {
            let browser = BrowserStore(root: root, defaults: defaults)
            previous = browser
            try await browser.start()
            try await browser.navigate(site.url.appending(path: "form"))
            try await eventually { browser.selected?.title == "Submitted" && browser.selected?.url == submitted }
            XCTAssertNotEqual(browser.selected?.replaySafety, .safeGET)
            let result = try XCTUnwrap(browser.page)
            let visits = browser.visits.map(\.id)
            try await browser.newTab()
            await browser.removeInactivePages()
            try await browser.select(result.tab.id)
            await browser.waitForPendingActions()
            XCTAssertTrue(browser.page === result)
            XCTAssertEqual(browser.visits.map(\.id), visits)
        }
        try await eventually { previous == nil }
        let restarted = BrowserStore(root: root, defaults: defaults)
        try await restarted.start()
        XCTAssertEqual(restarted.selected?.url, submitted)
        XCTAssertNil(restarted.page?.view.url)
        XCTAssertFalse(try XCTUnwrap(restarted.page).loading)
        XCTAssertEqual(restarted.message, ShellIssue.unsafeRestore.localizedDescription)
    }

    func testDownloadRequiresALivePromptAndPersistsOnlyApprovedFile() async throws {
        let site = try await TestSite.start()
        defer { site.listener.cancel() }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let browser = BrowserStore(root: root, defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        try await browser.start()
        let page = try XCTUnwrap(browser.page)
        let file = site.url.appending(path: "file")
        try await browser.navigate(file)
        try await eventually { page.prompt != nil }
        let first = try XCTUnwrap(page.prompt)
        page.answer(first.id, approved: false)
        try await browser.navigate(file)
        try await eventually { page.prompt != nil }
        let next = try XCTUnwrap(page.prompt)
        page.answer(first.id, approved: true)
        XCTAssertEqual(page.prompt?.id, next.id)
        XCTAssertTrue(browser.downloads.isEmpty)
        page.answer(next.id, approved: true)
        try await eventually { browser.downloads.first?.state == .completed }
        let record = try XCTUnwrap(browser.downloads.first)
        XCTAssertEqual(browser.downloads.count, 1)
        XCTAssertEqual(record.receivedBytes, Int64("Gargantua".utf8.count))
        let saved = try XCTUnwrap(browser.file(record))
        XCTAssertEqual(try Data(contentsOf: saved), Data("Gargantua".utf8))
        XCTAssertTrue(browser.visits.isEmpty)
        XCTAssertNil(browser.message)
    }

    func testColdStartRemovesOnlyInterruptedAppDownloads() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let profile = BrowserProfile(name: "保存テスト", preferredEngine: .webkit)
        let downloads = root.appending(path: "Downloads").appending(path: profile.id.description)
        let finished = DownloadID()
        let interrupted = DownloadID()
        let address = try XCTUnwrap(URL(string: "https://example.invalid/asset"))
        let database = root.appending(path: "Browser.sqlite3")
        func prepare() async throws {
            let bridge = try await Task.detached { try RustCoreConnection(databaseURL: database) }.value
            let state = EngineIndependentBrowserState(connection: bridge)
            try await state.addProfile(profile)
            for id in [finished, interrupted] {
                let folder = downloads.appending(path: id.description)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data([1, 2, 3]).write(to: folder.appending(path: "asset.bin"))
                let item = BrowserDownload(id: id, profileID: profile.id, sourceURL: address,
                                           destinationToken: id.description, suggestedFilename: "asset.bin",
                                           state: id == finished ? .completed : .downloading, receivedBytes: 3)
                try await bridge.perform("download.save", ["value": .init(item)])
            }
        }
        try await prepare()
        let browser = BrowserStore(root: root, defaults: defaults)
        try await browser.start()
        let saved = try XCTUnwrap(browser.downloads.first { $0.id == finished })
        let failed = try XCTUnwrap(browser.downloads.first { $0.id == interrupted })
        XCTAssertEqual(failed.state, .failed)
        XCTAssertNil(browser.file(failed))
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloads.appending(path: interrupted.description).path))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(browser.file(saved))), Data([1, 2, 3]))
    }

    func testUnsafeInputIsRejectedAndDownloadNameIsBounded() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let browser = BrowserStore(root: root, defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        try await browser.start()
        for input in ["file:///private", "javascript:alert(0)", "https://user:password@invalid.test"] {
            do { try await browser.submit(input); XCTFail("Unexpectedly accepted \(input)") }
            catch { XCTAssertNil(browser.selected?.url) }
        }
        XCTAssertEqual(WebSession.safeName("../../tmp/secret.txt"), "tmpsecret.txt")
        XCTAssertLessThan(WebSession.safeName(String(repeating: "🐙", count: 200)).utf8.count, 255)
    }

    @discardableResult
    private func eventually(
        _ detail: @autoclosure () -> String = "expected state",
        file: StaticString = #filePath, line: UInt = #line,
        _ test: @MainActor () -> Bool
    ) async throws -> Bool {
        // The first navigation on a cold simulator starts several WebKit processes.
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
        while !test() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(detail())", file: file, line: line)
                return false
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return true
    }
}

private struct TestSite: Sendable {
    let listener: NWListener
    let url: URL

    static func start() async throws -> TestSite {
        let options = NWParameters.tcp
        options.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: options, on: .any)
        let queue = DispatchQueue(label: "org.gargantua.mobile.test")
        return try await withCheckedThrowingContinuation { continuation in
            server.newConnectionHandler = { connection in
                connection.start(queue: queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { bytes, _, _, failure in
                    guard let bytes, bytes.starts(with: Data("GET /".utf8)) ||
                            bytes.starts(with: Data("POST /test/submitted ".utf8)) else {
                        print("Fixture missing request", bytes?.count ?? -1, String(describing: failure))
                        connection.cancel()
                        return
                    }
                    let download = bytes.starts(with: Data("GET /test/file ".utf8))
                    let html: String
                    if download { html = "Gargantua" }
                    else if bytes.starts(with: Data("GET /test/form ".utf8)) {
                        html = "<form method=post action=/test/submitted></form><script>document.forms[0].submit()</script>"
                    } else if bytes.starts(with: Data("POST /test/submitted ".utf8)) {
                        html = "<title>Submitted</title>"
                    } else { html = "<!doctype html><title>Gargantua Test</title><p>Local WebKit fixture</p>" }
                    let metadata = download
                        ? "Content-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=Gargantua.txt"
                        : "Content-Type: text/html; charset=UTF-8"
                    let response = "HTTP/1.1 200 OK\r\n\(metadata)\r\n" +
                        "Content-Length: \(html.utf8.count)\r\nSet-Cookie: gargantua_fixture=1; Path=/\r\nConnection: close\r\n\r\n\(html)"
                    connection.send(content: Data(response.utf8), contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { error in
                        if let error { print("Fixture send error", error) }
                        connection.cancel()
                    })
                }
            }
            server.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    server.stateUpdateHandler = nil
                    guard let port = server.port?.rawValue, let url = URL(string: "http://127.0.0.1:\(port)/test") else {
                        continuation.resume(throwing: URLError(.badURL)); return
                    }
                    continuation.resume(returning: TestSite(listener: server, url: url))
                case .failed(let error):
                    server.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            server.start(queue: queue)
        }
    }
}
