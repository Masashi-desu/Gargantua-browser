import Darwin
import Foundation
import Network
import Security

/// Authenticates credentialless proxy sockets created by CEF's Network Service.
///
/// Chromium can open a proxy connection before a `CefBrowser` exists, so CEF cannot always
/// answer the resulting HTTP 407 callback. The proxy therefore accepts a missing header only
/// when the peer socket belongs to the signed, direct-child CEF helper bundled with this app.
/// Any supplied credential is still validated normally.
private enum TrustedCEFProxyClient {
    static func matches(remoteEndpoint: NWEndpoint, listenerPort: UInt16) -> Bool {
        guard case .hostPort(_, let remotePort) = remoteEndpoint,
              let expectedPath = expectedHelperPath(),
              let requirement = designatedRequirement(for: expectedPath) else {
            return false
        }
        var processIDs = [pid_t](repeating: 0, count: 64)
        let listed = processIDs.withUnsafeMutableBytes { bytes in
            proc_listchildpids(getpid(), bytes.baseAddress, Int32(bytes.count))
        }
        guard listed > 0 else { return false }
        for pid in processIDs.prefix(min(processIDs.count, Int(listed))) where pid > 0 {
            guard executablePath(of: pid) == expectedPath else {
                continue
            }
            let signatureMatches = process(pid, satisfies: requirement)
            let socketMatches = process(pid, ownsConnectionFrom: remotePort.rawValue, to: listenerPort)
            guard signatureMatches, socketMatches else { continue }
            return true
        }
        return false
    }

    private static func expectedHelperPath() -> String? {
        let helper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Frameworks/Gargantua Helper.app", isDirectory: true)
            .appendingPathComponent("Contents/MacOS/Gargantua Helper")
            .resolvingSymlinksInPath()
        return FileManager.default.isExecutableFile(atPath: helper.path) ? helper.path : nil
    }

    private static func designatedRequirement(for executablePath: String) -> SecRequirement? {
        let bundleURL = URL(fileURLWithPath: executablePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else { return nil }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess else {
            return nil
        }
        return requirement
    }

    private static func process(_ pid: pid_t, satisfies requirement: SecRequirement) -> Bool {
        let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static func executablePath(of pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let count = path.withUnsafeMutableBufferPointer { buffer in
            proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
        }
        guard count > 0 else { return nil }
        let bytes = path.prefix(Int(count)).prefix { $0 != 0 }.map(UInt8.init(bitPattern:))
        return String(decoding: bytes, as: UTF8.self).resolvingExecutableSymlinks
    }

    private static func process(
        _ pid: pid_t,
        ownsConnectionFrom localPort: UInt16,
        to foreignPort: UInt16
    ) -> Bool {
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: 4_096)
        let byteCount = descriptors.withUnsafeMutableBytes { bytes in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, bytes.baseAddress, Int32(bytes.count))
        }
        guard byteCount > 0 else { return false }
        let count = min(descriptors.count, Int(byteCount) / MemoryLayout<proc_fdinfo>.stride)
        for descriptor in descriptors.prefix(count) where descriptor.proc_fdtype == PROX_FDTYPE_SOCKET {
            var socket = socket_fdinfo()
            let size = MemoryLayout<socket_fdinfo>.size
            let read = withUnsafeMutablePointer(to: &socket) { pointer in
                proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, pointer, Int32(size))
            }
            guard read == size, socket.psi.soi_kind == SOCKINFO_TCP else { continue }
            let internet = socket.psi.soi_proto.pri_tcp.tcpsi_ini
            if port(internet.insi_lport) == localPort,
               port(internet.insi_fport) == foreignPort {
                return true
            }
        }
        return false
    }

    private static func port(_ rawValue: Int32) -> UInt16 {
        UInt16(bigEndian: UInt16(truncatingIfNeeded: rawValue))
    }
}

private extension String {
    var resolvingExecutableSymlinks: String {
        URL(fileURLWithPath: self).resolvingSymlinksInPath().path
    }
}

/// A credentialed HTTP forward proxy that is reachable only from this Mac.
///
/// Plain HTTP requests are deliberately routed through ``NetworkService`` so
/// that they participate in Gargantua's profile-partitioned shared cache.
/// HTTPS is carried as an opaque CONNECT tunnel: this type never terminates TLS
/// and therefore cannot inspect or cache HTTPS response bytes.
public actor LoopbackHTTPProxy {
    public struct Endpoint: Sendable, Equatable {
        public let host: String
        public let port: UInt16
        public let bearerToken: String

        public var url: URL {
            // The endpoint is assembled entirely from validated numeric data.
            URL(string: "http://\(host):\(port)")!
        }

        public var proxyAuthorizationHeader: String {
            "Bearer \(bearerToken)"
        }

        /// Username supplied to proxy stacks (including WebKit) that only
        /// expose the HTTP Basic credential API.
        public var username: String { "gargantua" }

        /// Password paired with ``username``. It is the same random,
        /// start-scoped secret used by the Bearer challenge.
        public var password: String { bearerToken }

        public var proxyUsername: String { username }

        public var proxyPassword: String { password }

        public var basicProxyAuthorizationHeader: String {
            let credential = Data("\(proxyUsername):\(proxyPassword)".utf8).base64EncodedString()
            return "Basic \(credential)"
        }

        fileprivate init(port: UInt16, bearerToken: String) {
            self.host = "127.0.0.1"
            self.port = port
            self.bearerToken = bearerToken
        }
    }

    public struct Configuration: Sendable, Equatable {
        public var maximumHeaderBytes: Int
        public var maximumHeaderCount: Int
        public var maximumRequestBodyBytes: Int
        public var maximumResponseBodyBytes: Int
        public var maximumHostBytes: Int
        public var headerTimeout: TimeInterval
        public var bodyTimeout: TimeInterval
        public var originTimeout: TimeInterval
        public var tunnelConnectTimeout: TimeInterval
        public var tunnelIdleTimeout: TimeInterval
        public var permittedConnectPorts: Set<UInt16>

        public init(
            maximumHeaderBytes: Int = 64 * 1_024,
            maximumHeaderCount: Int = 100,
            maximumRequestBodyBytes: Int = 16 * 1_024 * 1_024,
            maximumResponseBodyBytes: Int = 64 * 1_024 * 1_024,
            maximumHostBytes: Int = 253,
            headerTimeout: TimeInterval = 10,
            bodyTimeout: TimeInterval = 30,
            originTimeout: TimeInterval = 60,
            tunnelConnectTimeout: TimeInterval = 10,
            tunnelIdleTimeout: TimeInterval = 120,
            permittedConnectPorts: Set<UInt16> = [443, 8443]
        ) {
            self.maximumHeaderBytes = maximumHeaderBytes
            self.maximumHeaderCount = maximumHeaderCount
            self.maximumRequestBodyBytes = maximumRequestBodyBytes
            self.maximumResponseBodyBytes = maximumResponseBodyBytes
            self.maximumHostBytes = maximumHostBytes
            self.headerTimeout = headerTimeout
            self.bodyTimeout = bodyTimeout
            self.originTimeout = originTimeout
            self.tunnelConnectTimeout = tunnelConnectTimeout
            self.tunnelIdleTimeout = tunnelIdleTimeout
            self.permittedConnectPorts = permittedConnectPorts
        }

        fileprivate var validated: Configuration {
            var result = self
            result.maximumHeaderBytes = max(1_024, min(maximumHeaderBytes, 1 * 1_024 * 1_024))
            result.maximumHeaderCount = max(1, min(maximumHeaderCount, 1_000))
            result.maximumRequestBodyBytes = max(0, min(maximumRequestBodyBytes, 64 * 1_024 * 1_024))
            result.maximumResponseBodyBytes = max(1_024, min(maximumResponseBodyBytes, 256 * 1_024 * 1_024))
            result.maximumHostBytes = max(1, min(maximumHostBytes, 1_024))
            result.headerTimeout = Self.clampedTimeout(headerTimeout)
            result.bodyTimeout = Self.clampedTimeout(bodyTimeout)
            result.originTimeout = Self.clampedTimeout(originTimeout)
            result.tunnelConnectTimeout = Self.clampedTimeout(tunnelConnectTimeout)
            result.tunnelIdleTimeout = Self.clampedTimeout(tunnelIdleTimeout)
            result.permittedConnectPorts.remove(0)
            return result
        }

        private static func clampedTimeout(_ value: TimeInterval) -> TimeInterval {
            guard value.isFinite else { return 60 }
            return max(0.05, min(value, 24 * 60 * 60))
        }
    }

    public enum ProxyError: Error, LocalizedError, Sendable {
        case listenerFailed(String)
        case stoppedBeforeReady
        case unavailablePort

        public var errorDescription: String? {
            switch self {
            case .listenerFailed(let reason):
                "The loopback proxy listener failed: \(reason)"
            case .stoppedBeforeReady:
                "The loopback proxy stopped before becoming ready."
            case .unavailablePort:
                "The loopback proxy did not receive a local port."
            }
        }
    }

    private let networkService: NetworkService
    private let profilePartition: String
    private let configuration: Configuration
    private let listenerQueue = DispatchQueue(label: "dev.gargantua.network-proxy.listener")

    private var listener: NWListener?
    private var activeEndpoint: Endpoint?
    private var startContinuation: CheckedContinuation<Endpoint, Error>?
    private var sessions: [UUID: ProxyClientSession] = [:]

    public init(
        networkService: NetworkService,
        profilePartition: String,
        configuration: Configuration = Configuration()
    ) {
        self.networkService = networkService
        self.profilePartition = profilePartition
        self.configuration = configuration.validated
    }

    /// Starts the proxy on an ephemeral port bound specifically to 127.0.0.1.
    /// Calling this more than once while running is idempotent.
    public func start() async throws -> Endpoint {
        if let activeEndpoint { return activeEndpoint }
        if startContinuation != nil {
            // A second actor call can enter while the first call is suspended.
            // Wait for the same listener instead of creating another listener.
            while startContinuation != nil {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(10))
            }
            if let activeEndpoint { return activeEndpoint }
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.acceptLocalOnly = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)

        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters, on: .any)
        } catch {
            throw ProxyError.listenerFailed(String(describing: error))
        }

        let token = Self.makeBearerToken()
        listener = newListener
        newListener.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection, token: token) }
        }
        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            guard let newListener else { return }
            Task { await self?.listenerChanged(newListener, state: state, token: token) }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                startContinuation = continuation
                newListener.start(queue: listenerQueue)
            }
        } onCancel: {
            Task { await self.cancelPendingStart(newListener) }
        }
    }

    /// Stops accepting clients, closes every active request/tunnel, and
    /// invalidates the bearer credential returned by ``start()``.
    public func stop() {
        let pendingStart = startContinuation
        startContinuation = nil
        pendingStart?.resume(throwing: ProxyError.stoppedBeforeReady)

        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        activeEndpoint = nil

        let runningSessions = sessions.values
        sessions.removeAll()
        for session in runningSessions {
            session.stop()
        }
    }

    /// Returns the currently usable endpoint, or `nil` while stopped/starting.
    public func endpoint() -> Endpoint? {
        activeEndpoint
    }

    private func listenerChanged(_ changedListener: NWListener, state: NWListener.State, token: String) {
        guard listener === changedListener else { return }
        switch state {
        case .ready:
            guard let port = changedListener.port?.rawValue else {
                failStart(with: ProxyError.unavailablePort)
                return
            }
            let endpoint = Endpoint(port: port, bearerToken: token)
            activeEndpoint = endpoint
            let continuation = startContinuation
            startContinuation = nil
            continuation?.resume(returning: endpoint)
        case .failed(let error):
            failStart(with: ProxyError.listenerFailed(String(describing: error)))
        case .cancelled:
            if startContinuation != nil {
                failStart(with: ProxyError.stoppedBeforeReady)
            }
        case .setup, .waiting:
            break
        @unknown default:
            break
        }
    }

    private func failStart(with error: Error) {
        let continuation = startContinuation
        startContinuation = nil
        listener?.cancel()
        listener = nil
        activeEndpoint = nil
        continuation?.resume(throwing: error)
    }

    private func cancelPendingStart(_ pendingListener: NWListener) {
        guard listener === pendingListener, startContinuation != nil else { return }
        failStart(with: CancellationError())
    }

    private func accept(_ connection: NWConnection, token: String) {
        guard listener != nil, Self.isLoopback(connection.endpoint),
              let listenerPort = activeEndpoint?.port else {
            connection.cancel()
            return
        }
        let isTrustedCEFClient = TrustedCEFProxyClient.matches(
            remoteEndpoint: connection.endpoint,
            listenerPort: listenerPort
        )

        let id = UUID()
        let session = ProxyClientSession(
            connection: connection,
            networkService: networkService,
            profilePartition: profilePartition,
            bearerToken: token,
            permitsCredentiallessRequests: isTrustedCEFClient,
            configuration: configuration
        ) { [weak self] in
            Task { await self?.removeSession(id) }
        }
        sessions[id] = session
        session.start()
    }

    private func removeSession(_ id: UUID) {
        sessions.removeValue(forKey: id)
    }

    private static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address):
            return address.isLoopback
        case .ipv6(let address):
            return address.isLoopback
        case .name(let name, _):
            return name.caseInsensitiveCompare("localhost") == .orderedSame
        @unknown default:
            return false
        }
    }

    private static func makeBearerToken() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private final class ProxyClientSession: @unchecked Sendable {
    private enum Target: Sendable {
        case absolute(URL)
        case connect(host: String, port: UInt16)
    }

    private struct Request: Sendable {
        var method: String
        var target: Target
        var headers: [(String, String)]
        var contentLength: Int
        var expectsContinue: Bool
    }

    private enum ParseFailure: Error {
        case badRequest
        case authenticationRequired
        case forbidden
        case headersTooLarge
        case bodyTooLarge
        case unsupportedTransferEncoding

        var response: (status: Int, reason: String, extraHeaders: [String: String]) {
            switch self {
            case .badRequest:
                (400, "Bad Request", [:])
            case .authenticationRequired:
                (
                    407,
                    "Proxy Authentication Required",
                    // Chromium treats a mixed Basic/Bearer proxy challenge as invalid before
                    // asking the embedder for credentials. Advertise the universally supported
                    // Basic scheme; Gargantua-native clients may still send Bearer preemptively.
                    ["Proxy-Authenticate": "Basic realm=\"Gargantua\""]
                )
            case .forbidden:
                (403, "Forbidden", [:])
            case .headersTooLarge:
                (431, "Request Header Fields Too Large", [:])
            case .bodyTooLarge:
                (413, "Payload Too Large", [:])
            case .unsupportedTransferEncoding:
                (501, "Not Implemented", [:])
            }
        }
    }

    private let connection: NWConnection
    private let networkService: NetworkService
    private let profilePartition: String
    private let bearerToken: String
    private let permitsCredentiallessRequests: Bool
    private let configuration: LoopbackHTTPProxy.Configuration
    private let onFinish: @Sendable () -> Void
    private let queue = DispatchQueue(label: "dev.gargantua.network-proxy.client")

    private var headerBuffer = Data()
    private var bodyBuffer = Data()
    private var parsedRequest: Request?
    private var timeout: DispatchSourceTimer?
    private var fetchTask: Task<Void, Never>?
    private var upstream: NWConnection?
    private var finished = false
    private var clientReadComplete = false
    private var upstreamReadComplete = false

    init(
        connection: NWConnection,
        networkService: NetworkService,
        profilePartition: String,
        bearerToken: String,
        permitsCredentiallessRequests: Bool,
        configuration: LoopbackHTTPProxy.Configuration,
        onFinish: @escaping @Sendable () -> Void
    ) {
        self.connection = connection
        self.networkService = networkService
        self.profilePartition = profilePartition
        self.bearerToken = bearerToken
        self.permitsCredentiallessRequests = permitsCredentiallessRequests
        self.configuration = configuration
        self.onFinish = onFinish
    }

    func start() {
        queue.async { [self] in
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if self.headerBuffer.isEmpty, self.parsedRequest == nil {
                        self.armTimeout(configuration.headerTimeout) {
                            self.sendError(status: 408, reason: "Request Timeout")
                        }
                        self.receiveHeader()
                    }
                case .failed, .cancelled:
                    self.finish()
                case .setup, .waiting, .preparing:
                    break
                @unknown default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func stop() {
        queue.async { [self] in finish() }
    }

    private func receiveHeader() {
        guard !finished else { return }
        let remaining = configuration.maximumHeaderBytes - headerBuffer.count
        guard remaining > 0 else {
            send(parseFailure: .headersTooLarge)
            return
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: min(16 * 1_024, remaining + 1)) { [weak self] data, _, complete, error in
            guard let self, !self.finished else { return }
            if let data, !data.isEmpty {
                self.headerBuffer.append(data)
                if let delimiter = self.headerBuffer.range(of: Self.headerDelimiter) {
                    let header = Data(self.headerBuffer[..<delimiter.lowerBound])
                    let remainder = Data(self.headerBuffer[delimiter.upperBound...])
                    self.headerBuffer.removeAll(keepingCapacity: false)
                    self.handleHeader(header, remainder: remainder)
                    return
                }
                if self.headerBuffer.count > self.configuration.maximumHeaderBytes {
                    self.send(parseFailure: .headersTooLarge)
                    return
                }
                self.armTimeout(self.configuration.headerTimeout) {
                    self.sendError(status: 408, reason: "Request Timeout")
                }
            }
            if error != nil || complete {
                self.send(parseFailure: .badRequest)
            } else {
                self.receiveHeader()
            }
        }
    }

    private func handleHeader(_ header: Data, remainder: Data) {
        let request: Request
        do {
            request = try parse(header)
        } catch ParseFailure.authenticationRequired where remainder.isEmpty {
            sendAuthenticationChallenge()
            return
        } catch let failure as ParseFailure {
            send(parseFailure: failure)
            return
        } catch {
            send(parseFailure: .badRequest)
            return
        }

        parsedRequest = request
        switch request.target {
        case .connect(let host, let port):
            guard request.contentLength == 0 else {
                send(parseFailure: .badRequest)
                return
            }
            beginTunnel(host: host, port: port, initialClientData: remainder)
        case .absolute:
            guard remainder.count <= request.contentLength else {
                // This proxy intentionally handles one request per connection;
                // extra bytes are ambiguous pipelined data and are rejected.
                send(parseFailure: .badRequest)
                return
            }
            bodyBuffer = remainder
            if bodyBuffer.count == request.contentLength {
                fetch(request, body: bodyBuffer)
            } else if request.expectsContinue {
                sendInterimContinueThenReceiveBody()
            } else {
                receiveBody()
            }
        }
    }

    private func sendAuthenticationChallenge() {
        guard !finished else { return }
        disarmTimeout()
        let response = Data((
            "HTTP/1.1 407 Proxy Authentication Required\r\n" +
                "Proxy-Authenticate: Basic realm=\"Gargantua\"\r\n" +
                "Content-Length: 0\r\n" +
                "Connection: close\r\n" +
                "Proxy-Connection: close\r\n\r\n"
        ).utf8)
        connection.send(
            content: response,
            contentContext: .defaultMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                _ = error
                self.finish()
            }
        )
    }

    private func sendInterimContinueThenReceiveBody() {
        connection.send(
            content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8),
            contentContext: .defaultMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error == nil {
                    self.receiveBody()
                } else {
                    self.finish()
                }
            }
        )
    }

    private func receiveBody() {
        guard !finished, let request = parsedRequest else { return }
        let remaining = request.contentLength - bodyBuffer.count
        guard remaining > 0 else {
            fetch(request, body: bodyBuffer)
            return
        }

        armTimeout(configuration.bodyTimeout) {
            self.sendError(status: 408, reason: "Request Timeout")
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: min(64 * 1_024, remaining)) { [weak self] data, _, complete, error in
            guard let self, !self.finished else { return }
            if let data, !data.isEmpty {
                self.bodyBuffer.append(data)
            }
            if self.bodyBuffer.count == request.contentLength {
                self.fetch(request, body: self.bodyBuffer)
            } else if error != nil || complete {
                self.send(parseFailure: .badRequest)
            } else {
                self.receiveBody()
            }
        }
    }

    private func fetch(_ request: Request, body: Data) {
        guard !finished, case .absolute(let url) = request.target else { return }
        disarmTimeout()

        let outboundHeaders = Self.removingHopByHopHeaders(request.headers)
        let networkRequest = NetworkRequest(
            url: url,
            method: request.method,
            headers: outboundHeaders,
            body: body.isEmpty ? nil : body,
            partition: profilePartition
        )

        let service = networkService
        let originTimeout = configuration.originTimeout
        fetchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let response = try await Self.withTimeout(originTimeout) {
                    try await service.fetch(networkRequest)
                }
                self.queue.async { [weak self] in
                    guard let self else { return }
                    guard response.body.count <= self.configuration.maximumResponseBodyBytes else {
                        self.sendError(status: 502, reason: "Bad Gateway")
                        return
                    }
                    self.send(response)
                }
            } catch is TimeoutError {
                self.queue.async { [weak self] in self?.sendError(status: 504, reason: "Gateway Timeout") }
            } catch {
                self.queue.async { [weak self] in self?.sendError(status: 502, reason: "Bad Gateway") }
            }
        }
    }

    private func send(_ response: NetworkResponse) {
        var data = Data("HTTP/1.1 \(response.statusCode) \(Self.reasonPhrase(for: response.statusCode))\r\n".utf8)
        for (name, value) in Self.removingHopByHopHeaders(Array(response.headers))
            where name.caseInsensitiveCompare("Content-Length") != .orderedSame &&
                  Self.isHeaderName(name) && Self.isSafeHeaderValue(value) {
            data.append(Data("\(name): \(value)\r\n".utf8))
        }
        data.append(Data("Content-Length: \(response.body.count)\r\nConnection: close\r\n\r\n".utf8))
        data.append(response.body)
        sendAndClose(data)
    }

    private func send(parseFailure: ParseFailure) {
        let response = parseFailure.response
        sendError(status: response.status, reason: response.reason, headers: response.extraHeaders)
    }

    private func sendError(status: Int, reason: String, headers: [String: String] = [:]) {
        guard !finished else { return }
        let body = Data("\(status) \(reason)\n".utf8)
        var response = Data("HTTP/1.1 \(status) \(reason)\r\n".utf8)
        for (name, value) in headers where Self.isHeaderName(name) && Self.isSafeHeaderValue(value) {
            response.append(Data("\(name): \(value)\r\n".utf8))
        }
        response.append(Data("Content-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8))
        response.append(body)
        sendAndClose(response)
    }

    private func sendAndClose(_ data: Data) {
        guard !finished else { return }
        disarmTimeout()
        connection.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.finish()
        })
    }

    private func beginTunnel(host: String, port: UInt16, initialClientData: Data) {
        guard configuration.permittedConnectPorts.contains(port),
              let endpointPort = NWEndpoint.Port(rawValue: port) else {
            send(parseFailure: .forbidden)
            return
        }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = max(1, Int(configuration.tunnelConnectTimeout.rounded(.up)))
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.preferNoProxies = true
        let upstream = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters)
        self.upstream = upstream

        armTimeout(configuration.tunnelConnectTimeout) {
            self.sendError(status: 504, reason: "Gateway Timeout")
        }
        upstream.stateUpdateHandler = { [weak self, weak upstream] state in
            guard let self, let upstream, !self.finished, self.upstream === upstream else { return }
            switch state {
            case .ready:
                self.tunnelBecameReady(initialClientData: initialClientData)
            case .failed:
                self.sendError(status: 502, reason: "Bad Gateway")
            case .cancelled:
                self.finish()
            case .setup, .waiting, .preparing:
                break
            @unknown default:
                break
            }
        }
        upstream.start(queue: queue)
    }

    private func tunnelBecameReady(initialClientData: Data) {
        disarmTimeout()
        let established = Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)
        connection.send(content: established, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self, let upstream = self.upstream else { return }
            guard error == nil else {
                self.finish()
                return
            }
            self.armTunnelIdleTimeout()
            if initialClientData.isEmpty {
                self.pumpClientToUpstream()
            } else {
                upstream.send(content: initialClientData, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    if error == nil {
                        self.armTunnelIdleTimeout()
                        self.pumpClientToUpstream()
                    } else {
                        self.finish()
                    }
                })
            }
            self.pumpUpstreamToClient()
        })
    }

    private func pumpClientToUpstream() {
        guard !finished, !clientReadComplete, let upstream else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1_024) { [weak self, weak upstream] data, _, complete, error in
            guard let self, let upstream, !self.finished else { return }
            if let data, !data.isEmpty {
                self.armTunnelIdleTimeout()
                upstream.send(content: data, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { [weak self] sendError in
                    guard let self else { return }
                    if sendError == nil, !complete, error == nil {
                        self.pumpClientToUpstream()
                    } else if sendError != nil || error != nil {
                        self.finish()
                    } else {
                        self.clientDidFinishReading()
                    }
                })
            } else if error != nil {
                self.finish()
            } else if complete {
                self.clientDidFinishReading()
            } else {
                self.pumpClientToUpstream()
            }
        }
    }

    private func pumpUpstreamToClient() {
        guard !finished, !upstreamReadComplete, let upstream else { return }
        upstream.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1_024) { [weak self, weak upstream] data, _, complete, error in
            guard let self, upstream != nil, !self.finished else { return }
            if let data, !data.isEmpty {
                self.armTunnelIdleTimeout()
                self.connection.send(content: data, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { [weak self] sendError in
                    guard let self else { return }
                    if sendError == nil, !complete, error == nil {
                        self.pumpUpstreamToClient()
                    } else if sendError != nil || error != nil {
                        self.finish()
                    } else {
                        self.upstreamDidFinishReading()
                    }
                })
            } else if error != nil {
                self.finish()
            } else if complete {
                self.upstreamDidFinishReading()
            } else {
                self.pumpUpstreamToClient()
            }
        }
    }

    private func clientDidFinishReading() {
        guard !clientReadComplete else { return }
        clientReadComplete = true
        upstream?.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.finish() }
        })
        finishIfTunnelClosed()
    }

    private func upstreamDidFinishReading() {
        guard !upstreamReadComplete else { return }
        upstreamReadComplete = true
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.finish() }
        })
        finishIfTunnelClosed()
    }

    private func finishIfTunnelClosed() {
        if clientReadComplete && upstreamReadComplete {
            finish()
        }
    }

    private func armTunnelIdleTimeout() {
        armTimeout(configuration.tunnelIdleTimeout) { self.finish() }
    }

    private func armTimeout(_ interval: TimeInterval, action: @escaping @Sendable () -> Void) {
        disarmTimeout()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval)
        timer.setEventHandler(handler: action)
        timeout = timer
        timer.resume()
    }

    private func disarmTimeout() {
        timeout?.setEventHandler {}
        timeout?.cancel()
        timeout = nil
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        disarmTimeout()
        fetchTask?.cancel()
        fetchTask = nil
        connection.stateUpdateHandler = nil
        upstream?.stateUpdateHandler = nil
        connection.cancel()
        upstream?.cancel()
        upstream = nil
        onFinish()
    }

    private func parse(_ data: Data) throws -> Request {
        guard data.count <= configuration.maximumHeaderBytes,
              !data.contains(0),
              let text = String(data: data, encoding: .isoLatin1) else {
            throw ParseFailure.badRequest
        }

        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else { throw ParseFailure.badRequest }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3,
              !parts[0].isEmpty,
              parts[0].utf8.count <= 32,
              parts[0].utf8.allSatisfy(Self.isTokenByte),
              parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else {
            throw ParseFailure.badRequest
        }

        let rawHeaders = Array(lines.dropFirst())
        guard rawHeaders.count <= configuration.maximumHeaderCount else { throw ParseFailure.headersTooLarge }
        var headers: [(String, String)] = []
        headers.reserveCapacity(rawHeaders.count)
        for line in rawHeaders {
            guard !line.isEmpty,
                  line.first != " ", line.first != "\t",
                  let colon = line.firstIndex(of: ":") else {
                throw ParseFailure.badRequest
            }
            let name = String(line[..<colon])
            let valueStart = line.index(after: colon)
            let value = String(line[valueStart...]).trimmingCharacters(in: Self.optionalWhitespace)
            guard Self.isHeaderName(name), Self.isSafeHeaderValue(value) else {
                throw ParseFailure.badRequest
            }
            headers.append((name, value))
        }

        let authorization = try singleHeader("Proxy-Authorization", in: headers)
        if authorization != nil || !permitsCredentiallessRequests {
            guard let authorization,
                  Self.validProxyAuthorization(authorization, expectedToken: bearerToken) else {
                throw ParseFailure.authenticationRequired
            }
        }
        guard headers.allSatisfy({ $0.0.caseInsensitiveCompare("Transfer-Encoding") != .orderedSame }) else {
            throw ParseFailure.unsupportedTransferEncoding
        }

        let hostHeader = try singleHeader("Host", in: headers)
        guard let hostHeader else { throw ParseFailure.badRequest }
        let contentLengthValue = try singleHeader("Content-Length", in: headers)
        let contentLength: Int
        if let contentLengthValue {
            guard !contentLengthValue.isEmpty,
                  contentLengthValue.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                  let parsed = Int(contentLengthValue),
                  parsed <= configuration.maximumRequestBodyBytes else {
                throw ParseFailure.bodyTooLarge
            }
            contentLength = parsed
        } else {
            contentLength = 0
        }

        let expect = try singleHeader("Expect", in: headers)
        if let expect, expect.caseInsensitiveCompare("100-continue") != .orderedSame {
            throw ParseFailure.badRequest
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let target: Target
        if method == "CONNECT" {
            guard contentLength == 0,
                  let authority = Self.parseAuthority(rawTarget, defaultPort: nil, maximumHostBytes: configuration.maximumHostBytes),
                  let hostAuthority = Self.parseAuthority(hostHeader, defaultPort: authority.port, maximumHostBytes: configuration.maximumHostBytes),
                  Self.authoritiesMatch(authority, hostAuthority) else {
                throw ParseFailure.badRequest
            }
            guard configuration.permittedConnectPorts.contains(authority.port) else {
                throw ParseFailure.forbidden
            }
            target = .connect(host: authority.host, port: authority.port)
        } else {
            guard let url = URL(string: rawTarget),
                  let scheme = url.scheme?.lowercased(),
                  // HTTPS must use CONNECT so TLS remains end-to-end opaque.
                  scheme == "http",
                  let urlHost = url.host,
                  url.user == nil, url.password == nil, url.fragment == nil,
                  urlHost.utf8.count <= configuration.maximumHostBytes else {
                throw ParseFailure.badRequest
            }
            let defaultPort: UInt16 = 80
            guard let targetPort = url.port.map(UInt16.init(exactly:)) ?? defaultPort as UInt16?,
                  let urlAuthority = Self.authority(host: urlHost, port: targetPort, maximumHostBytes: configuration.maximumHostBytes),
                  let hostAuthority = Self.parseAuthority(hostHeader, defaultPort: defaultPort, maximumHostBytes: configuration.maximumHostBytes),
                  Self.authoritiesMatch(urlAuthority, hostAuthority) else {
                throw ParseFailure.badRequest
            }
            target = .absolute(url)
        }

        return Request(
            method: method,
            target: target,
            headers: headers,
            contentLength: contentLength,
            expectsContinue: expect != nil
        )
    }

    private func singleHeader(_ name: String, in headers: [(String, String)]) throws -> String? {
        let matches = headers.filter { $0.0.caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count <= 1 else { throw ParseFailure.badRequest }
        return matches.first?.1
    }

    private struct Authority {
        var host: String
        var port: UInt16
    }

    private static func parseAuthority(_ value: String, defaultPort: UInt16?, maximumHostBytes: Int) -> Authority? {
        guard !value.isEmpty,
              value.utf8.count <= maximumHostBytes + 8,
              value.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value != 127 }),
              !value.contains(where: { "/\\@?#".contains($0) }) else {
            return nil
        }

        let host: String
        let port: UInt16
        if value.hasPrefix("[") {
            guard let closing = value.firstIndex(of: "]") else { return nil }
            host = String(value[value.index(after: value.startIndex)..<closing])
            let suffix = value[value.index(after: closing)...]
            if suffix.isEmpty, let defaultPort {
                port = defaultPort
            } else {
                guard suffix.first == ":", let parsed = UInt16(suffix.dropFirst()), parsed != 0 else { return nil }
                port = parsed
            }
            guard IPv6Address(host) != nil else { return nil }
        } else {
            let colonCount = value.reduce(into: 0) { if $1 == ":" { $0 += 1 } }
            if colonCount == 0 {
                guard let defaultPort else { return nil }
                host = value
                port = defaultPort
            } else if colonCount == 1, let colon = value.lastIndex(of: ":") {
                host = String(value[..<colon])
                guard let parsed = UInt16(value[value.index(after: colon)...]), parsed != 0 else { return nil }
                port = parsed
            } else {
                return nil
            }
            guard validDNSOrIPv4Host(host) else { return nil }
        }
        return authority(host: host, port: port, maximumHostBytes: maximumHostBytes)
    }

    private static func authority(host: String, port: UInt16, maximumHostBytes: Int) -> Authority? {
        var canonical = host.lowercased()
        if canonical.hasPrefix("[") && canonical.hasSuffix("]") {
            canonical.removeFirst()
            canonical.removeLast()
        }
        while canonical.hasSuffix(".") { canonical.removeLast() }
        guard !canonical.isEmpty, canonical.utf8.count <= maximumHostBytes, port != 0 else { return nil }
        return Authority(host: canonical, port: port)
    }

    private static func authoritiesMatch(_ first: Authority, _ second: Authority) -> Bool {
        first.host == second.host && first.port == second.port
    }

    private static func validDNSOrIPv4Host(_ host: String) -> Bool {
        guard !host.isEmpty, !host.hasPrefix("."), !host.contains("..") else { return false }
        if IPv4Address(host) != nil { return true }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            guard !label.isEmpty, label.utf8.count <= 63,
                  label.first != "-", label.last != "-" else { return false }
            return label.utf8.allSatisfy {
                ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45
            }
        }
    }

    private static func validProxyAuthorization(_ value: String, expectedToken: String) -> Bool {
        let pieces = value.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard pieces.count == 2 else { return false }
        if pieces[0].caseInsensitiveCompare("Bearer") == .orderedSame {
            return constantTimeEqual(String(pieces[1]), expectedToken)
        }
        if pieces[0].caseInsensitiveCompare("Basic") == .orderedSame {
            let expected = Data("gargantua:\(expectedToken)".utf8).base64EncodedString()
            return constantTimeEqual(String(pieces[1]), expected)
        }
        return false
    }

    private static func constantTimeEqual(_ first: String, _ second: String) -> Bool {
        let lhs = Array(first.utf8)
        let rhs = Array(second.utf8)
        var difference = UInt(lhs.count ^ rhs.count)
        let count = max(lhs.count, rhs.count)
        for index in 0..<count {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            difference |= UInt(left ^ right)
        }
        return difference == 0
    }

    private static func removingHopByHopHeaders(_ headers: [(String, String)]) -> [String: String] {
        var forbidden = hopByHopHeaders
        for (name, value) in headers where name.caseInsensitiveCompare("Connection") == .orderedSame {
            for token in value.split(separator: ",") {
                forbidden.insert(token.trimmingCharacters(in: optionalWhitespace).lowercased())
            }
        }

        var result: [String: String] = [:]
        for (name, value) in headers where !forbidden.contains(name.lowercased()) {
            result[name] = value
        }
        return result
    }

    private static func isHeaderName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.allSatisfy(isTokenByte)
    }

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) ||
        [33, 35, 36, 37, 38, 39, 42, 43, 45, 46, 94, 95, 96, 124, 126].contains(byte)
    }

    private static func isSafeHeaderValue(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { scalar in
            scalar.value == 9 || scalar.value >= 32 && scalar.value != 127
        }
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 100: "Continue"
        case 200: "OK"
        case 201: "Created"
        case 202: "Accepted"
        case 203: "Non-Authoritative Information"
        case 204: "No Content"
        case 206: "Partial Content"
        case 300: "Multiple Choices"
        case 301: "Moved Permanently"
        case 302: "Found"
        case 304: "Not Modified"
        case 307: "Temporary Redirect"
        case 308: "Permanent Redirect"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 407: "Proxy Authentication Required"
        case 408: "Request Timeout"
        case 410: "Gone"
        case 413: "Payload Too Large"
        case 429: "Too Many Requests"
        case 500: "Internal Server Error"
        case 501: "Not Implemented"
        case 502: "Bad Gateway"
        case 503: "Service Unavailable"
        case 504: "Gateway Timeout"
        default: "Response"
        }
    }

    private struct TimeoutError: Error {}

    private static func withTimeout<T: Sendable>(
        _ interval: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(interval))
                throw TimeoutError()
            }
            guard let result = try await group.next() else { throw CancellationError() }
            group.cancelAll()
            return result
        }
    }

    private static let headerDelimiter = Data("\r\n\r\n".utf8)
    private static let optionalWhitespace = CharacterSet(charactersIn: " \t")
    private static let hopByHopHeaders: Set<String> = [
        "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
        "proxy-connection", "te", "trailer", "transfer-encoding", "upgrade", "expect",
    ]
}
