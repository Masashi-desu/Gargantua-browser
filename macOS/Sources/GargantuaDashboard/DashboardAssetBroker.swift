import Darwin
import Foundation
import GargantuaAutomation
import GargantuaCore
import Network
import Security

public enum DashboardAssetBrokerError: Error, Sendable, LocalizedError {
    case alreadyRunning
    case invalidRoot
    case randomGenerationFailed
    case listenerFailed(String)
    case stoppedBeforeReady

    public var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            "The dashboard asset broker is already running."
        case .invalidRoot:
            "The dashboard asset root is not a regular directory."
        case .randomGenerationFailed:
            "A dashboard transport capability could not be generated."
        case let .listenerFailed(message):
            "The dashboard asset listener failed: \(message)"
        case .stoppedBeforeReady:
            "The dashboard asset broker stopped before becoming ready."
        }
    }
}

/// A profile-scoped, static-only loopback asset broker. Create one broker per profile so the
/// browser origin (including its random port) is never shared by two profiles.
public actor DashboardAssetBroker {
    public struct Configuration: Sendable, Hashable {
        public var maximumHeaderBytes: Int
        public var maximumFileBytes: Int
        public var maximumConnections: Int
        public var requestAssemblyTimeout: TimeInterval

        public init(
            maximumHeaderBytes: Int = 16 * 1_024,
            maximumFileBytes: Int = 16 * 1_024 * 1_024,
            maximumConnections: Int = 8,
            requestAssemblyTimeout: TimeInterval = 10
        ) {
            self.maximumHeaderBytes = max(maximumHeaderBytes, 1)
            self.maximumFileBytes = max(maximumFileBytes, 0)
            self.maximumConnections = max(maximumConnections, 1)
            self.requestAssemblyTimeout = Self.clampedTimeout(requestAssemblyTimeout)
        }

        private static func clampedTimeout(_ value: TimeInterval) -> TimeInterval {
            guard value.isFinite else { return 10 }
            return max(0.05, min(value, 5 * 60))
        }
    }

    private let profileID: ProfileID
    private let configuredRoot: URL
    private let entryPoint: String
    private let configuration: Configuration
    private let listenerQueue: DispatchQueue

    private var listener: NWListener?
    private var listenerID: UUID?
    private var startContinuation: CheckedContinuation<DashboardTransport, any Error>?
    private var pendingCapability: String?
    private var activeTransport: DashboardTransport?
    private var rootDescriptor: Int32?
    private var connections: [UUID: DashboardAssetConnection] = [:]
    private var starter: StarterStylesheet?

    /// The standard launcher can follow the app palette without replacing
    /// editable assets or making a new URL available to dashboard scripts.
    public struct StarterStylesheet: Sendable {
        fileprivate let html: Data
        fileprivate let script: Data
        fileprivate let css: Data
        fileprivate let addition: Data

        public init(html: Data, script: Data, css: Data, addition: Data) {
            self.html = html
            self.script = script
            self.css = css
            self.addition = addition
        }
    }

    @discardableResult
    public func setStarterStylesheet(_ stylesheet: StarterStylesheet) -> Bool {
        guard entryPoint == "index.html", let transport = activeTransport, let rootDescriptor else { return false }
        starter = stylesheet
        // Check before notifying an open tab, and check again when serving
        // CSS. Changes between the two cannot override an edited file.
        return DashboardAssetRouter(
            transport: transport, rootDescriptor: rootDescriptor,
            maximumFileBytes: configuration.maximumFileBytes, starter: stylesheet
        ).matchesStarter()
    }

    public init(
        profileID: ProfileID,
        root: URL,
        entryPoint: String = "index.html",
        configuration: Configuration = .init()
    ) {
        self.profileID = profileID
        configuredRoot = root
        self.entryPoint = entryPoint
        self.configuration = configuration
        listenerQueue = DispatchQueue(
            label: "org.gargantua.dashboard.listener.\(profileID.description)",
            qos: .userInitiated
        )
    }

    @discardableResult
    public func start() async throws -> DashboardTransport {
        guard listener == nil else { throw DashboardAssetBrokerError.alreadyRunning }
        let root = try Self.validateRoot(configuredRoot)
        let capability = try Self.randomCapability()
        let pinnedRootDescriptor = try Self.openRoot(root)
        let operationID = UUID()
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = false
        parameters.requiredLocalEndpoint = .hostPort(
            host: NWEndpoint.Host(DashboardTransport.loopbackHost),
            port: .any
        )
        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters)
        } catch {
            close(pinnedRootDescriptor)
            throw DashboardAssetBrokerError.listenerFailed(error.localizedDescription)
        }

        listener = newListener
        listenerID = operationID
        pendingCapability = capability
        rootDescriptor = pinnedRootDescriptor
        newListener.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleListenerState(state, operationID: operationID) }
        }
        newListener.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection, operationID: operationID) }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                startContinuation = continuation
                newListener.start(queue: listenerQueue)
            }
        } onCancel: {
            Task { await self.cancelStart(operationID: operationID) }
        }
    }

    /// Cancels every live request and revokes the current path capability. A later `start()` call
    /// receives both a new port and a newly generated capability.
    public func stop() {
        let continuation = startContinuation
        startContinuation = nil
        continuation?.resume(throwing: DashboardAssetBrokerError.stoppedBeforeReady)
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        listenerID = nil
        pendingCapability = nil
        activeTransport = nil
        closeRootDescriptor()
        let activeConnections = connections.values
        connections.removeAll()
        for connection in activeConnections { connection.cancel() }
    }

    public func transport() -> DashboardTransport? {
        activeTransport
    }

    private func handleListenerState(_ state: NWListener.State, operationID: UUID) {
        guard listenerID == operationID else { return }
        switch state {
        case .ready:
            guard let port = listener?.port?.rawValue,
                  let capability = pendingCapability else {
                failStart(DashboardAssetBrokerError.listenerFailed("The bound port is unavailable"))
                return
            }
            do {
                let transport = try DashboardTransport(
                    profileID: profileID,
                    port: port,
                    capabilityToken: capability,
                    entryPoint: entryPoint
                )
                activeTransport = transport
                pendingCapability = nil
                let continuation = startContinuation
                startContinuation = nil
                continuation?.resume(returning: transport)
            } catch {
                failStart(error)
            }

        case let .failed(error):
            failStart(DashboardAssetBrokerError.listenerFailed(error.debugDescription))

        case .cancelled:
            if startContinuation != nil {
                failStart(DashboardAssetBrokerError.stoppedBeforeReady)
            }

        default:
            break
        }
    }

    private func accept(_ networkConnection: NWConnection, operationID: UUID) {
        guard listenerID == operationID,
              let transport = activeTransport,
              let rootDescriptor,
              connections.count < configuration.maximumConnections,
              Self.isLoopback(networkConnection.endpoint) else {
            networkConnection.cancel()
            return
        }
        let connectionRootDescriptor = fcntl(rootDescriptor, F_DUPFD_CLOEXEC, 0)
        guard connectionRootDescriptor >= 0 else {
            networkConnection.cancel()
            return
        }
        let id = UUID()
        let router = DashboardAssetRouter(
            transport: transport,
            rootDescriptor: connectionRootDescriptor,
            maximumFileBytes: configuration.maximumFileBytes,
            starter: starter
        )
        let connection = DashboardAssetConnection(
            id: id,
            networkConnection: networkConnection,
            rootDescriptor: connectionRootDescriptor,
            router: router,
            maximumHeaderBytes: configuration.maximumHeaderBytes,
            requestAssemblyTimeout: configuration.requestAssemblyTimeout,
            onClose: { [weak self] connectionID in
                Task { await self?.removeConnection(connectionID) }
            }
        )
        connections[id] = connection
        connection.start()
    }

    private func removeConnection(_ id: UUID) {
        connections.removeValue(forKey: id)
    }

    private func cancelStart(operationID: UUID) {
        guard listenerID == operationID, startContinuation != nil else { return }
        stop()
    }

    private func failStart(_ error: any Error) {
        let continuation = startContinuation
        startContinuation = nil
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        listenerID = nil
        pendingCapability = nil
        activeTransport = nil
        closeRootDescriptor()
        let activeConnections = connections.values
        connections.removeAll()
        for connection in activeConnections { connection.cancel() }
        continuation?.resume(throwing: error)
    }

    private func closeRootDescriptor() {
        guard let descriptor = rootDescriptor else { return }
        rootDescriptor = nil
        close(descriptor)
    }

    private static func validateRoot(_ root: URL) throws -> URL {
        let selected = root.standardizedFileURL
        let values = try selected.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw DashboardAssetBrokerError.invalidRoot
        }
        let resolved = selected.resolvingSymlinksInPath()
        let resolvedValues = try resolved.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard resolvedValues.isDirectory == true, resolvedValues.isSymbolicLink != true else {
            throw DashboardAssetBrokerError.invalidRoot
        }
        return resolved
    }

    private static func openRoot(_ root: URL) throws -> Int32 {
        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw DashboardAssetBrokerError.invalidRoot }
        var information = stat()
        guard fstat(descriptor, &information) == 0,
              (information.st_mode & S_IFMT) == S_IFDIR else {
            close(descriptor)
            throw DashboardAssetBrokerError.invalidRoot
        }
        return descriptor
    }

    private static func randomCapability() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw DashboardAssetBrokerError.randomGenerationFailed
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        let value = String(describing: host).lowercased().split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
        return value == "127.0.0.1" || value == "::1" || value == "localhost"
    }
}

private struct DashboardRoutedResponse: Sendable {
    var response: HTTPResponse
    var declaredContentLength: Int
    var sendsBody: Bool

    func serialized() -> Data {
        var headers = response.headers
        headers["Content-Length"] = String(declaredContentLength)
        headers["Connection"] = "close"
        headers["X-Content-Type-Options"] = headers["X-Content-Type-Options"] ?? "nosniff"
        var text = "HTTP/1.1 \(response.status) \(response.reason)\r\n"
        for (name, value) in headers.sorted(by: { $0.key.lowercased() < $1.key.lowercased() }) {
            text += "\(name): \(value)\r\n"
        }
        text += "\r\n"
        var result = Data(text.utf8)
        if sendsBody { result.append(response.body) }
        return result
    }
}

private struct DashboardAssetRouter: Sendable {
    private enum AssetError: Error {
        case notFound
        case tooLarge
    }

    private struct LoadedAsset {
        var data: Data
        var mediaType: String
    }

    private let transport: DashboardTransport
    private let rootDescriptor: Int32
    private let maximumFileBytes: Int

    private let starter: DashboardAssetBroker.StarterStylesheet?

    init(
        transport: DashboardTransport, rootDescriptor: Int32, maximumFileBytes: Int,
        starter: DashboardAssetBroker.StarterStylesheet?
    ) {
        self.starter = starter
        self.transport = transport
        self.rootDescriptor = rootDescriptor
        self.maximumFileBytes = maximumFileBytes
    }

    private static let contentSecurityPolicy = [
        "default-src 'self'",
        // Dashboard HTML and JavaScript are one imported executable revision. Inline scripts and
        // event handlers are therefore not a weaker publisher boundary than sibling .js files;
        // network/navigation/native authority remains independently brokered below.
        "script-src 'self' 'unsafe-inline'",
        "style-src 'self' 'unsafe-inline'",
        "img-src 'self' data:",
        "connect-src 'none'",
        "object-src 'none'",
        "frame-src 'none'",
        "worker-src 'none'",
        "base-uri 'none'",
        "form-action 'none'",
        "frame-ancestors 'none'",
        "sandbox allow-scripts allow-same-origin",
    ].joined(separator: "; ")

    func route(_ request: HTTPRequest) -> DashboardRoutedResponse {
        guard request.method == "GET" || request.method == "HEAD" else {
            return failure(status: 405, reason: "Method Not Allowed", headers: ["Allow": "GET, HEAD"])
        }
        let expectedHost = "\(DashboardTransport.loopbackHost):\(transport.port)"
        guard request[header: "host"]?.lowercased() == expectedHost else {
            return failure(status: 403, reason: "Forbidden")
        }
        let expectedOrigin = transport.physicalOrigin.absoluteString
        if let origin = request[header: "origin"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           origin.lowercased() != expectedOrigin.lowercased() {
            return failure(status: 403, reason: "Forbidden")
        }
        guard request.body.isEmpty,
              request.target.hasPrefix("/"),
              !request.target.hasPrefix("//"),
              var components = URLComponents(string: request.target),
              components.scheme == nil,
              components.host == nil,
              components.user == nil,
              components.password == nil,
              components.fragment == nil else {
            return failure(status: 400, reason: "Bad Request")
        }
        components.scheme = "http"
        components.host = DashboardTransport.loopbackHost
        components.port = Int(transport.port)
        guard let physicalURL = components.url,
              let relativePath = try? transport.assetPath(for: physicalURL) else {
            return failure(status: 404, reason: "Not Found")
        }

        do {
            var asset = try load(relativePath)
            if relativePath == "dashboard.css", let starter, matchesStarter(css: asset.data) {
                asset.data.append(starter.addition)
            }
            let response = HTTPResponse(
                status: 200,
                reason: "OK",
                headers: securityHeaders(contentType: asset.mediaType),
                body: asset.data
            )
            return DashboardRoutedResponse(
                response: response,
                declaredContentLength: asset.data.count,
                sendsBody: request.method == "GET"
            )
        } catch AssetError.tooLarge {
            return failure(status: 413, reason: "Content Too Large")
        } catch {
            return failure(status: 404, reason: "Not Found")
        }
    }

    func matchesStarter(css: Data? = nil) -> Bool {
        guard let starter, starter.css.count <= maximumFileBytes - starter.addition.count else { return false }
        func matches(_ name: String, _ expected: Data) -> Bool {
            (try? load(name, limit: expected.count).data) == expected
        }
        return (css.map { $0 == starter.css } ?? matches("dashboard.css", starter.css))
            && matches("index.html", starter.html) && matches("dashboard.js", starter.script)
    }

    private func load(_ relativePath: String, limit: Int? = nil) throws -> LoadedAsset {
        let maximumFileBytes = min(limit ?? self.maximumFileBytes, self.maximumFileBytes)
        let pathComponents = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !pathComponents.isEmpty,
              pathComponents.allSatisfy({ component in
                  !component.isEmpty &&
                      component != "." &&
                      component != ".." &&
                      !component.contains("\\") &&
                      !component.unicodeScalars.contains(where: { $0.value == 0 })
              }) else {
            throw AssetError.notFound
        }

        var directoryDescriptor = rootDescriptor
        var ownsDirectoryDescriptor = false
        defer {
            if ownsDirectoryDescriptor { close(directoryDescriptor) }
        }
        for component in pathComponents.dropLast() {
            let nextDescriptor = Self.openDirectory(
                named: String(component),
                relativeTo: directoryDescriptor
            )
            guard nextDescriptor >= 0 else { throw AssetError.notFound }
            if ownsDirectoryDescriptor { close(directoryDescriptor) }
            directoryDescriptor = nextDescriptor
            ownsDirectoryDescriptor = true
        }

        let descriptor = Self.openFile(
            named: String(pathComponents[pathComponents.index(before: pathComponents.endIndex)]),
            relativeTo: directoryDescriptor
        )
        guard descriptor >= 0 else { throw AssetError.notFound }
        defer { close(descriptor) }
        var information = stat()
        guard fstat(descriptor, &information) == 0,
              (information.st_mode & S_IFMT) == S_IFREG,
              information.st_size >= 0 else {
            throw AssetError.notFound
        }
        guard information.st_size <= off_t(maximumFileBytes) else { throw AssetError.tooLarge }

        var data = Data()
        data.reserveCapacity(min(Int(information.st_size), maximumFileBytes))
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw AssetError.notFound
            }
            if count == 0 { break }
            guard data.count <= maximumFileBytes - count else { throw AssetError.tooLarge }
            data.append(buffer, count: count)
        }
        return LoadedAsset(
            data: data,
            mediaType: Self.mediaType(for: (relativePath as NSString).pathExtension)
        )
    }

    private static func openDirectory(named name: String, relativeTo descriptor: Int32) -> Int32 {
        name.withCString {
            openat(descriptor, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
    }

    private static func openFile(named name: String, relativeTo descriptor: Int32) -> Int32 {
        name.withCString {
            openat(descriptor, $0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
    }

    private func failure(
        status: Int,
        reason: String,
        headers: [String: String] = [:]
    ) -> DashboardRoutedResponse {
        let body = Data(reason.utf8)
        var allHeaders = securityHeaders(contentType: "text/plain; charset=utf-8")
        for (name, value) in headers { allHeaders[name] = value }
        return DashboardRoutedResponse(
            response: HTTPResponse(status: status, reason: reason, headers: allHeaders, body: body),
            declaredContentLength: body.count,
            sendsBody: true
        )
    }

    private func securityHeaders(contentType: String) -> [String: String] {
        [
            "Cache-Control": "no-store",
            "Content-Security-Policy": Self.contentSecurityPolicy,
            "Content-Type": contentType,
            "Cross-Origin-Resource-Policy": "same-origin",
            "Permissions-Policy": "camera=(), microphone=(), geolocation=(), display-capture=()",
            "Referrer-Policy": "no-referrer",
            "X-DNS-Prefetch-Control": "off",
            "X-Content-Type-Options": "nosniff",
            "X-Frame-Options": "DENY",
        ]
    }

    private static func mediaType(for fileExtension: String) -> String {
        switch fileExtension.lowercased() {
        case "html", "htm": "text/html; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "js", "mjs": "text/javascript; charset=utf-8"
        case "json": "application/json; charset=utf-8"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "webp": "image/webp"
        case "woff2": "font/woff2"
        default: "application/octet-stream"
        }
    }
}

private final class DashboardAssetConnection: @unchecked Sendable {
    private let id: UUID
    private let networkConnection: NWConnection
    private let rootDescriptor: Int32
    private let router: DashboardAssetRouter
    private let parser: HTTPRequestParser
    private let requestAssemblyTimeout: TimeInterval
    private let onClose: @Sendable (UUID) -> Void
    private let queue: DispatchQueue

    // Confined to `queue`.
    private var inputBuffer = Data()
    private var didFinish = false
    private var didAssembleRequest = false

    init(
        id: UUID,
        networkConnection: NWConnection,
        rootDescriptor: Int32,
        router: DashboardAssetRouter,
        maximumHeaderBytes: Int,
        requestAssemblyTimeout: TimeInterval,
        onClose: @escaping @Sendable (UUID) -> Void
    ) {
        self.id = id
        self.networkConnection = networkConnection
        self.rootDescriptor = rootDescriptor
        self.router = router
        parser = HTTPRequestParser(maximumHeaderBytes: maximumHeaderBytes, maximumBodyBytes: 0)
        self.requestAssemblyTimeout = requestAssemblyTimeout
        self.onClose = onClose
        queue = DispatchQueue(label: "org.gargantua.dashboard.connection.\(id.uuidString)")
    }

    func start() {
        networkConnection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receive()
            case .failed, .cancelled:
                self.finish()
            default:
                break
            }
        }
        networkConnection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + requestAssemblyTimeout) { [weak self] in
            guard let self, !self.didAssembleRequest else { return }
            self.finish()
        }
    }

    func cancel() {
        queue.async { self.finish() }
    }

    private func receive() {
        guard !didFinish else { return }
        networkConnection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1_024) { [weak self] data, _, complete, error in
            guard let self, !self.didFinish else { return }
            if let data, !data.isEmpty { self.inputBuffer.append(data) }
            do {
                switch try self.parser.parse(self.inputBuffer) {
                case .incomplete:
                    if complete || error != nil { self.finish() }
                    else { self.receive() }
                case let .complete(request, _):
                    self.didAssembleRequest = true
                    self.send(self.router.route(request).serialized())
                }
            } catch {
                self.didAssembleRequest = true
                let response = HTTPResponse(
                    status: 400,
                    reason: "Bad Request",
                    headers: [
                        "Cache-Control": "no-store",
                        "Content-Type": "text/plain; charset=utf-8",
                        "X-Frame-Options": "DENY",
                    ],
                    body: Data("Bad Request".utf8)
                )
                self.send(DashboardRoutedResponse(
                    response: response,
                    declaredContentLength: response.body.count,
                    sendsBody: true
                ).serialized())
            }
        }
    }

    private func send(_ data: Data) {
        guard !didFinish else { return }
        networkConnection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.finish()
        })
    }

    private func finish() {
        guard !didFinish else { return }
        didFinish = true
        networkConnection.stateUpdateHandler = nil
        networkConnection.cancel()
        close(rootDescriptor)
        onClose(id)
    }
}
