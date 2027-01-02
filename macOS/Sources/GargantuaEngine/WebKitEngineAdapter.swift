import AppKit
import Foundation
import GargantuaCore
import GargantuaWebKit
import Network
import WebKit

@MainActor
public final class WebKitEngineAdapter: RenderingEngineAdapter, RenderingEngineAdapterLifecycle {
    private struct DashboardStoreKey: Hashable {
        let profileID: ProfileID
        let dashboardID: DashboardID
        let assetRevision: String
    }

    private struct EphemeralStoreEntry {
        let store: WKWebsiteDataStore
        let proxy: EngineProxyConfiguration?
        var sessionCount: Int
    }

    private var ephemeralStores: [ProfileID: EphemeralStoreEntry] = [:]
    private var dashboardStores: [DashboardStoreKey: EphemeralStoreEntry] = [:]
    private var isShuttingDown = false
    public let descriptor: EngineDescriptor
    public let isAvailable = true
    public let unavailabilityReason: String? = nil

    public init() {
        var capabilities: Set<EngineCapability> = [
            .developerTools, .contentBlocking, .pageAutomation, .screenshots,
            .nativeSurface, .javaScriptEvaluation, .proxyConfiguration,
            .persistentProfileStorage, .ephemeralProfileStorage,
            .mediaCapturePermissions, .downloads, .dashboardRendering, .dashboardAPI,
        ]
        if #available(macOS 15.4, *) {
            capabilities.insert(.extensions)
            capabilities.insert(.webKitWebExtension)
        }
        descriptor = EngineDescriptor(
            id: .webkit,
            displayName: "WebKit",
            version: ProcessInfo.processInfo.operatingSystemVersionString,
            capabilities: capabilities,
            pluginIdentifier: "org.gargantua.engine.webkit.builtin"
        )
    }

    public func makeSession(configuration: EngineSessionConfiguration) async throws -> any RenderingEngineSession {
        guard !isShuttingDown else { throw RenderingEngineError.sessionClosed }
        let dataStore: WKWebsiteDataStore
        let closeHandler: (@MainActor @Sendable () async -> Void)?
        if let dashboard = configuration.dashboard {
            let key = DashboardStoreKey(
                profileID: configuration.profileID,
                dashboardID: dashboard.dashboardID,
                assetRevision: dashboard.assetRevision
            )
            if var existing = dashboardStores[key] {
                guard existing.proxy == configuration.proxy else {
                    throw RenderingEngineError.launchFailed(
                        "A dashboard WebKit partition is already using a different proxy configuration"
                    )
                }
                existing.sessionCount += 1
                dashboardStores[key] = existing
                dataStore = existing.store
            } else {
                dataStore = .nonPersistent()
                dashboardStores[key] = EphemeralStoreEntry(
                    store: dataStore,
                    proxy: configuration.proxy,
                    sessionCount: 1
                )
            }
            closeHandler = { [weak self] in
                self?.releaseDashboardStore(for: key)
            }
        } else if configuration.isEphemeral {
            if var existing = ephemeralStores[configuration.profileID] {
                guard existing.proxy == configuration.proxy else {
                    throw RenderingEngineError.launchFailed(
                        "An ephemeral WebKit profile is already using a different proxy configuration"
                    )
                }
                existing.sessionCount += 1
                ephemeralStores[configuration.profileID] = existing
                dataStore = existing.store
            } else {
                dataStore = WebKitProfileStorage.makeStore(profileID: configuration.profileID.rawValue, ephemeral: true)
                ephemeralStores[configuration.profileID] = EphemeralStoreEntry(
                    store: dataStore,
                    proxy: configuration.proxy,
                    sessionCount: 1
                )
            }
            closeHandler = { [weak self] in
                self?.releaseEphemeralStore(for: configuration.profileID)
            }
        } else {
            dataStore = WebKitProfileStorage.makeStore(profileID: configuration.profileID.rawValue, ephemeral: false)
            closeHandler = nil
        }
        return WebKitEngineSession(
            configuration: configuration,
            dataStore: dataStore,
            closeHandler: closeHandler
        )
    }

    public func shutdownAll() async {
        isShuttingDown = true
        ephemeralStores.removeAll()
        dashboardStores.removeAll()
    }

    private func releaseEphemeralStore(for profileID: ProfileID) {
        guard var entry = ephemeralStores[profileID] else { return }
        entry.sessionCount -= 1
        if entry.sessionCount <= 0 { ephemeralStores.removeValue(forKey: profileID) }
        else { ephemeralStores[profileID] = entry }
    }

    private func releaseDashboardStore(for key: DashboardStoreKey) {
        guard var entry = dashboardStores[key] else { return }
        entry.sessionCount -= 1
        if entry.sessionCount <= 0 { dashboardStores.removeValue(forKey: key) }
        else { dashboardStores[key] = entry }
    }
}

@MainActor
public final class WebKitEngineSession: NSObject, RenderingEngineSession, MacEngineSurfaceProviding,
    EngineMediaPermissionContextProviding, DashboardAPIEngineSession {
    public let sessionID = UUID()
    public let engineID: RenderingEngineID = .webkit
    public let configuration: EngineSessionConfiguration
    public var eventHandler: EngineEventHandler?
    public fileprivate(set) var faviconBase64: String? {
        didSet { if oldValue != faviconBase64 { eventHandler?(.faviconChanged) } }
    }
    public var nativeView: NSView? { isClosed ? nil : webView }
    public weak var dashboardAPIHandler: (any DashboardAPIHandling)?
    public var isDashboardAPIEnabled = false
    public weak var permissionHandler: (any EnginePermissionHandling)?
    public weak var downloadHandler: (any EngineDownloadHandling)?

    public let webView: WKWebView
    public private(set) var navigationGeneration: UInt64 = 0
    private var isClosed = false
    private var titleObservation: NSKeyValueObservation?
    private var progressObservation: NSKeyValueObservation?
    private let dashboardBridge: WebKitDashboardBridge?
    private struct ActiveDownload {
        let download: WKDownload
        let request: EngineDownloadRequest
        let lease: EngineDownloadLease
        var progressObservation: NSKeyValueObservation?
    }
    private var pendingDownloads: [ObjectIdentifier: WKDownload] = [:]
    private var activeDownloads: [ObjectIdentifier: ActiveDownload] = [:]
    private var navigationContexts: [ObjectIdentifier: EngineNavigation] = [:]
    private var requestedNavigation: EngineNavigation?
    private var pendingActionNavigation: EngineNavigation?
    private var activeNavigation: EngineNavigation?
    private var permitsProgrammaticDashboardExit = false
    private var closeHandler: (@MainActor @Sendable () async -> Void)?

    init(
        configuration: EngineSessionConfiguration,
        dataStore: WKWebsiteDataStore,
        closeHandler: (@MainActor @Sendable () async -> Void)? = nil
    ) {
        self.configuration = configuration
        self.closeHandler = closeHandler
        let webConfiguration = WKWebViewConfiguration()
        if let dashboard = configuration.dashboard {
            let bridge = WebKitDashboardBridge(configuration: dashboard)
            webConfiguration.userContentController.addScriptMessageHandler(
                bridge,
                contentWorld: .page,
                name: "gargantua"
            )
            webConfiguration.userContentController.addUserScript(WKUserScript(
                source: Self.dashboardBootstrap(for: dashboard),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
            dashboardBridge = bridge
        } else {
            dashboardBridge = nil
        }
        if let proxy = configuration.proxy,
           let port = NWEndpoint.Port(rawValue: proxy.port) {
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(proxy.host), port: port)
            var proxyConfiguration = ProxyConfiguration(httpCONNECTProxy: endpoint)
            proxyConfiguration.applyCredential(username: "gargantua", password: proxy.bearerToken)
            // WKWebsiteDataStore is shared by every WebKit tab in a profile. Keep this profile
            // invariant identical for dashboard and ordinary sessions so a later tab cannot
            // accidentally route an existing dashboard through the shared web proxy.
            proxyConfiguration.excludedDomains = ["127.0.0.1"]
            dataStore.proxyConfigurations = [proxyConfiguration]
        }
        webConfiguration.websiteDataStore = dataStore
        webConfiguration.preferences.isElementFullscreenEnabled = true
        webConfiguration.defaultWebpagePreferences.allowsContentJavaScript =
            configuration.contentPreferences.javaScriptEnabled
        webConfiguration.mediaTypesRequiringUserActionForPlayback =
            configuration.contentPreferences.mediaAutoplayEnabled ? [] : .all
        // Engine-switch replacements load before SwiftUI attaches their surface. A zero-sized
        // WKWebView can finish navigation without producing an initial paint, leaving the newly
        // attached view blank until reload. Give the offscreen target a real viewport; Auto
        // Layout resizes it to the window when the two-phase switch commits.
        self.webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 1_280, height: 800),
            configuration: webConfiguration
        )
        super.init()
        dashboardBridge?.session = self
        if configuration.dashboard == nil, configuration.contentPreferences.imagesEnabled {
            webConfiguration.userContentController.add(WebKitFavicon(self), contentWorld: WebKitFavicon.world, name: "favicon")
        }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsLinkPreview = configuration.contentPreferences.linkPreviewsEnabled
        webView.isInspectable = configuration.enablesDeveloperTools
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] _, change in
            guard let title = change.newValue as? String else { return }
            Task { @MainActor in
                guard let self else { return }
                self.eventHandler?(.titleChanged(title, navigationID: self.activeNavigation?.id))
            }
        }
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, change in
            guard let progress = change.newValue else { return }
            Task { @MainActor in self?.eventHandler?(.progressChanged(progress)) }
        }
        eventHandler?(.stateChanged(.ready))
    }

    public func navigate(_ request: EngineNavigationRequest) async throws {
        guard !isClosed else { throw RenderingEngineError.sessionClosed }
        let destination = transportURL(for: request.url)
        if let dashboard = configuration.dashboard,
           dashboard.isTransportURL(webView.url),
           !dashboard.isTransportURL(destination) {
            permitsProgrammaticDashboardExit = true
        }
        var urlRequest = URLRequest(url: destination)
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        if let referrer = request.referrer {
            urlRequest.setValue(transportURL(for: referrer).absoluteString, forHTTPHeaderField: "Referer")
        }
        let context = EngineNavigation(request: request)
        requestedNavigation = context
        guard let navigation = webView.load(urlRequest) else {
            permitsProgrammaticDashboardExit = false
            throw RenderingEngineError.invalidResponse
        }
        navigationContexts[ObjectIdentifier(navigation)] = context
    }

    public func reload() async throws {
        guard !isClosed else { throw RenderingEngineError.sessionClosed }
        guard let url = webView.url else { throw RenderingEngineError.invalidResponse }
        let logicalURL = logicalURL(for: url)
        let context = EngineNavigation(
            url: logicalURL,
            transition: .reload,
            historyPolicy: Self.isRecordable(logicalURL) ? .record : .suppress
        )
        requestedNavigation = context
        guard let navigation = webView.reload() else { throw RenderingEngineError.invalidResponse }
        navigationContexts[ObjectIdentifier(navigation)] = context
    }

    public func stop() async { webView.stopLoading() }
    public func goBack() async throws {
        guard !isClosed else { throw RenderingEngineError.sessionClosed }
        guard webView.canGoBack, let target = webView.backForwardList.backItem else { return }
        let logicalURL = logicalURL(for: target.url)
        let context = EngineNavigation(
            url: logicalURL,
            transition: .historyNavigation,
            historyPolicy: Self.isRecordable(logicalURL) ? .record : .suppress
        )
        requestedNavigation = context
        guard let navigation = webView.goBack() else { throw RenderingEngineError.invalidResponse }
        navigationContexts[ObjectIdentifier(navigation)] = context
    }

    public func goForward() async throws {
        guard !isClosed else { throw RenderingEngineError.sessionClosed }
        guard webView.canGoForward, let target = webView.backForwardList.forwardItem else { return }
        let logicalURL = logicalURL(for: target.url)
        let context = EngineNavigation(
            url: logicalURL,
            transition: .historyNavigation,
            historyPolicy: Self.isRecordable(logicalURL) ? .record : .suppress
        )
        requestedNavigation = context
        guard let navigation = webView.goForward() else { throw RenderingEngineError.invalidResponse }
        navigationContexts[ObjectIdentifier(navigation)] = context
    }

    public func refreshLauncherStylesheet() async {
        guard isDashboardAPIEnabled, !isClosed, let dashboard = configuration.dashboard,
              let url = webView.url, dashboard.logicalURL(for: url) != nil else { return }
        _ = try? await webView.evaluateJavaScript("""
            (() => {
              const sheet = document.querySelector('link[rel="stylesheet"][href^="dashboard.css"]');
              if (sheet) sheet.href = 'dashboard.css?appearance=' + performance.now();
            })()
            """)
    }

    public func evaluateJavaScript(_ source: String) async throws -> JSONValue {
        guard !isClosed else { throw RenderingEngineError.sessionClosed }
        let value = try await webView.evaluateJavaScript(source)
        return Self.jsonValue(value)
    }

    public func snapshot() async throws -> EnginePageSnapshot {
        guard !isClosed else { throw RenderingEngineError.sessionClosed }
        let image = try await webView.takeSnapshot(configuration: nil)
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw RenderingEngineError.invalidResponse
        }
        return EnginePageSnapshot(
            data: png,
            mediaType: "image/png",
            pixelWidth: bitmap.pixelsWide,
            pixelHeight: bitmap.pixelsHigh
        )
    }

    public func isMediaCapturePermissionContextCurrent(_ request: EngineMediaPermissionRequest) -> Bool {
        guard !isClosed,
              request.sessionID == sessionID,
              request.tabID == configuration.tabID,
              request.profileID == configuration.profileID,
              request.engineID == engineID,
              request.isTopLevelSameOriginRequest,
              request.navigationGeneration == navigationGeneration,
              let currentURL = webView.url,
              configuration.dashboard?.isTransportURL(currentURL) != true,
              EngineWebOrigin(url: currentURL) == request.topLevelOrigin else { return false }
        return true
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        await cancelAllDownloads()
        permissionHandler?.mediaCapturePermissionContextDidChange(
            sessionID: sessionID,
            tabID: configuration.tabID,
            navigationGeneration: nil
        )
        titleObservation?.invalidate()
        progressObservation?.invalidate()
        titleObservation = nil
        progressObservation = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "favicon", contentWorld: WebKitFavicon.world)
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.stopLoading()
        webView.removeFromSuperview()
        navigationContexts.removeAll()
        requestedNavigation = nil
        pendingActionNavigation = nil
        activeNavigation = nil
        let handler = closeHandler
        closeHandler = nil
        await handler?()
        eventHandler?(.stateChanged(.closed))
        eventHandler = nil
    }

    private func transportURL(for url: URL) -> URL {
        configuration.dashboard?.transportURL(for: url) ?? url
    }

    private func logicalURL(for url: URL) -> URL {
        guard let dashboard = configuration.dashboard else { return url }
        if let logical = dashboard.logicalURL(for: url) { return logical }
        // Never publish a volatile dashboard port/capability if dashboard code navigates to a
        // different path on the same broker origin. The broker returns a closed 404 response;
        // Core keeps the safe logical dashboard identity.
        return dashboard.isTransportOrigin(url) ? dashboard.logicalBaseURL : url
    }

    private func cancelAllDownloads() async {
        let pending = Array(pendingDownloads.values)
        pendingDownloads.removeAll()
        for download in pending { _ = await cancel(download) }

        let downloads = Array(activeDownloads.values)
        activeDownloads.removeAll()
        for value in downloads {
            value.progressObservation?.invalidate()
            let resumeData = await cancel(value.download)
            await downloadHandler?.downloadDidCancel(
                value.request,
                leaseToken: value.lease.leaseToken,
                resumeData: resumeData
            )
        }
    }

    private func cancel(_ download: WKDownload) async -> Data? {
        await withCheckedContinuation { continuation in
            download.cancel { resumeData in continuation.resume(returning: resumeData) }
        }
    }

    public func surfaceDidAttach() {
        webView.layoutSubtreeIfNeeded()
        webView.needsDisplay = true
        // A detached WKWebView can complete a navigation while its layer tree is dormant. Taking
        // a snapshot activates that tree without issuing another request, preserving the
        // two-phase switch's already-loaded target page.
        Task { @MainActor [weak self] in
            guard let self, !self.isClosed else { return }
            _ = try? await self.webView.takeSnapshot(configuration: nil)
            self.webView.needsDisplay = true
            self.webView.displayIfNeeded()
        }
    }

    private static func jsonValue(_ value: Any?) -> JSONValue {
        switch value {
        case nil, is NSNull: .null
        case let bool as Bool: .bool(bool)
        case let number as NSNumber: .number(number.doubleValue)
        case let string as String: .string(string)
        case let array as [Any]: .array(array.map(jsonValue))
        case let object as [String: Any]: .object(object.mapValues(jsonValue))
        default: .string(String(describing: value!))
        }
    }

    private static func expectedSHA256(from response: URLResponse) -> String? {
        guard let response = response as? HTTPURLResponse else { return nil }
        if let checksum = response.value(forHTTPHeaderField: "X-Checksum-SHA256")?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           checksum.utf8.count == 64,
           checksum.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) {
            return checksum
        }
        guard let digest = response.value(forHTTPHeaderField: "Digest") else { return nil }
        for component in digest.split(separator: ",") {
            let fields = component.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard fields.count == 2, fields[0].lowercased() == "sha-256",
                  let bytes = Data(base64Encoded: fields[1]), bytes.count == 32 else { continue }
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return nil
    }

    private static func dashboardBootstrap(for configuration: EngineDashboardConfiguration) -> String {
        let origin = javaScriptLiteral(configuration.transportOrigin)
        let path = javaScriptLiteral(configuration.transportBaseURL.path)
        return #"""
    (() => {
      const dashboardPath = \#(path);
      const dashboardRoot = dashboardPath.endsWith('/') ? dashboardPath.slice(0, -1) : dashboardPath;
      if (location.origin !== \#(origin)
          || (location.pathname !== dashboardRoot && !location.pathname.startsWith(dashboardPath))) return;
      const handler = window.webkit?.messageHandlers?.gargantua;
      if (!handler) return;
      let inFlight = 0;
      const api = Object.freeze({
        call(method, arguments = {}) {
          if (typeof method !== 'string' || method.length > 128) {
            return Promise.reject(new Error('Invalid Gargantua API method'));
          }
          if (inFlight >= 16) return Promise.reject(new Error('Too many Gargantua API calls'));
          inFlight += 1;
          return new Promise((resolve, reject) => {
            let settled = false;
            let timeout;
            const finish = () => {
              if (settled) return false;
              settled = true;
              clearTimeout(timeout);
              inFlight -= 1;
              return true;
            };
            timeout = setTimeout(() => {
              if (finish()) reject(new Error('Gargantua API call timed out'));
            }, 30000);
            Promise.resolve(handler.postMessage({ id: crypto.randomUUID(), method, arguments }))
              .then(value => { if (finish()) resolve(value); },
                    error => { if (finish()) reject(error); });
          });
        }
      });
      Object.defineProperty(window, 'gargantua', { value: api, configurable: false, writable: false });
    })();
    """#
    }

    private static func javaScriptLiteral(_ value: String) -> String {
        let data = try! JSONEncoder().encode(value)
        return String(decoding: data, as: UTF8.self)
    }
}

extension WebKitEngineSession: WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        if navigationAction.targetFrame == nil {
            if configuration.dashboard?.isTransportURL(webView.url) == true {
                decisionHandler(.cancel)
                return
            }
            if let url = navigationAction.request.url {
                let logicalURL = logicalURL(for: url)
                if Self.isRecordable(logicalURL) {
                    eventHandler?(.popupRequested(logicalURL))
                }
            }
            decisionHandler(.cancel)
            return
        }
        if navigationAction.targetFrame?.isMainFrame != false,
           let url = navigationAction.request.url {
            if let dashboard = configuration.dashboard,
               dashboard.isTransportURL(webView.url),
               !dashboard.isTransportURL(url),
               !permitsProgrammaticDashboardExit {
                decisionHandler(.cancel)
                return
            }
            let logicalURL = logicalURL(for: url)
            var context: EngineNavigation
            if let requestedNavigation, requestedNavigation.url == logicalURL {
                context = requestedNavigation
            } else {
                context = EngineNavigation(
                    url: logicalURL,
                    transition: Self.transition(for: navigationAction.navigationType),
                    historyPolicy: Self.isRecordable(logicalURL) ? .record : .suppress,
                    replaySafety: Self.replaySafety(
                        method: navigationAction.request.httpMethod,
                        hasBody: navigationAction.request.httpBody != nil || navigationAction.request.httpBodyStream != nil
                    )
                )
            }
            if Self.isFragmentNavigation(
                from: webView.url.map(logicalURL(for:)),
                to: logicalURL
            ) {
                context.isSameDocument = true
                context.replaySafety = activeNavigation?.replaySafety ?? context.replaySafety
                activeNavigation = context
                requestedNavigation = nil
                pendingActionNavigation = nil
                Task { @MainActor [weak self, weak webView] in
                    await Task.yield()
                    guard let self else { return }
                    self.eventHandler?(.navigationStarted(context))
                    self.eventHandler?(.navigationCommitted(context))
                    self.eventHandler?(.navigationFinished(context, title: webView?.title))
                }
            } else {
                pendingActionNavigation = context
            }
        }
        decisionHandler(.allow)
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        let disposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        decisionHandler(!navigationResponse.canShowMIMEType || disposition.contains("attachment") ? .download : .allow)
    }

    public func webView(
        _ webView: WKWebView,
        navigationAction: WKNavigationAction,
        didBecome download: WKDownload
    ) {
        download.delegate = self
    }

    public func webView(
        _ webView: WKWebView,
        navigationResponse: WKNavigationResponse,
        didBecome download: WKDownload
    ) {
        download.delegate = self
    }

    public func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        let kinds: Set<EngineMediaCaptureKind> = switch type {
        case .camera: [.camera]
        case .microphone: [.microphone]
        case .cameraAndMicrophone: [.camera, .microphone]
        @unknown default: []
        }
        let delegateOrigin = EngineWebOrigin(
            scheme: origin.protocol,
            host: origin.host,
            port: origin.port == 0 ? nil : origin.port
        )
        guard !isClosed, !kinds.isEmpty, let document = webView.url, let delegateOrigin,
              configuration.dashboard?.isTransportURL(document) != true,
              let topLevelOrigin = EngineWebOrigin(url: document), delegateOrigin == topLevelOrigin,
              WebKitCapturePolicy.permitsCapture(origin: origin, frame: frame, document: document),
              let handler = permissionHandler else {
            decisionHandler(.deny)
            return
        }
        let requestGeneration = navigationGeneration
        let request = EngineMediaPermissionRequest(
            sessionID: sessionID,
            tabID: configuration.tabID,
            profileID: configuration.profileID,
            engineID: engineID,
            topLevelOrigin: topLevelOrigin,
            requestingOrigin: delegateOrigin,
            isMainFrame: frame.isMainFrame,
            navigationGeneration: requestGeneration,
            userGesture: nil,
            kinds: kinds
        )
        Task { @MainActor [weak self] in
            let decision = await handler.decideMediaCapturePermission(for: request)
            guard let self, self.isMediaCapturePermissionContextCurrent(request) else {
                decisionHandler(.deny)
                return
            }
            decisionHandler(decision == .grant ? .grant : .deny)
        }
    }

    public func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping @MainActor (URL?) -> Void
    ) {
        let key = ObjectIdentifier(download)
        guard let sourceURL = download.originalRequest?.url ?? response.url,
              let handler = downloadHandler else {
            completionHandler(nil)
            return
        }
        let request = EngineDownloadRequest(
            sessionID: sessionID,
            engineID: engineID,
            tabID: configuration.tabID,
            profileID: configuration.profileID,
            sourceURL: logicalURL(for: sourceURL),
            suggestedFilename: suggestedFilename,
            expectedByteCount: response.expectedContentLength >= 0 ? response.expectedContentLength : nil,
            expectedSHA256: Self.expectedSHA256(from: response),
            mimeType: response.mimeType
        )
        pendingDownloads[key] = download
        Task { @MainActor [weak self] in
            guard let self else { completionHandler(nil); return }
            let lease = await handler.lease(for: request)
            guard self.pendingDownloads.removeValue(forKey: key) != nil,
                  !self.isClosed,
                  let lease else {
                if let lease {
                    let resumeData = await self.cancel(download)
                    await handler.downloadDidCancel(
                        request,
                        leaseToken: lease.leaseToken,
                        resumeData: resumeData
                    )
                }
                completionHandler(nil)
                return
            }
            let observation = download.progress.observe(\.completedUnitCount, options: [.new]) {
                [weak self] progress, change in
                guard let receivedBytes = change.newValue else { return }
                Task { @MainActor in
                    guard let self, let current = self.activeDownloads[key] else { return }
                    let total = progress.totalUnitCount > 0 && progress.totalUnitCount >= receivedBytes
                        ? progress.totalUnitCount
                        : nil
                    await self.downloadHandler?.download(
                        current.request,
                        leaseToken: current.lease.leaseToken,
                        didProgressTo: receivedBytes,
                        totalBytes: total
                    )
                }
            }
            self.activeDownloads[key] = ActiveDownload(
                download: download,
                request: request,
                lease: lease,
                progressObservation: observation
            )
            completionHandler(lease.stagingURL)
        }
    }

    public func downloadDidFinish(_ download: WKDownload) {
        guard let value = activeDownloads.removeValue(forKey: ObjectIdentifier(download)),
              let handler = downloadHandler else { return }
        value.progressObservation?.invalidate()
        Task { @MainActor in
            await handler.downloadDidFinish(
                value.request,
                leaseToken: value.lease.leaseToken
            )
        }
    }

    public func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        guard let value = activeDownloads.removeValue(forKey: ObjectIdentifier(download)),
              let handler = downloadHandler else { return }
        value.progressObservation?.invalidate()
        Task { @MainActor in
            await handler.download(
                value.request,
                leaseToken: value.lease.leaseToken,
                didFail: error.localizedDescription,
                resumeData: resumeData
            )
        }
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navigationGeneration &+= 1
        permissionHandler?.mediaCapturePermissionContextDidChange(
            sessionID: sessionID,
            tabID: configuration.tabID,
            navigationGeneration: navigationGeneration
        )
        guard let navigation else { return }
        let key = ObjectIdentifier(navigation)
        let context = navigationContexts[key] ?? pendingActionNavigation
            ?? webView.url.map {
                let logicalURL = logicalURL(for: $0)
                return EngineNavigation(
                    url: logicalURL,
                    historyPolicy: Self.isRecordable(logicalURL) ? .record : .suppress
                )
            }
        guard var context else { return }
        if let url = webView.url { context.url = logicalURL(for: url) }
        navigationContexts[key] = context
        activeNavigation = context
        requestedNavigation = nil
        pendingActionNavigation = nil
        eventHandler?(.navigationStarted(context))
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if configuration.dashboard?.isTransportURL(webView.url) != true {
            permitsProgrammaticDashboardExit = false
        }
        guard let navigation else { return }
        let key = ObjectIdentifier(navigation)
        guard var context = navigationContexts[key] ?? activeNavigation else { return }
        if let url = webView.url { context.url = logicalURL(for: url) }
        navigationContexts[key] = context
        activeNavigation = context
        faviconBase64 = nil
        eventHandler?(.navigationCommitted(context))
        if configuration.dashboard == nil, configuration.contentPreferences.imagesEnabled,
           ["http", "https"].contains(context.url.scheme?.lowercased()) {
            webView.callAsyncJavaScript(WebKitFavicon.script, arguments: ["generation": String(navigationGeneration)],
                                        in: nil, in: WebKitFavicon.world, completionHandler: nil)
        }
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let navigation else { return }
        let key = ObjectIdentifier(navigation)
        guard var context = navigationContexts.removeValue(forKey: key) ?? activeNavigation else { return }
        if let url = webView.url { context.url = logicalURL(for: url) }
        activeNavigation = context
        eventHandler?(.navigationFinished(context, title: webView.title))
    }

    public func webView(
        _ webView: WKWebView,
        didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!
    ) {
        guard let navigation, let redirectedTransportURL = webView.url else { return }
        let redirectedURL = logicalURL(for: redirectedTransportURL)
        let key = ObjectIdentifier(navigation)
        guard var context = navigationContexts[key] ?? activeNavigation else { return }
        let source = context.url
        if source != redirectedURL { context.redirectChain.append(source) }
        context.url = redirectedURL
        context.transition = .redirect
        navigationContexts[key] = context
        activeNavigation = context
        eventHandler?(.navigationRedirected(context, from: source))
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        failNavigation(navigation, webView: webView, error: error)
    }

    public func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: any Error
    ) {
        failNavigation(navigation, webView: webView, error: error)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        faviconBase64 = nil
        navigationGeneration &+= 1
        permissionHandler?.mediaCapturePermissionContextDidChange(
            sessionID: sessionID,
            tabID: configuration.tabID,
            navigationGeneration: navigationGeneration
        )
        Task { @MainActor [weak self] in await self?.cancelAllDownloads() }
        eventHandler?(.processTerminated(reason: "WebKit web content process terminated"))
    }

    private func failNavigation(_ navigation: WKNavigation?, webView: WKWebView, error: any Error) {
        permitsProgrammaticDashboardExit = false
        let context: EngineNavigation?
        if let navigation {
            context = navigationContexts.removeValue(forKey: ObjectIdentifier(navigation)) ?? activeNavigation
        } else {
            context = activeNavigation
        }
        var updated = context
        if let url = webView.url { updated?.url = logicalURL(for: url) }
        faviconBase64 = nil
        eventHandler?(.navigationFailed(updated, message: error.localizedDescription))
    }

    static func transition(for type: WKNavigationType) -> HistoryTransition {
        switch type {
        case .linkActivated: .link
        case .formSubmitted, .formResubmitted: .formSubmit
        case .backForward: .historyNavigation
        case .reload: .reload
        case .other: .link
        @unknown default: .link
        }
    }

    static func isFragmentNavigation(from source: URL?, to target: URL) -> Bool {
        guard let source, source != target else { return false }
        var lhs = URLComponents(url: source, resolvingAgainstBaseURL: false)
        var rhs = URLComponents(url: target, resolvingAgainstBaseURL: false)
        lhs?.fragment = nil
        rhs?.fragment = nil
        return lhs == rhs
    }

    private static func isRecordable(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }

    static func replaySafety(method: String?, hasBody: Bool) -> NavigationReplaySafety {
        guard let method else { return .requiresUserConfirmation }
        switch method.uppercased() {
        case "GET" where !hasBody, "HEAD" where !hasBody: return .safeGET
        case "POST", "PUT", "PATCH", "DELETE": return .prohibited
        default: return .requiresUserConfirmation
        }
    }
}

@MainActor
private final class WebKitDashboardBridge: NSObject, WKScriptMessageHandlerWithReply {
    let configuration: EngineDashboardConfiguration
    weak var session: WebKitEngineSession?
    private var inFlightCallCount = 0

    init(configuration: EngineDashboardConfiguration) { self.configuration = configuration }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        guard message.frameInfo.isMainFrame,
              configuration.isTransportURL(message.frameInfo.request.url),
              let session,
              session.isDashboardAPIEnabled,
              let object = message.body as? [String: Any],
              let id = object["id"] as? String,
              let method = object["method"] as? String,
              !id.isEmpty,
              id.utf8.count <= 128,
              !method.isEmpty,
              method.utf8.count <= 128,
              inFlightCallCount < 16,
              Self.isStructurallyBounded(object),
              let encoded = try? JSONSerialization.data(withJSONObject: object),
              encoded.count <= 64 * 1_024 else {
            replyHandler(nil, "Malformed or untrusted dashboard request")
            return
        }
        let call = DashboardAPICall(
            id: id,
            method: method,
            arguments: Self.jsonValue(object["arguments"])
        )
        guard let handler = session.dashboardAPIHandler else {
            replyHandler(nil, "Dashboard API is unavailable")
            return
        }
        let context = DashboardAPICallContext(
            tabID: session.configuration.tabID,
            sessionID: session.sessionID,
            profileID: session.configuration.profileID,
            dashboardID: configuration.dashboardID,
            assetRevision: configuration.assetRevision
        )
        inFlightCallCount += 1
        Task { @MainActor in
            defer { self.inFlightCallCount = max(0, self.inFlightCallCount - 1) }
            do {
                replyHandler(Self.foundationValue(try await handler.handleDashboardCall(call, context: context)), nil)
            } catch {
                replyHandler(nil, error.localizedDescription)
            }
        }
    }

    private static func isStructurallyBounded(_ value: Any) -> Bool {
        var pending: [(Any, Int)] = [(value, 0)]
        var nodeCount = 0
        while let (candidate, depth) = pending.popLast() {
            nodeCount += 1
            guard nodeCount <= 4_096, depth <= 32 else { return false }
            if let array = candidate as? [Any] {
                pending.append(contentsOf: array.map { ($0, depth + 1) })
            } else if let object = candidate as? [String: Any] {
                pending.append(contentsOf: object.values.map { ($0, depth + 1) })
            }
        }
        return true
    }

    private static func jsonValue(_ value: Any?) -> JSONValue {
        switch value {
        case nil, is NSNull: .null
        case let value as Bool: .bool(value)
        case let value as NSNumber: .number(value.doubleValue)
        case let value as String: .string(value)
        case let value as [Any]: .array(value.map(jsonValue))
        case let value as [String: Any]: .object(value.mapValues(jsonValue))
        default: .null
        }
    }

    private static func foundationValue(_ value: JSONValue) -> Any {
        switch value {
        case .null: NSNull()
        case let .bool(value): value
        case let .number(value): value
        case let .string(value): value
        case let .array(value): value.map(foundationValue)
        case let .object(value): value.mapValues(foundationValue)
        }
    }
}

/// Resolve relative icon URLs in the document's own network context. The website
/// cannot access the handler or replace the image/canvas APIs in this world.
@MainActor
private final class WebKitFavicon: NSObject, WKScriptMessageHandler {
    static let world = WKContentWorld.world(name: "Gargantua.Favicon")
    weak var session: WebKitEngineSession?

    init(_ session: WebKitEngineSession) { self.session = session }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let session, message.frameInfo.isMainFrame, message.webView === session.nativeView,
              let data = message.body as? [String: String], data["generation"] == String(session.navigationGeneration),
              let png = data["png"], png.utf8.count <= 44_000, png.isEmpty || png.hasPrefix("iVBORw0KGgo") else { return }
        session.faviconBase64 = png.isEmpty ? nil : png
    }

    static let script = #"""
    if (!['http:', 'https:'].includes(location.protocol)) return;
    globalThis.stopIcons?.();
    let observer, timer, current, serial = 0;
    async function update() {
      const icons = Array.from(document.querySelectorAll('link[rel~="icon" i][href]'))
        .filter(link => !link.media || matchMedia(link.media).matches)
        .map(link => link.href)
        .filter(url => url.length <= 131072 && /^(?:https?:|data:image\/)/i.test(url))
        .slice(0, 4);
      icons.push(new URL('/favicon.ico', location.origin).href);
      const key = JSON.stringify(icons);
      if (key === current) return;
      current = key;
      const request = ++serial;
      let png = '';
      for (const url of new Set(icons)) {
        if (request !== serial) return;
        try {
          const image = new Image();
          image.crossOrigin = 'anonymous';
          image.referrerPolicy = 'no-referrer';
          image.src = url;
          await image.decode();
          if (request !== serial) return;
          const canvas = document.createElement('canvas');
          canvas.width = canvas.height = 32;
          const scale = 32 / Math.max(image.naturalWidth, image.naturalHeight);
          const w = image.naturalWidth * scale, h = image.naturalHeight * scale;
          canvas.getContext('2d').drawImage(image, (32-w)/2, (32-h)/2, w, h);
          png = canvas.toDataURL('image/png').split(',')[1];
          if (png) break;
        } catch { /* Try the next declared icon or the site's default. */ }
      }
      if (request === serial) webkit.messageHandlers.favicon.postMessage({generation, png});
    }
    function start() {
      update();
      if (!document.head) return;
      observer = new MutationObserver(() => {
        clearTimeout(timer);
        timer = setTimeout(update, 100);
      });
      observer.observe(document.head, {childList:true, subtree:true, attributeFilter:['href','rel','media']});
    }
    globalThis.stopIcons = () => {
      ++serial;
      observer?.disconnect();
      clearTimeout(timer);
      document.removeEventListener('DOMContentLoaded', start);
    };
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start, {once:true});
    else start();
    """#
}
