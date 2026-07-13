import AppKit
import Darwin
import Foundation
import GargantuaCore

private let gargantuaCEFBridgeABIVersion: UInt32 = 3

enum CEFArtifactManifest {
    private static let requiredRuntimeChecks: Set<String> = [
        "apiResolved",
        "extensionLoaded",
        "contentScriptExecuted",
        "profileIsolation",
        "disable",
        "disableAll",
    ]

    static var currentArchitecture: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "unsupported"
        #endif
    }

    static func supportsProfileExtensionLoading(
        data: Data,
        architecture: String = currentArchitecture
    ) -> Bool {
        guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              value["distribution"] as? String == "gargantua-custom",
              let privateAPIs = value["privateAPIs"] as? [String],
              privateAPIs.contains("profile-unpacked-extension-v1"),
              let platforms = value["platforms"] as? [String: Any],
              let platform = platforms[architecture] as? [String: Any],
              let receipt = platform["conformance"] as? [String: Any],
              receipt["schemaVersion"] as? Int == 1,
              receipt["architecture"] as? String == architecture,
              let privateAPI = receipt["privateAPI"] as? [String: Any],
              privateAPI["name"] as? String == "profile-unpacked-extension-v1",
              privateAPI["version"] as? Int == 1,
              let checks = receipt["checks"] as? [String: Any],
              Set(checks.keys) == requiredRuntimeChecks
        else { return false }
        return checks.values.allSatisfy { ($0 as? Bool) == true }
    }
}

private struct CEFHostConfiguration {
    var size: UInt32
    var abiVersion: UInt32
    var frameworkPath: UnsafePointer<CChar>?
    var subprocessPath: UnsafePointer<CChar>?
    var rootCachePath: UnsafePointer<CChar>?
    var locale: UnsafePointer<CChar>?
    var logFile: UnsafePointer<CChar>?
}

private struct CEFSessionConfiguration {
    var size: UInt32
    var sessionID: UnsafePointer<CChar>?
    var profileID: UnsafePointer<CChar>?
    var cachePath: UnsafePointer<CChar>?
    var proxyURL: UnsafePointer<CChar>?
    var proxyCredential: UnsafePointer<CChar>?
    var dashboardTransportPrefix: UnsafePointer<CChar>?
    var ephemeral: UInt8
    var enablesDeveloperTools: UInt8
    var javaScriptEnabled: UInt8
    var imagesEnabled: UInt8
    var localStorageEnabled: UInt8
    var extensionsEnabled: UInt8
}

private typealias CEFEventCallback = @convention(c) (
    UnsafePointer<CChar>?, UnsafePointer<UInt8>?, UInt64, UnsafeMutableRawPointer?
) -> Void
private typealias CEFABIVersionFunction = @convention(c) () -> UInt32
private typealias CEFChromiumVersionFunction = @convention(c) () -> UnsafePointer<CChar>?
private typealias CEFCreateHostFunction = @convention(c) (
    UnsafeRawPointer?,
    CEFEventCallback?,
    UnsafeMutableRawPointer?,
    UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> Int32
private typealias CEFCreateSessionFunction = @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafeRawPointer?,
    UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> Int32
private typealias CEFNativeViewFunction = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
private typealias CEFSendJSONFunction = @convention(c) (
    UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, UInt64
) -> Int32
private typealias CEFCloseSessionFunction = @convention(c) (UnsafeMutableRawPointer?) -> Void
private typealias CEFShutdownHostFunction = @convention(c) (UnsafeMutableRawPointer?) -> Void

private final class CEFBridgeLibrary {
    let bridgeURL: URL
    let chromiumVersion: String
    let supportsChromiumExtensionLoading: Bool
    let createHost: CEFCreateHostFunction
    let createSession: CEFCreateSessionFunction
    let nativeView: CEFNativeViewFunction
    let sendJSON: CEFSendJSONFunction
    let closeSession: CEFCloseSessionFunction
    let shutdownHost: CEFShutdownHostFunction

    private let handle: UnsafeMutableRawPointer

    init?() {
        guard let bridgeURL = Self.locateBridge(),
              let handle = dlopen(bridgeURL.path, RTLD_NOW | RTLD_LOCAL) else { return nil }
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            guard let value = dlsym(handle, name) else { return nil }
            return unsafeBitCast(value, to: type)
        }
        guard let abiVersion = symbol("gargantua_cef_abi_version", as: CEFABIVersionFunction.self),
              abiVersion() == gargantuaCEFBridgeABIVersion,
              let version = symbol("gargantua_cef_chromium_version", as: CEFChromiumVersionFunction.self),
              let createHost = symbol("gargantua_cef_create_host", as: CEFCreateHostFunction.self),
              let createSession = symbol("gargantua_cef_create_session", as: CEFCreateSessionFunction.self),
              let nativeView = symbol("gargantua_cef_native_view", as: CEFNativeViewFunction.self),
              let sendJSON = symbol("gargantua_cef_send_json", as: CEFSendJSONFunction.self),
              let closeSession = symbol("gargantua_cef_close_session", as: CEFCloseSessionFunction.self),
              let shutdownHost = symbol("gargantua_cef_shutdown_host", as: CEFShutdownHostFunction.self)
        else {
            dlclose(handle)
            return nil
        }
        self.bridgeURL = bridgeURL
        self.handle = handle
        chromiumVersion = version().map(String.init(cString:)) ?? "unknown"
        supportsChromiumExtensionLoading = Self.hasCustomExtensionAPI(bridgeURL: bridgeURL)
        self.createHost = createHost
        self.createSession = createSession
        self.nativeView = nativeView
        self.sendJSON = sendJSON
        self.closeSession = closeSession
        self.shutdownHost = shutdownHost
    }

    deinit { dlclose(handle) }

    var frameworkURL: URL {
        bridgeURL.deletingLastPathComponent()
            .appendingPathComponent("Chromium Embedded Framework.framework", isDirectory: true)
    }

    var subprocessURL: URL {
        bridgeURL.deletingLastPathComponent()
            .appendingPathComponent("Gargantua Helper.app", isDirectory: true)
            .appendingPathComponent("Contents/MacOS/Gargantua Helper")
    }

    private static func locateBridge() -> URL? {
        let fileManager = FileManager.default
        if let override = ProcessInfo.processInfo.environment["GARGANTUA_CEF_BRIDGE_PATH"] {
            let value = URL(fileURLWithPath: override)
            if fileManager.isExecutableFile(atPath: value.path) { return value }
        }
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Frameworks/libGargantuaCEFBridge.dylib")
        guard fileManager.fileExists(atPath: bundled.path) else { return nil }
        return bundled
    }

    private static func hasCustomExtensionAPI(bridgeURL: URL) -> Bool {
        let manifestURL: URL
        if let override = ProcessInfo.processInfo.environment["GARGANTUA_CEF_MANIFEST_PATH"] {
            manifestURL = URL(fileURLWithPath: override)
        } else {
            manifestURL = bridgeURL.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("SharedSupport/CEF/cef.version.json")
        }
        guard let data = try? Data(contentsOf: manifestURL),
              CEFArtifactManifest.supportsProfileExtensionLoading(data: data)
        else { return false }
        return true
    }
}

private final class CEFEventSink: @unchecked Sendable {
    weak var host: CEFBridgeHost?
}

private final class WeakCEFSession {
    weak var value: ChromiumEngineSession?
    init(_ value: ChromiumEngineSession) { self.value = value }
}

@MainActor
private final class CEFBridgeHost {
    let library: CEFBridgeLibrary
    let rootCacheURL: URL
    private(set) var pointer: UnsafeMutableRawPointer?
    private let sink = CEFEventSink()
    private var sessions: [String: WeakCEFSession] = [:]
    private var isShutdown = false

    private static let eventCallback: CEFEventCallback = { sessionID, bytes, length, context in
        guard let sessionID, let bytes, let context, length <= 16 * 1024 * 1024 else { return }
        let sink = Unmanaged<CEFEventSink>.fromOpaque(context).takeUnretainedValue()
        let identifier = String(cString: sessionID)
        let data = Data(bytes: bytes, count: Int(length))
        Task { @MainActor in sink.host?.receive(identifier: identifier, data: data) }
    }

    init(library: CEFBridgeLibrary, rootCacheURL: URL) throws {
        self.library = library
        self.rootCacheURL = rootCacheURL.standardizedFileURL
        sink.host = self
        try FileManager.default.createDirectory(at: self.rootCacheURL, withIntermediateDirectories: true)
        let logURL = self.rootCacheURL.appendingPathComponent("cef.log")
        let sinkPointer = Unmanaged.passUnretained(sink).toOpaque()
        var created: UnsafeMutableRawPointer?
        let status = library.frameworkURL.path.withCString { frameworkPath in
            library.subprocessURL.path.withCString { subprocessPath in
                self.rootCacheURL.path.withCString { rootCachePath in
                    "ja".withCString { locale in
                        logURL.path.withCString { logFile in
                            var configuration = CEFHostConfiguration(
                                size: UInt32(MemoryLayout<CEFHostConfiguration>.stride),
                                abiVersion: gargantuaCEFBridgeABIVersion,
                                frameworkPath: frameworkPath,
                                subprocessPath: subprocessPath,
                                rootCachePath: rootCachePath,
                                locale: locale,
                                logFile: logFile
                            )
                            return withUnsafePointer(to: &configuration) { configurationPointer in
                                library.createHost(
                                    UnsafeRawPointer(configurationPointer),
                                    Self.eventCallback,
                                    sinkPointer,
                                    &created
                                )
                            }
                        }
                    }
                }
            }
        }
        guard status == 0, let created else {
            throw RenderingEngineError.launchFailed("Chromeの初期化に失敗しました (status \(status))")
        }
        pointer = created
    }

    func makeSession(configuration: EngineSessionConfiguration) throws -> ChromiumEngineSession {
        guard !isShutdown, let pointer else { throw RenderingEngineError.sessionClosed }
        let sessionIdentifier = UUID().uuidString.lowercased()
        let isPrivate = configuration.isEphemeral || configuration.dashboard != nil
        // CEF requires every persistent request-context cache path to be the root cache itself
        // or one of its immediate children. `storageRoot` is the profile's immediate child under
        // the shared Profiles root and is removed atomically with the rest of that profile.
        let cacheURL = configuration.storageRoot
        if !isPrivate {
            try FileManager.default.createDirectory(at: cacheURL, withIntermediateDirectories: true)
        }
        let cachePath = isPrivate ? "" : cacheURL.path
        let proxyURL = configuration.proxy.map { "http://\($0.host):\($0.port)" } ?? ""
        let proxyCredential = configuration.proxy?.bearerToken ?? ""
        let dashboardPrefix = configuration.dashboard?.transportBaseURL.absoluteString ?? ""
        var created: UnsafeMutableRawPointer?
        let status = sessionIdentifier.withCString { sessionID in
            configuration.profileID.description.withCString { profileID in
                cachePath.withCString { cachePath in
                    proxyURL.withCString { proxyURL in
                        proxyCredential.withCString { proxyCredential in
                            dashboardPrefix.withCString { dashboardPrefix in
                                var bridgeConfiguration = CEFSessionConfiguration(
                                    size: UInt32(MemoryLayout<CEFSessionConfiguration>.stride),
                                    sessionID: sessionID,
                                    profileID: profileID,
                                    cachePath: cachePath,
                                    proxyURL: proxyURL,
                                    proxyCredential: proxyCredential,
                                    dashboardTransportPrefix: dashboardPrefix,
                                    ephemeral: isPrivate ? 1 : 0,
                                    enablesDeveloperTools: configuration.enablesDeveloperTools ? 1 : 0,
                                    javaScriptEnabled: configuration.contentPreferences.javaScriptEnabled ? 1 : 0,
                                    imagesEnabled: configuration.contentPreferences.imagesEnabled ? 1 : 0,
                                    localStorageEnabled: configuration.contentPreferences.localStorageEnabled ? 1 : 0,
                                    extensionsEnabled: configuration.contentPreferences.extensionsEnabled ? 1 : 0
                                )
                                return withUnsafePointer(to: &bridgeConfiguration) { configurationPointer in
                                    library.createSession(
                                        pointer,
                                        UnsafeRawPointer(configurationPointer),
                                        &created
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        guard status == 0, let created,
              let viewPointer = library.nativeView(created) else {
            if let created { library.closeSession(created) }
            throw RenderingEngineError.launchFailed("Chromeのタブ作成に失敗しました (status \(status))")
        }
        let view = Unmanaged<NSView>.fromOpaque(viewPointer).takeUnretainedValue()
        let session = ChromiumEngineSession(
            identifier: sessionIdentifier,
            configuration: configuration,
            pointer: created,
            nativeView: view,
            host: self
        )
        sessions[sessionIdentifier] = WeakCEFSession(session)
        return session
    }

    func send(_ command: [String: Any], to pointer: UnsafeMutableRawPointer) throws {
        guard !isShutdown, JSONSerialization.isValidJSONObject(command) else {
            throw RenderingEngineError.sessionClosed
        }
        let data = try JSONSerialization.data(withJSONObject: command)
        let status = data.withUnsafeBytes { bytes in
            library.sendJSON(
                pointer,
                bytes.bindMemory(to: UInt8.self).baseAddress,
                UInt64(data.count)
            )
        }
        guard status == 0 else {
            throw RenderingEngineError.launchFailed("Chromeの操作に失敗しました (status \(status))")
        }
    }

    func closeSession(identifier: String, pointer: UnsafeMutableRawPointer) {
        sessions.removeValue(forKey: identifier)
        library.closeSession(pointer)
    }

    func shutdown() {
        guard !isShutdown else { return }
        isShutdown = true
        sessions.removeAll()
        if let pointer { library.shutdownHost(pointer) }
        pointer = nil
        sink.host = nil
    }

    private func receive(identifier: String, data: Data) {
        guard !isShutdown else { return }
        guard let session = sessions[identifier]?.value else {
            sessions.removeValue(forKey: identifier)
            return
        }
        session.receive(data)
    }
}

@MainActor
public final class ChromiumEngineAdapter: RenderingEngineAdapter, RenderingEngineAdapterLifecycle {
    private let library: CEFBridgeLibrary?
    private var host: CEFBridgeHost?
    private var isShuttingDown = false

    public let descriptor: EngineDescriptor
    public var isAvailable: Bool { library != nil && !isShuttingDown }
    public var unavailabilityReason: String? {
        isAvailable ? nil : "このGargantuaではChromeを利用できません。"
    }

    public init() {
        let library = CEFBridgeLibrary()
        self.library = library
        var capabilities: Set<EngineCapability> = [
            .developerTools, .pageAutomation, .screenshots, .processInspection,
            .nativeSurface, .javaScriptEvaluation, .proxyConfiguration,
            .persistentProfileStorage, .ephemeralProfileStorage,
            .dashboardRendering, .dashboardAPI,
        ]
        if library?.supportsChromiumExtensionLoading == true {
            capabilities.formUnion([.extensions, .chromiumExtensionLoading, .chromiumManifestV3])
        }
        descriptor = EngineDescriptor(
            id: .chromium,
            displayName: "Chrome",
            version: library.map { "Chrome \($0.chromiumVersion)" } ?? "Chrome unavailable",
            capabilities: capabilities,
            pluginIdentifier: "org.gargantua.engine.chromium.cef"
        )
    }

    public func makeSession(configuration: EngineSessionConfiguration) async throws -> any RenderingEngineSession {
        guard !isShuttingDown, let library else {
            throw RenderingEngineError.unavailable(unavailabilityReason ?? "Chromeを利用できません。")
        }
        let expectedRoot = configuration.storageRoot.deletingLastPathComponent().standardizedFileURL
        let host: CEFBridgeHost
        if let existing = self.host {
            guard existing.rootCacheURL == expectedRoot else {
                throw RenderingEngineError.launchFailed("Chromeのプロフィール保存領域が一致しません")
            }
            host = existing
        } else {
            host = try CEFBridgeHost(library: library, rootCacheURL: expectedRoot)
            self.host = host
        }
        return try host.makeSession(configuration: configuration)
    }

    public func shutdownAll() async {
        isShuttingDown = true
        host?.shutdown()
        host = nil
    }
}

private struct CEFBridgeEvent: Decodable {
    var type: String
    var requestId: String?
    var success: Bool?
    var value: JSONValue?
    var error: String?
    var url: String?
    var title: String?
    var message: String?
    var progress: Double?
    var isRedirect: Bool?
    var callId: String?
    var method: String?
    var arguments: JSONValue?
    var extensionId: String?
}

@MainActor
public final class ChromiumEngineSession: RenderingEngineSession, MacEngineSurfaceProviding,
    DashboardAPIEngineSession, EngineDeveloperToolsPresenting, ChromiumExtensionLoadingSession {
    public let sessionID = UUID()
    public let engineID: RenderingEngineID = .chromium
    public let configuration: EngineSessionConfiguration
    public var eventHandler: EngineEventHandler?
    public let nativeView: NSView?
    public weak var dashboardAPIHandler: (any DashboardAPIHandling)?
    public var isDashboardAPIEnabled = false

    private let identifier: String
    private let pointer: UnsafeMutableRawPointer
    private unowned let host: CEFBridgeHost
    private var isClosed = false
    private var pendingNavigation: EngineNavigation?
    private var activeNavigation: EngineNavigation?
    private var pendingEvaluations: [String: CheckedContinuation<JSONValue, any Error>] = [:]
    private var pendingExtensionStates: [String: CheckedContinuation<String, any Error>] = [:]
    private var pendingExtensionResets: [String: CheckedContinuation<Void, any Error>] = [:]

    fileprivate init(
        identifier: String,
        configuration: EngineSessionConfiguration,
        pointer: UnsafeMutableRawPointer,
        nativeView: NSView,
        host: CEFBridgeHost
    ) {
        self.identifier = identifier
        self.configuration = configuration
        self.pointer = pointer
        self.nativeView = nativeView
        self.host = host
    }

    public func navigate(_ request: EngineNavigationRequest) async throws {
        guard !isClosed else { throw RenderingEngineError.sessionClosed }
        let target = transportURL(for: request.url)
        var headers = request.headers
        if let referrer = request.referrer {
            headers["Referer"] = transportURL(for: referrer).absoluteString
        }
        var navigation = EngineNavigation(request: request)
        navigation.url = target
        pendingNavigation = navigation
        try host.send([
            "command": "navigate",
            "url": target.absoluteString,
            "headers": headers,
        ], to: pointer)
    }

    public func reload() async throws {
        guard !isClosed else { throw RenderingEngineError.sessionClosed }
        if let current = activeNavigation {
            pendingNavigation = EngineNavigation(
                url: current.url,
                transition: .reload,
                historyPolicy: current.historyPolicy
            )
        }
        try host.send(["command": "reload"], to: pointer)
    }

    public func stop() async { try? host.send(["command": "stop"], to: pointer) }

    public func goBack() async throws {
        guard !isClosed else { throw RenderingEngineError.sessionClosed }
        try host.send(["command": "back"], to: pointer)
    }

    public func goForward() async throws {
        guard !isClosed else { throw RenderingEngineError.sessionClosed }
        try host.send(["command": "forward"], to: pointer)
    }

    public func evaluateJavaScript(_ source: String) async throws -> JSONValue {
        guard !isClosed else { throw RenderingEngineError.sessionClosed }
        let requestID = UUID().uuidString.lowercased()
        return try await withCheckedThrowingContinuation { continuation in
            pendingEvaluations[requestID] = continuation
            do {
                try host.send([
                    "command": "evaluate",
                    "requestId": requestID,
                    "source": source,
                ], to: pointer)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(15))
                    self?.failEvaluation(
                        requestID,
                        with: RenderingEngineError.launchFailed("ChromeでJavaScriptの実行がタイムアウトしました")
                    )
                }
            } catch {
                pendingEvaluations.removeValue(forKey: requestID)?.resume(throwing: error)
            }
        }
    }

    public func snapshot() async throws -> EnginePageSnapshot {
        guard !isClosed, let nativeView else { throw RenderingEngineError.sessionClosed }
        nativeView.layoutSubtreeIfNeeded()
        guard nativeView.bounds.width > 0, nativeView.bounds.height > 0,
              let bitmap = nativeView.bitmapImageRepForCachingDisplay(in: nativeView.bounds) else {
            throw RenderingEngineError.invalidResponse
        }
        nativeView.cacheDisplay(in: nativeView.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw RenderingEngineError.invalidResponse
        }
        return EnginePageSnapshot(
            data: data,
            mediaType: "image/png",
            pixelWidth: bitmap.pixelsWide,
            pixelHeight: bitmap.pixelsHigh
        )
    }

    public func showDeveloperTools() throws {
        guard !isClosed else { throw RenderingEngineError.sessionClosed }
        try host.send(["command": "showDevTools"], to: pointer)
    }

    public func setUnpackedExtension(at packageRoot: URL, enabled: Bool) async throws -> String {
        guard !isClosed else { throw RenderingEngineError.sessionClosed }
        guard (!enabled || configuration.contentPreferences.extensionsEnabled),
              !configuration.isEphemeral,
              configuration.dashboard == nil,
              packageRoot.isFileURL else {
            throw RenderingEngineError.unsupportedCapability(.chromiumExtensionLoading)
        }
        let requestID = UUID().uuidString.lowercased()
        return try await withCheckedThrowingContinuation { continuation in
            pendingExtensionStates[requestID] = continuation
            do {
                try host.send([
                    "command": "setUnpackedExtensionEnabled",
                    "requestId": requestID,
                    "extensionRoot": packageRoot.standardizedFileURL.path,
                    "enabled": enabled,
                ], to: pointer)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(15))
                    self?.pendingExtensionStates.removeValue(forKey: requestID)?.resume(
                        throwing: RenderingEngineError.launchFailed("Chrome拡張機能の反映がタイムアウトしました")
                    )
                }
            } catch {
                pendingExtensionStates.removeValue(forKey: requestID)?.resume(throwing: error)
            }
        }
    }

    public func disableAllUnpackedExtensions() async throws {
        guard !isClosed else { throw RenderingEngineError.sessionClosed }
        guard !configuration.isEphemeral, configuration.dashboard == nil else {
            throw RenderingEngineError.unsupportedCapability(.chromiumExtensionLoading)
        }
        let requestID = UUID().uuidString.lowercased()
        try await withCheckedThrowingContinuation { continuation in
            pendingExtensionResets[requestID] = continuation
            do {
                try host.send([
                    "command": "disableAllUnpackedExtensions",
                    "requestId": requestID,
                ], to: pointer)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(15))
                    self?.pendingExtensionResets.removeValue(forKey: requestID)?.resume(
                        throwing: RenderingEngineError.launchFailed("Chrome拡張機能の初期化がタイムアウトしました")
                    )
                }
            } catch {
                pendingExtensionResets.removeValue(forKey: requestID)?.resume(throwing: error)
            }
        }
    }

    public func surfaceDidAttach() {
        nativeView?.layoutSubtreeIfNeeded()
        nativeView?.needsDisplay = true
        nativeView?.displayIfNeeded()
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        for continuation in pendingEvaluations.values {
            continuation.resume(throwing: RenderingEngineError.sessionClosed)
        }
        pendingEvaluations.removeAll()
        for continuation in pendingExtensionStates.values {
            continuation.resume(throwing: RenderingEngineError.sessionClosed)
        }
        pendingExtensionStates.removeAll()
        for continuation in pendingExtensionResets.values {
            continuation.resume(throwing: RenderingEngineError.sessionClosed)
        }
        pendingExtensionResets.removeAll()
        host.closeSession(identifier: identifier, pointer: pointer)
        eventHandler?(.stateChanged(.closed))
    }

    fileprivate func receive(_ data: Data) {
        guard !isClosed, let event = try? JSONDecoder().decode(CEFBridgeEvent.self, from: data) else { return }
        switch event.type {
        case "ready":
            eventHandler?(.stateChanged(.ready))
        case "navigationStarted":
            guard let url = event.url.flatMap(URL.init(string:)) else { return }
            if event.isRedirect == true, var navigation = activeNavigation ?? pendingNavigation {
                let source = navigation.url
                if source != url { navigation.redirectChain.append(source) }
                navigation.url = url
                navigation.transition = .redirect
                activeNavigation = navigation
                eventHandler?(.navigationRedirected(logicalNavigation(navigation), from: logicalURL(for: source)))
            } else {
                var navigation = pendingNavigation ?? EngineNavigation(url: url)
                navigation.url = url
                pendingNavigation = nil
                activeNavigation = navigation
                eventHandler?(.navigationStarted(logicalNavigation(navigation)))
            }
        case "navigationCommitted":
            guard var navigation = activeNavigation ?? pendingNavigation else { return }
            if let url = event.url.flatMap(URL.init(string:)) { navigation.url = url }
            activeNavigation = navigation
            eventHandler?(.navigationCommitted(logicalNavigation(navigation)))
        case "navigationFinished":
            guard var navigation = activeNavigation ?? pendingNavigation else { return }
            if let url = event.url.flatMap(URL.init(string:)) { navigation.url = url }
            activeNavigation = navigation
            pendingNavigation = nil
            eventHandler?(.navigationFinished(logicalNavigation(navigation), title: event.title))
        case "navigationFailed":
            var navigation = activeNavigation ?? pendingNavigation
            if let url = event.url.flatMap(URL.init(string:)) { navigation?.url = url }
            pendingNavigation = nil
            eventHandler?(.navigationFailed(navigation.map(logicalNavigation), message: event.message ?? "Chromeでページを開けませんでした"))
        case "titleChanged":
            if let title = event.title {
                eventHandler?(.titleChanged(title, navigationID: activeNavigation?.id))
            }
        case "progressChanged":
            if let progress = event.progress { eventHandler?(.progressChanged(progress)) }
        case "popupRequested":
            if let url = event.url.flatMap(URL.init(string:)) { eventHandler?(.popupRequested(url)) }
        case "processTerminated":
            eventHandler?(.processTerminated(reason: event.message ?? "Chromeのタブが終了しました"))
        case "response":
            guard let requestID = event.requestId,
                  let continuation = pendingEvaluations.removeValue(forKey: requestID) else { return }
            if event.success == true {
                continuation.resume(returning: event.value ?? .null)
            } else {
                continuation.resume(throwing: RenderingEngineError.launchFailed(event.error ?? "ChromeでJavaScriptを実行できませんでした"))
            }
        case "extensionStateResponse":
            guard let requestID = event.requestId,
                  let continuation = pendingExtensionStates.removeValue(forKey: requestID) else { return }
            if event.success == true, let extensionID = event.extensionId {
                continuation.resume(returning: extensionID)
            } else {
                continuation.resume(throwing: RenderingEngineError.launchFailed(
                    event.error ?? "Chrome拡張機能を反映できませんでした"
                ))
            }
        case "extensionResetResponse":
            guard let requestID = event.requestId,
                  let continuation = pendingExtensionResets.removeValue(forKey: requestID) else { return }
            if event.success == true {
                continuation.resume()
            } else {
                continuation.resume(throwing: RenderingEngineError.launchFailed(
                    event.error ?? "Chrome拡張機能を初期化できませんでした"
                ))
            }
        case "dashboardCall":
            receiveDashboardCall(event)
        default:
            break
        }
    }

    private func receiveDashboardCall(_ event: CEFBridgeEvent) {
        guard let callID = event.callId, let method = event.method else { return }
        let call = DashboardAPICall(id: callID, method: method, arguments: event.arguments ?? .object([:]))
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                guard self.isDashboardAPIEnabled,
                      let handler = self.dashboardAPIHandler,
                      let dashboard = self.configuration.dashboard else {
                    throw RenderingEngineError.sessionClosed
                }
                let context = DashboardAPICallContext(
                    tabID: self.configuration.tabID,
                    sessionID: self.sessionID,
                    profileID: self.configuration.profileID,
                    dashboardID: dashboard.dashboardID,
                    assetRevision: dashboard.assetRevision
                )
                let value = try await handler.handleDashboardCall(call, context: context)
                try self.sendDashboardResponse(callID: callID, value: value, error: nil)
            } catch {
                try? self.sendDashboardResponse(callID: callID, value: nil, error: error.localizedDescription)
            }
        }
    }

    private func sendDashboardResponse(callID: String, value: JSONValue?, error: String?) throws {
        var command: [String: Any] = [
            "command": "dashboardResponse",
            "callId": callID,
            "success": error == nil,
        ]
        if let value { command["value"] = Self.foundationValue(value) }
        if let error { command["error"] = error }
        try host.send(command, to: pointer)
    }

    private func failEvaluation(_ requestID: String, with error: any Error) {
        pendingEvaluations.removeValue(forKey: requestID)?.resume(throwing: error)
    }

    private func transportURL(for url: URL) -> URL {
        configuration.dashboard?.transportURL(for: url) ?? url
    }

    private func logicalURL(for url: URL) -> URL {
        guard let dashboard = configuration.dashboard else { return url }
        if let logical = dashboard.logicalURL(for: url) { return logical }
        return dashboard.isTransportOrigin(url) ? dashboard.logicalBaseURL : url
    }

    private func logicalNavigation(_ navigation: EngineNavigation) -> EngineNavigation {
        var value = navigation
        value.url = logicalURL(for: navigation.url)
        value.redirectChain = navigation.redirectChain.map(logicalURL(for:))
        return value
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
