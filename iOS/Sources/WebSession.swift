import Foundation
import WebKit
import SwiftUI
import GargantuaCore
import GargantuaWebKit
import GargantuaBridge

@MainActor
final class WebSession: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let view: WKWebView
    let tab: BrowserTab
    @Published private(set) var committedURL: URL?
    @Published private(set) var loading = false
    @Published private(set) var back = false
    @Published private(set) var forward = false
    @Published private(set) var title = ""
    @Published private(set) var failure: String?
    @Published private(set) var prompt: Prompt?
    private var pendingApproval: CheckedContinuation<Bool, Never>?
    private var approvalTimeout: Task<Void, Never>?
    private weak var owner: BrowserStore?
    private let profile: BrowserProfile
    private let connection: RustCoreConnection
    private let bridge: BrowserSessionBridge
    private let downloadRoot: URL
    private var downloads: [ObjectIdentifier: (WKDownload, BrowserDownload)] = [:]
    var isDownloading: Bool { !downloads.isEmpty }
    private var titleObserver: NSKeyValueObservation?
    private var navigation: WKNavigation?
    private var navigationID = UUID()
    private weak var requestedNavigation: WKNavigation?
    private var requestedTransition: HistoryTransition?
    private var transition: HistoryTransition?
    private var nextTransition: HistoryTransition = .link
    private var nextReplay: NavigationReplaySafety = .requiresUserConfirmation
    private var replay: NavigationReplaySafety = .requiresUserConfirmation
    private var stopped = false

    init(tab: BrowserTab, profile: BrowserProfile, dataStore: WKWebsiteDataStore,
         connection: RustCoreConnection, owner: BrowserStore, downloadRoot: URL) async throws {
        self.tab = tab
        self.connection = connection
        self.owner = owner
        self.profile = profile
        self.downloadRoot = downloadRoot
        guard tab.profileID == profile.id, profile.isEphemeral != dataStore.isPersistent else {
            throw ShellIssue.wrongProfile
        }
        bridge = try await BrowserSessionBridge.attach(tab: tab, connection: connection)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = profile.browserSettings.webKit.javaScriptEnabled
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = profile.browserSettings.webKit.mediaAutoplayEnabled ? [] : .all
        view = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.allowsLinkPreview = profile.browserSettings.webKit.linkPreviewsEnabled
        titleObserver = view.observe(\.title, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped, !self.loading, let title = self.view.title,
                      !title.isEmpty, self.title != title, self.committedURL == self.view.url else { return }
                self.title = title
                self.publish(.complete)
            }
        }
    }

    func setVisible(_ visible: Bool) {
        if !visible { cancelPrompt() }
        owner?.run { [weak self] in
            guard let self, !stopped else { return }
            try await bridge.surfaceChanged(attached: visible)
        }
    }

    static func canOpen(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.absoluteString.utf8.count <= 8192 else { return false }
        return true
    }

    func open(_ url: URL, transition: HistoryTransition? = .typed) {
        guard !stopped, Self.canOpen(url) else { owner?.message = ShellIssue.badAddress.localizedDescription; return }
        failure = nil
        loading = true
        cancelPrompt()
        requestedTransition = transition
        requestedNavigation = view.load(URLRequest(url: url))
        if requestedNavigation == nil {
            loading = false
            failure = ShellIssue.badAddress.localizedDescription
        }
    }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        titleObserver = nil
        cancelPrompt()
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        await bridge.close()
        let pending = downloads.values
        downloads.removeAll()
        for (download, record) in pending {
            download.delegate = nil
            _ = await download.cancel()
            var cancelled = record
            cancelled.state = .cancelled
            cancelled.updatedAt = Date()
            do {
                try await connection.perform("download.save", ["value": .init(cancelled)])
                try removePartial(record)
            } catch { owner?.message = error.localizedDescription }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard !stopped else { return .cancel }
        if action.targetFrame?.isMainFrame == false { return .allow }
        guard let url = action.request.url, Self.canOpen(url) else { return .cancel }
        if action.targetFrame == nil {
            if action.navigationType == .linkActivated, owner?.visiblePage === self {
                owner?.run { [weak self] in
                    guard let self, !stopped, owner?.visiblePage === self else { return }
                    try await owner?.newTab(url: url)
                }
            }
            return .cancel
        }
        if action.shouldPerformDownload { return .download }
        if action.navigationType != .reload, owner?.visiblePage === self {
            owner?.clearFiles(tab.id)
        }
        nextReplay = action.request.httpMethod == "GET" && action.request.httpBody == nil &&
            action.request.httpBodyStream == nil && action.navigationType != .formSubmitted &&
            action.navigationType != .formResubmitted ? .safeGET : .prohibited
        switch action.navigationType {
        case .formSubmitted, .formResubmitted: nextTransition = .formSubmit
        case .reload: nextTransition = .reload
        case .backForward: nextTransition = .historyNavigation
        default: nextTransition = .link
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if !response.isForMainFrame { return .allow }
        guard let url = response.response.url, Self.canOpen(url) else { return .cancel }
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        return !response.canShowMIMEType || disposition?.lowercased().hasPrefix("attachment") == true ? .download : .allow
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard !stopped else { return }
        cancelPrompt()
        self.navigation = navigation
        navigationID = UUID()
        transition = requestedNavigation === navigation ? requestedTransition : nextTransition
        requestedNavigation = nil
        replay = nextReplay
        nextReplay = .requiresUserConfirmation
        loading = true
        failure = nil
        owner?.run { [weak self, navigationID, replay] in
            guard let self, !stopped else { return }
            try await bridge.begin(navigationID, replaySafety: replay)
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard !stopped, self.navigation === navigation, let url = webView.url, Self.canOpen(url) else { return }
        committedURL = url
        title = webView.title ?? url.host ?? ""
        if owner?.visiblePage === self, owner?.editing == false { owner?.address = url.absoluteString }
        publish(.interactive)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !stopped, self.navigation === navigation else { return }
        loading = false
        title = webView.title.flatMap { $0.isEmpty ? nil : $0 } ?? committedURL?.host ?? ""
        publish(.complete)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        guard !stopped, self.navigation === navigation else { return }
        loading = false
        if (error as NSError).code != NSURLErrorCancelled { failure = error.localizedDescription }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        guard !stopped, self.navigation === navigation else { return }
        loading = false
        if (error as NSError).code != NSURLErrorCancelled { failure = error.localizedDescription; publish(.failed) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !stopped else { return }
        cancelPrompt()
        loading = false
        failure = "ページの処理が終了しました。再読み込みしてください。"
        publish(.crashed)
    }

    private func publish(_ state: TabLoadingState) {
        back = view.canGoBack
        forward = view.canGoForward
        guard let committedURL else { return }
        let visit = state == .complete ? transition : nil
        owner?.run { [weak self, navigationID, title, replay] in
            guard let self, !stopped else { return }
            try await bridge.publish(document: navigationID, url: committedURL, title: title,
                                     state: state, transition: visit, replaySafety: replay)
            try await owner?.refresh()
        }
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        guard webView === view, frame.isMainFrame, let url = committedURL,
              WebKitCapturePolicy.permitsCapture(origin: origin, frame: frame, document: url) else { return .deny }
        let scopes: Set<PermissionScope>
        let label: String
        switch type {
        case .camera:
            scopes = [.cameraCapture]
            label = "カメラ"
        case .microphone:
            scopes = [.microphoneCapture]
            label = "マイク"
        case .cameraAndMicrophone:
            scopes = [.cameraCapture, .microphoneCapture]
            label = "カメラとマイク"
        @unknown default: return .deny
        }
        let document = navigationID
        guard isCurrent(document), let host = url.host else { return .deny }
        let port = url.port.map { $0 == 443 ? "" : ":\($0)" } ?? ""
        guard let request = try? await bridge.requestMedia(origin: "https://\(host)\(port)", scopes: scopes),
              isCurrent(document) else { return .deny }
        let approved = await ask(title: "\(label) の使用を許可しますか？",
                                 detail: request.origin, button: "今回のみ許可")
        let granted = try? await bridge.answerMedia(request, approved: approved && isCurrent(document))
        return granted == true && isCurrent(document) ? .grant : .deny
    }

    private func isCurrent(_ document: UUID) -> Bool {
        !stopped && navigationID == document && owner?.visiblePage === self && owner?.panel == nil &&
            committedURL != nil && committedURL == view.url && UIApplication.shared.applicationState == .active
    }

    struct Prompt: Identifiable {
        let id = UUID()
        let title: String
        let detail: String
        let button: String
    }

    private func ask(title: String, detail: String, button: String) async -> Bool {
        guard !stopped, owner?.visiblePage === self, owner?.panel == nil, prompt == nil,
              UIApplication.shared.applicationState == .active else { return false }
        let dialog = Prompt(title: title, detail: detail, button: button)
        return await withCheckedContinuation { continuation in
            pendingApproval = continuation
            prompt = dialog
            approvalTimeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
                self?.answer(dialog.id, approved: false)
            }
        }
    }

    func answer(_ id: UUID, approved: Bool) {
        guard prompt?.id == id, let continuation = pendingApproval else { return }
        approvalTimeout?.cancel()
        approvalTimeout = nil
        pendingApproval = nil
        prompt = nil
        continuation.resume(returning: approved)
    }

    func cancelPrompt() {
        if let id = prompt?.id { answer(id, approved: false) }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        loading = false
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        loading = false
        download.delegate = self
    }

    static func safeName(_ raw: String) -> String {
        let text = String(raw.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !"/\\:\u{202e}\u{202d}".unicodeScalars.contains($0)
        }.prefix(60)).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return text.isEmpty ? "download" : text
    }

    private func removePartial(_ item: BrowserDownload) throws {
        let directory = downloadRoot.appending(path: item.profileID.description).appending(path: item.id.description)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        guard !stopped, !profile.isEphemeral, prompt == nil, owner?.visiblePage === self,
              let url = response.url, Self.canOpen(url) else {
            owner?.message = "通常プロフィールの表示中のタブでダウンロードしてください。"
            return nil
        }
        let name = Self.safeName(suggestedFilename)
        let document = navigationID
        let approved = await ask(title: "このファイルを保存しますか？",
                                 detail: "\(url.host ?? "")\n\(name)", button: "ダウンロード")
        guard approved, !stopped, owner?.visiblePage === self, document == navigationID else { return nil }
        let id = DownloadID()
        let directory = downloadRoot.appending(path: profile.id.description).appending(path: id.description)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            let record = BrowserDownload(
                id: id, profileID: profile.id, tabID: tab.id, sourceURL: url, destinationToken: id.description,
                suggestedFilename: name, state: .downloading,
                totalBytes: response.expectedContentLength < 0 ? nil : response.expectedContentLength
            )
            try await connection.perform("download.save", ["value": .init(record)])
            guard !stopped, owner?.visiblePage === self, document == navigationID else {
                var cancelled = record
                cancelled.state = .cancelled
                try await connection.perform("download.save", ["value": .init(cancelled)])
                try removePartial(record)
                return nil
            }
            downloads[ObjectIdentifier(download)] = (download, record)
            return directory.appending(path: name)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            owner?.message = error.localizedDescription
            return nil
        }
    }

    func downloadDidFinish(_ download: WKDownload) { complete(download, error: nil) }
    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        complete(download, error: error)
    }
    private func complete(_ download: WKDownload, error: (any Error)?) {
        guard var item = downloads.removeValue(forKey: ObjectIdentifier(download))?.1 else { return }
        if error != nil { try? removePartial(item) }
        item.updatedAt = Date()
        item.state = error == nil ? .completed : .failed
        item.failureDescription = error?.localizedDescription
        if error == nil, let name = item.suggestedFilename {
            let file = downloadRoot.appending(path: profile.id.description)
                .appending(path: item.id.description).appending(path: name)
            if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                item.receivedBytes = Int64(size)
            }
        }
        owner?.run { [weak owner, connection] in
            guard owner?.snapshot.profiles.contains(where: { $0.id == item.profileID }) == true else { return }
            try await connection.perform("download.save", ["value": .init(item)])
            try await owner?.refresh()
        }
    }
}
