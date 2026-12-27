import Foundation
import GargantuaCore
import GargantuaSync
import SwiftUI
import UniformTypeIdentifiers
import WebKit

extension BrowserStore {
    func homeFile(_ id: ProfileID) -> URL? {
        databaseURL?.deletingLastPathComponent()
            .appendingPathComponent("ApprovedHomes").appendingPathComponent(id.description + ".json")
    }

    func installHome(_ package: HomePackage, for profile: ProfileID) throws {
        guard let file = homeFile(profile) else { throw ShellIssue.noTarget }
        let root = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var excluded = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        try JSONEncoder().encode(package).write(to: file, options: [.atomic, .completeFileProtection])
        homeRevision = UUID()
    }

    func removeHome(for profile: ProfileID) throws {
        if let file = homeFile(profile), FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
            homeRevision = UUID()
        }
    }
}

struct MobileHome: View {
    @ObservedObject var browser: BrowserStore
    let profile: ProfileID
    @State private var home: HomePackage?

    var body: some View {
        Group {
            if let home {
                VStack(spacing: 8) {
                    HStack {
                        Label(home.name, systemImage: "house").font(.headline)
                        Spacer()
                        Button("標準に戻す") { browser.run { try browser.removeHome(for: profile) } }
                            .font(.caption)
                    }
                    LocalHomePage(package: home) { url in
                        browser.openShared(profile, url)
                    }
                    .frame(minHeight: 300, idealHeight: 390)
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                }
            } else { Color.clear.frame(height: 0) }
        }.task {
            guard let url = browser.homeFile(profile) else { return }
            home = await Task.detached {
                guard let data = try? Data(contentsOf: url) else { return nil as HomePackage? }
                return try? JSONDecoder().decode(HomePackage.self, from: data)
            }.value
        }
    }
}

/// An approved mobile home is a static local view. It shares neither a
/// website data store, native bridge, browser permissions nor network access.
struct LocalHomePage: UIViewRepresentable {
    let package: HomePackage
    let open: (URL) -> Void
    func makeCoordinator() -> Handler { Handler(package, open: open) }
    func makeUIView(context: Context) -> WKWebView { context.coordinator.makeView() }
    func updateUIView(_ uiView: WKWebView, context: Context) {}

    @MainActor
    final class Handler: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
        static let entry = URL(string: "gargantua-home://assets/index.html")!
        let package: HomePackage
        let open: (URL) -> Void
        init(_ package: HomePackage, open: @escaping (URL) -> Void) {
            self.package = package
            self.open = open
        }
        private static var networkFilter: WKContentRuleList?

        func makeView() -> WKWebView {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.defaultWebpagePreferences.allowsContentJavaScript = false
            config.setURLSchemeHandler(self, forURLScheme: "gargantua-home")
            let web = WKWebView(frame: .zero, configuration: config)
            web.navigationDelegate = self
            web.allowsLinkPreview = false
            // Enforce offline rendering before parsing any user-provided HTML.
            // The navigation delegate separately handles taps on normal links.
            if let rules = Self.networkFilter {
                web.configuration.userContentController.add(rules)
                web.load(URLRequest(url: Self.entry))
            } else {
                let rule = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}]"#
                WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: "org.gargantua.browser.offline-home.v1", encodedContentRuleList: rule
                ) { [weak web] rules, _ in
                    guard let rules, let web else { return }
                    Self.networkFilter = rules
                    web.configuration.userContentController.add(rules)
                    web.load(URLRequest(url: Self.entry))
                }
            }
            return web
        }

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            guard let url = task.request.url, url.host == "assets",
                  var data = package.files[String(url.path.dropFirst())] else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            if url == Self.entry {
                let policy = """
                <!doctype html><meta charset="utf-8">
                <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src gargantua-home: data:; style-src 'unsafe-inline' gargantua-home:; font-src gargantua-home: data:; form-action 'none'; base-uri 'none'">
                <meta name="referrer" content="no-referrer">
                <meta http-equiv="x-dns-prefetch-control" content="off">
                <meta name="viewport" content="width=device-width, initial-scale=1">
                """
                data = Data(policy.utf8) + data
            }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
            task.didReceive(data)
            task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if action.request.url == Self.entry, action.targetFrame?.isMainFrame == true { return .allow }
            if action.navigationType == .linkActivated, let url = action.request.url,
               WebSession.canOpen(url) { open(url) }
            return .cancel
        }
    }
}
