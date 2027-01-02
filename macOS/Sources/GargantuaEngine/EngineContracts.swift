import Foundation
import GargantuaCore

public struct EngineProxyConfiguration: Codable, Sendable, Hashable {
    public var host: String
    public var port: UInt16
    /// A random per-profile credential understood only by the local Network Service.
    public var bearerToken: String

    public init(host: String = "127.0.0.1", port: UInt16, bearerToken: String) {
        self.host = host
        self.port = port
        self.bearerToken = bearerToken
    }
}

/// Profile-owned content preferences normalized only where both the engine contract and the
/// selected browser expose an exact behavior. Browser-specific values remain explicit so an
/// adapter never invents cross-engine compatibility.
public struct EngineContentPreferences: Sendable, Hashable {
    public var javaScriptEnabled: Bool
    public var imagesEnabled: Bool
    public var localStorageEnabled: Bool
    public var linkPreviewsEnabled: Bool
    public var mediaAutoplayEnabled: Bool
    public var extensionsEnabled: Bool

    public init(
        javaScriptEnabled: Bool = true,
        imagesEnabled: Bool = true,
        localStorageEnabled: Bool = true,
        linkPreviewsEnabled: Bool = true,
        mediaAutoplayEnabled: Bool = false,
        extensionsEnabled: Bool = true
    ) {
        self.javaScriptEnabled = javaScriptEnabled
        self.imagesEnabled = imagesEnabled
        self.localStorageEnabled = localStorageEnabled
        self.linkPreviewsEnabled = linkPreviewsEnabled
        self.mediaAutoplayEnabled = mediaAutoplayEnabled
        self.extensionsEnabled = extensionsEnabled
    }

    public init(profile: BrowserProfile, engineID: RenderingEngineID) {
        if engineID == .chromium {
            let chrome = profile.browserSettings.chrome
            self.init(
                javaScriptEnabled: chrome.javaScriptEnabled,
                imagesEnabled: chrome.imagesEnabled,
                localStorageEnabled: chrome.localStorageEnabled,
                linkPreviewsEnabled: false,
                mediaAutoplayEnabled: false,
                extensionsEnabled: chrome.extensionsEnabled
            )
        } else if engineID == .webkit {
            let webKit = profile.browserSettings.webKit
            self.init(
                javaScriptEnabled: webKit.javaScriptEnabled,
                linkPreviewsEnabled: webKit.linkPreviewsEnabled,
                mediaAutoplayEnabled: webKit.mediaAutoplayEnabled,
                extensionsEnabled: webKit.extensionsEnabled
            )
        } else {
            self.init()
        }
    }
}

public struct EngineSessionConfiguration: Sendable, Hashable {
    public var tabID: TabID
    public var profileID: ProfileID
    public var isEphemeral: Bool
    public var storageRoot: URL
    public var proxy: EngineProxyConfiguration?
    public var enablesDeveloperTools: Bool
    public var contentPreferences: EngineContentPreferences
    /// Optional logical-to-transport mapping for a profile dashboard. The volatile loopback URL
    /// never crosses the adapter boundary; Browser Core continues to see only the logical URL.
    public var dashboard: EngineDashboardConfiguration?

    public init(
        tabID: TabID,
        profileID: ProfileID,
        isEphemeral: Bool,
        storageRoot: URL,
        proxy: EngineProxyConfiguration? = nil,
        enablesDeveloperTools: Bool = false,
        contentPreferences: EngineContentPreferences = EngineContentPreferences(),
        dashboard: EngineDashboardConfiguration? = nil
    ) {
        self.tabID = tabID
        self.profileID = profileID
        self.isEphemeral = isEphemeral
        self.storageRoot = storageRoot
        self.proxy = proxy
        self.enablesDeveloperTools = enablesDeveloperTools
        self.contentPreferences = contentPreferences
        self.dashboard = dashboard
    }
}

/// Immutable dashboard identity and URL mapping bound to one engine session. A separate random
/// loopback origin is created for each profile, while the stable logical URL is the only value
/// published to Browser Core, history, automation, and audit logs.
public struct EngineDashboardConfiguration: Sendable, Hashable {
    public let dashboardID: DashboardID
    public let profileID: ProfileID
    public let assetRevision: String
    public let logicalBaseURL: URL
    public let transportBaseURL: URL

    public init?(
        dashboardID: DashboardID,
        profileID: ProfileID,
        assetRevision: String,
        logicalBaseURL: URL,
        transportBaseURL: URL
    ) {
        guard logicalBaseURL.scheme?.lowercased() == "gargantua-dashboard",
              logicalBaseURL.host?.lowercased() == profileID.description.lowercased(),
              logicalBaseURL.user == nil,
              logicalBaseURL.password == nil,
              logicalBaseURL.port == nil,
              logicalBaseURL.query == nil,
              logicalBaseURL.fragment == nil,
              logicalBaseURL.path == "/" || logicalBaseURL.path.isEmpty,
              transportBaseURL.scheme?.lowercased() == "http",
              transportBaseURL.host == "127.0.0.1",
              transportBaseURL.port != nil,
              transportBaseURL.user == nil,
              transportBaseURL.password == nil,
              transportBaseURL.query == nil,
              transportBaseURL.fragment == nil else { return nil }

        self.dashboardID = dashboardID
        self.profileID = profileID
        self.assetRevision = assetRevision
        self.logicalBaseURL = Self.directoryURL(logicalBaseURL)
        self.transportBaseURL = Self.directoryURL(transportBaseURL)
    }

    public var transportOrigin: String {
        "http://127.0.0.1:\(transportBaseURL.port!)"
    }

    public func transportURL(for logicalURL: URL) -> URL? {
        guard logicalURL.scheme?.lowercased() == logicalBaseURL.scheme?.lowercased(),
              logicalURL.host?.lowercased() == logicalBaseURL.host?.lowercased(),
              logicalURL.user == nil,
              logicalURL.password == nil,
              logicalURL.port == nil,
              let source = URLComponents(url: logicalURL, resolvingAgainstBaseURL: false),
              var destination = URLComponents(url: transportBaseURL, resolvingAgainstBaseURL: false)
        else { return nil }

        let relativePath = source.percentEncodedPath.drop(while: { $0 == "/" })
        guard Self.isValidDashboardPath("/" + relativePath) else { return nil }
        destination.percentEncodedPath = Self.directoryPath(destination.percentEncodedPath) + relativePath
        destination.percentEncodedQuery = source.percentEncodedQuery
        destination.percentEncodedFragment = source.percentEncodedFragment
        return destination.url
    }

    public func logicalURL(for transportURL: URL) -> URL? {
        guard transportURL.scheme?.lowercased() == transportBaseURL.scheme?.lowercased(),
              transportURL.host?.lowercased() == transportBaseURL.host?.lowercased(),
              transportURL.port == transportBaseURL.port,
              transportURL.user == nil,
              transportURL.password == nil,
              let source = URLComponents(url: transportURL, resolvingAgainstBaseURL: false),
              var destination = URLComponents(url: logicalBaseURL, resolvingAgainstBaseURL: false)
        else { return nil }

        let prefix = Self.directoryPath(
            URLComponents(url: transportBaseURL, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? "/"
        )
        let rootPath = String(prefix.dropLast())
        let relativePath: Substring
        if source.percentEncodedPath == rootPath {
            relativePath = ""
        } else {
            guard source.percentEncodedPath.hasPrefix(prefix) else { return nil }
            relativePath = source.percentEncodedPath.dropFirst(prefix.count)
        }
        guard Self.isValidDashboardPath("/" + relativePath) else { return nil }
        destination.percentEncodedPath = "/" + relativePath
        destination.percentEncodedQuery = source.percentEncodedQuery
        destination.percentEncodedFragment = source.percentEncodedFragment
        return destination.url
    }

    public func isTransportURL(_ url: URL?) -> Bool {
        url.flatMap { logicalURL(for: $0) } != nil
    }

    public func isTransportOrigin(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme?.lowercased() == transportBaseURL.scheme?.lowercased()
            && Self.isLoopbackAlias(url.host)
            && url.port == transportBaseURL.port
            && url.user == nil
            && url.password == nil
    }

    private static func isLoopbackAlias(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    private static func directoryURL(_ url: URL) -> URL {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.percentEncodedPath = directoryPath(components.percentEncodedPath)
        return components.url!
    }

    private static func directoryPath(_ path: String) -> String {
        let value = path.isEmpty ? "/" : path
        return value.hasSuffix("/") ? value : value + "/"
    }

    private static func isValidDashboardPath(_ percentEncodedPath: String) -> Bool {
        guard percentEncodedPath.hasPrefix("/"),
              !percentEncodedPath.hasPrefix("//"),
              !percentEncodedPath.hasSuffix("/") || percentEncodedPath == "/" else { return false }
        if percentEncodedPath == "/" { return true }
        let lowercased = percentEncodedPath.lowercased()
        guard !lowercased.contains("%2f"),
              !lowercased.contains("%5c"),
              !lowercased.contains("%00") else { return false }
        return percentEncodedPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            guard !$0.isEmpty,
                  let decoded = String($0).removingPercentEncoding,
                  !decoded.isEmpty,
                  decoded != ".",
                  decoded != "..",
                  !decoded.contains("/"),
                  !decoded.contains("\\"),
                  !decoded.unicodeScalars.contains(where: { $0.value == 0 }) else { return false }
            return true
        }
    }
}

public struct EngineNavigationRequest: Sendable, Hashable {
    public var id: UUID
    public var url: URL
    public var referrer: URL?
    public var headers: [String: String]
    public var transition: HistoryTransition
    public var historyPolicy: EngineHistoryPolicy
    public var replaySafety: NavigationReplaySafety

    public init(
        id: UUID = UUID(),
        url: URL,
        referrer: URL? = nil,
        headers: [String: String] = [:],
        transition: HistoryTransition = .link,
        historyPolicy: EngineHistoryPolicy = .record,
        replaySafety: NavigationReplaySafety = .safeGET
    ) {
        self.id = id
        self.url = url
        self.referrer = referrer
        self.headers = headers
        self.transition = transition
        self.historyPolicy = historyPolicy
        self.replaySafety = replaySafety
    }
}

public enum EngineHistoryPolicy: String, Codable, Hashable, Sendable {
    case record
    case suppress
}

/// Stable metadata carried through provisional load, redirects, commit, same-document navigation,
/// completion and later title changes. The ID makes history writes idempotent across duplicate
/// engine callbacks.
public struct EngineNavigation: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var url: URL
    public var transition: HistoryTransition
    public var historyPolicy: EngineHistoryPolicy
    public var isSameDocument: Bool
    public var redirectChain: [URL]
    public var replaySafety: NavigationReplaySafety

    public init(
        id: UUID = UUID(),
        url: URL,
        transition: HistoryTransition = .link,
        historyPolicy: EngineHistoryPolicy = .record,
        isSameDocument: Bool = false,
        redirectChain: [URL] = [],
        replaySafety: NavigationReplaySafety = .safeGET
    ) {
        self.id = id
        self.url = url
        self.transition = transition
        self.historyPolicy = historyPolicy
        self.isSameDocument = isSameDocument
        self.redirectChain = redirectChain
        self.replaySafety = replaySafety
    }

    public init(request: EngineNavigationRequest, isSameDocument: Bool = false) {
        self.init(
            id: request.id,
            url: request.url,
            transition: request.transition,
            historyPolicy: request.historyPolicy,
            isSameDocument: isSameDocument,
            replaySafety: request.replaySafety
        )
    }
}

public struct EnginePageSnapshot: Sendable {
    public var data: Data
    public var mediaType: String
    public var pixelWidth: Int
    public var pixelHeight: Int

    public init(data: Data, mediaType: String, pixelWidth: Int, pixelHeight: Int) {
        self.data = data
        self.mediaType = mediaType
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

public enum EngineMediaCaptureKind: String, Codable, Hashable, Sendable, CaseIterable {
    case camera
    case microphone
}

/// Canonical HTTP(S) origin shared by engine adapters and Browser Core permission brokers.
/// Paths, query strings and fragments are intentionally excluded from the value.
public struct EngineWebOrigin: Codable, Hashable, Sendable, CustomStringConvertible {
    public let scheme: String
    public let host: String
    /// `nil` represents the scheme's default port.
    public let port: Int?

    public init?(scheme: String, host: String, port: Int? = nil) {
        let normalizedScheme = scheme.lowercased()
        let unbracketedHost: String
        if host.hasPrefix("[") && host.hasSuffix("]") {
            unbracketedHost = String(host.dropFirst().dropLast())
        } else {
            unbracketedHost = host
        }
        guard normalizedScheme == "http" || normalizedScheme == "https",
              !unbracketedHost.isEmpty,
              unbracketedHost == unbracketedHost.trimmingCharacters(in: .whitespacesAndNewlines),
              !unbracketedHost.contains(where: { "/@?#[]".contains($0) }) else { return nil }
        if let port, !(1 ... 65_535).contains(port) { return nil }
        let authorityHost = unbracketedHost.contains(":") ? "[\(unbracketedHost)]" : unbracketedHost
        guard let validationURL = URL(string: "\(normalizedScheme)://\(authorityHost)"),
              let normalizedHost = validationURL.host?.lowercased(),
              !normalizedHost.isEmpty else { return nil }
        let defaultPort = normalizedScheme == "https" ? 443 : 80
        self.scheme = normalizedScheme
        self.host = normalizedHost
        self.port = port == defaultPort ? nil : port
    }

    public init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil,
              components.password == nil,
              let scheme = components.scheme,
              let host = url.host else { return nil }
        self.init(scheme: scheme, host: host, port: components.port)
    }

    public var serialized: String {
        let authorityHost = host.contains(":") ? "[\(host)]" : host
        let suffix = port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(authorityHost)\(suffix)"
    }

    public var description: String { serialized }

    private enum CodingKeys: String, CodingKey {
        case scheme
        case host
        case port
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let scheme = try container.decode(String.self, forKey: .scheme)
        let host = try container.decode(String.self, forKey: .host)
        let port = try container.decodeIfPresent(Int.self, forKey: .port)
        guard let validated = Self(scheme: scheme, host: host, port: port) else {
            throw DecodingError.dataCorruptedError(
                forKey: .host,
                in: container,
                debugDescription: "Invalid canonical HTTP(S) origin"
            )
        }
        self = validated
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(scheme, forKey: .scheme)
        try container.encode(host, forKey: .host)
        try container.encodeIfPresent(port, forKey: .port)
    }
}

public struct EngineMediaPermissionRequest: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let sessionID: UUID
    public let tabID: TabID
    public let profileID: ProfileID
    public let engineID: RenderingEngineID
    public let topLevelOrigin: EngineWebOrigin
    public let requestingOrigin: EngineWebOrigin
    public let isMainFrame: Bool
    public let navigationGeneration: UInt64
    /// `nil` means the engine cannot reliably expose user-activation state for this callback.
    public let userGesture: Bool?
    public let kinds: Set<EngineMediaCaptureKind>

    /// Compatibility convenience for permission stores that accept a serialized origin.
    public var origin: String { requestingOrigin.serialized }
    public var isTopLevelSameOriginRequest: Bool {
        isMainFrame && topLevelOrigin == requestingOrigin && !kinds.isEmpty
    }

    public init(
        id: UUID = UUID(),
        sessionID: UUID,
        tabID: TabID,
        profileID: ProfileID,
        engineID: RenderingEngineID,
        topLevelOrigin: EngineWebOrigin,
        requestingOrigin: EngineWebOrigin,
        isMainFrame: Bool,
        navigationGeneration: UInt64,
        userGesture: Bool? = nil,
        kinds: Set<EngineMediaCaptureKind>
    ) {
        self.id = id
        self.sessionID = sessionID
        self.tabID = tabID
        self.profileID = profileID
        self.engineID = engineID
        self.topLevelOrigin = topLevelOrigin
        self.requestingOrigin = requestingOrigin
        self.isMainFrame = isMainFrame
        self.navigationGeneration = navigationGeneration
        self.userGesture = userGesture
        self.kinds = kinds
    }
}

public enum EnginePermissionDecision: String, Codable, Equatable, Sendable {
    case grant
    case deny
}

public struct EngineDownloadRequest: Sendable, Hashable, Identifiable {
    public let id: DownloadID
    public let sessionID: UUID
    public let engineID: RenderingEngineID
    public let tabID: TabID
    public let profileID: ProfileID
    public let sourceURL: URL
    public let suggestedFilename: String
    public let expectedByteCount: Int64?
    public let expectedSHA256: String?
    public let mimeType: String?

    public init(
        id: DownloadID = DownloadID(),
        sessionID: UUID,
        engineID: RenderingEngineID,
        tabID: TabID,
        profileID: ProfileID,
        sourceURL: URL,
        suggestedFilename: String,
        expectedByteCount: Int64? = nil,
        expectedSHA256: String? = nil,
        mimeType: String? = nil
    ) {
        self.id = id
        self.sessionID = sessionID
        self.engineID = engineID
        self.tabID = tabID
        self.profileID = profileID
        self.sourceURL = sourceURL
        self.suggestedFilename = suggestedFilename
        self.expectedByteCount = expectedByteCount
        self.expectedSHA256 = expectedSHA256?.lowercased()
        self.mimeType = mimeType
    }
}

/// A single engine download receives only a private staging URL and this unguessable lease token.
/// The user-selected destination and its security-scoped bookmark remain in the app broker.
public struct EngineDownloadLease: Sendable, Hashable {
    public let downloadID: DownloadID
    public let leaseToken: String
    public let stagingURL: URL
    public let expiresAt: Date

    public init(downloadID: DownloadID, leaseToken: String, stagingURL: URL, expiresAt: Date) {
        self.downloadID = downloadID
        self.leaseToken = leaseToken
        self.stagingURL = stagingURL
        self.expiresAt = expiresAt
    }
}

@MainActor
public protocol EnginePermissionHandling: AnyObject {
    func decideMediaCapturePermission(
        for request: EngineMediaPermissionRequest
    ) async -> EnginePermissionDecision

    /// Invalidates stale prompts when a session navigates (`navigationGeneration` is non-nil)
    /// or closes (`navigationGeneration` is nil).
    func mediaCapturePermissionContextDidChange(
        sessionID: UUID,
        tabID: TabID,
        navigationGeneration: UInt64?
    )
}

/// Optional engine-side liveness check used before a delayed UI response is honored.
@MainActor
public protocol EngineMediaPermissionContextProviding: AnyObject {
    var navigationGeneration: UInt64 { get }
    func isMediaCapturePermissionContextCurrent(_ request: EngineMediaPermissionRequest) -> Bool
}

@MainActor
public protocol EngineDownloadHandling: AnyObject {
    func lease(for request: EngineDownloadRequest) async -> EngineDownloadLease?
    func download(
        _ request: EngineDownloadRequest,
        leaseToken: String,
        didProgressTo receivedBytes: Int64,
        totalBytes: Int64?
    ) async
    func downloadDidFinish(_ request: EngineDownloadRequest, leaseToken: String) async
    func download(
        _ request: EngineDownloadRequest,
        leaseToken: String,
        didFail message: String,
        resumeData: Data?
    ) async
    func downloadDidCancel(
        _ request: EngineDownloadRequest,
        leaseToken: String,
        resumeData: Data?
    ) async
}

public enum EngineLifecycleState: String, Codable, Sendable {
    case starting
    case ready
    case crashed
    case closed
}

public enum EngineEvent: Sendable {
    case stateChanged(EngineLifecycleState)
    case navigationStarted(EngineNavigation)
    case navigationRedirected(EngineNavigation, from: URL)
    case navigationCommitted(EngineNavigation)
    case navigationFinished(EngineNavigation, title: String?)
    case navigationFailed(EngineNavigation?, message: String)
    case titleChanged(String, navigationID: UUID?)
    case faviconChanged
    case popupRequested(URL)
    case progressChanged(Double)
    case processTerminated(reason: String)
    case downloadRequested(URL)
}

public typealias EngineEventHandler = @MainActor @Sendable (EngineEvent) -> Void

public struct DashboardAPICall: Sendable {
    public var id: String
    public var method: String
    public var arguments: JSONValue

    public init(id: String, method: String, arguments: JSONValue) {
        self.id = id
        self.method = method
        self.arguments = arguments
    }
}

public struct DashboardAPICallContext: Sendable, Hashable {
    public let tabID: TabID
    public let sessionID: UUID
    public let profileID: ProfileID
    public let dashboardID: DashboardID
    public let assetRevision: String

    public init(
        tabID: TabID,
        sessionID: UUID,
        profileID: ProfileID,
        dashboardID: DashboardID,
        assetRevision: String
    ) {
        self.tabID = tabID
        self.sessionID = sessionID
        self.profileID = profileID
        self.dashboardID = dashboardID
        self.assetRevision = assetRevision
    }
}

@MainActor
public protocol DashboardAPIHandling: AnyObject {
    func handleDashboardCall(_ call: DashboardAPICall, context: DashboardAPICallContext) async throws -> JSONValue
}

/// Optional capability implemented by engines that can expose the dashboard API. The app enables
/// the bridge only after the session is installed as the live surface for its tab; pending engine
/// switch targets cannot exercise dashboard authority before the two-phase commit.
@MainActor
public protocol DashboardAPIEngineSession: AnyObject {
    var dashboardAPIHandler: (any DashboardAPIHandling)? { get set }
    var isDashboardAPIEnabled: Bool { get set }
    /// Refresh only the live, unmodified launcher stylesheet. No script, path or theme input.
    func refreshLauncherStylesheet() async
}

/// Optional capability exposed only by Gargantua's custom CEF distribution. Package validation,
/// profile consent and managed-storage ownership remain outside the engine; the engine receives
/// only an already validated directory and the requested enabled state.
@MainActor
public protocol ChromiumExtensionLoadingSession: AnyObject {
    func disableAllUnpackedExtensions() async throws
    func setUnpackedExtension(at packageRoot: URL, enabled: Bool) async throws -> String
}

/// This contract intentionally models only lifecycle and page operations that every engine can
/// perform. Optional behavior is discovered from `EngineDescriptor.capabilities` and exposed by
/// engine-specific protocols rather than emulated at the lowest common denominator.
@MainActor
public protocol RenderingEngineSession: AnyObject {
    var sessionID: UUID { get }
    var engineID: RenderingEngineID { get }
    var configuration: EngineSessionConfiguration { get }
    var eventHandler: EngineEventHandler? { get set }

    func navigate(_ request: EngineNavigationRequest) async throws
    func reload() async throws
    func stop() async
    func goBack() async throws
    func goForward() async throws
    func evaluateJavaScript(_ source: String) async throws -> JSONValue
    func snapshot() async throws -> EnginePageSnapshot
    func close() async
}

@MainActor
public protocol RenderingEngineAdapter: AnyObject {
    var descriptor: EngineDescriptor { get }
    var isAvailable: Bool { get }
    var unavailabilityReason: String? { get }
    func makeSession(configuration: EngineSessionConfiguration) async throws -> any RenderingEngineSession
}

/// Optional lifecycle hook for adapters that own helper processes or other resources beyond an
/// individual session. App termination invokes this after closing known sessions so partially
/// launched and zero-session hosts are reclaimed as well.
@MainActor
public protocol RenderingEngineAdapterLifecycle: AnyObject {
    func shutdownAll() async
}

public enum RenderingEngineError: Error, LocalizedError {
    case unavailable(String)
    case launchFailed(String)
    case protocolMismatch(expected: Int, actual: Int)
    case invalidResponse
    case unsupportedCapability(EngineCapability)
    case sessionClosed

    public var errorDescription: String? {
        switch self {
        case let .unavailable(reason): reason
        case let .launchFailed(reason): "The rendering engine could not be launched: \(reason)"
        case let .protocolMismatch(expected, actual): "Engine ABI mismatch (host \(expected), plugin \(actual))."
        case .invalidResponse: "The rendering engine returned an invalid response."
        case let .unsupportedCapability(capability): "The engine does not support \(capability.rawValue)."
        case .sessionClosed: "The engine session is closed."
        }
    }
}

@MainActor
public final class EngineRegistry {
    private var adapters: [RenderingEngineID: any RenderingEngineAdapter] = [:]

    public init() {}

    public func register(_ adapter: any RenderingEngineAdapter) {
        adapters[adapter.descriptor.id] = adapter
    }

    public func adapter(for id: RenderingEngineID) -> (any RenderingEngineAdapter)? { adapters[id] }

    public var descriptors: [EngineDescriptor] {
        adapters.values.map(\.descriptor).sorted { $0.displayName < $1.displayName }
    }

    public var availableDescriptors: [EngineDescriptor] {
        adapters.values.filter(\.isAvailable).map(\.descriptor).sorted { $0.displayName < $1.displayName }
    }

    public func shutdownAll() async {
        for adapter in adapters.values {
            if let lifecycle = adapter as? any RenderingEngineAdapterLifecycle {
                await lifecycle.shutdownAll()
            }
        }
    }
}
