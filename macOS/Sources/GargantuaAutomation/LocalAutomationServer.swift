import Foundation
import Network

public enum LocalAutomationServerError: Error, Sendable, LocalizedError {
    case alreadyRunning
    case notRunning
    case listenerFailed(String)
    case listenerCancelledBeforeReady
    case invalidPort

    public var errorDescription: String? {
        switch self {
        case .alreadyRunning: "The local automation server is already running."
        case .notRunning: "The local automation server is not running."
        case let .listenerFailed(message): "The local automation listener failed: \(message)"
        case .listenerCancelledBeforeReady: "The local automation listener was cancelled before becoming ready."
        case .invalidPort: "The local automation server port is invalid."
        }
    }
}

public struct LocalAutomationServerConfiguration: Sendable {
    public var port: UInt16
    public var maximumHeaderBytes: Int
    public var maximumRequestBodyBytes: Int
    public var maximumWebSocketMessageBytes: Int
    public var maximumConnections: Int
    public var maximumInFlightWebSocketRequests: Int
    public var idleTimeout: TimeInterval
    public var requestAssemblyTimeout: TimeInterval
    public var webSocketFrameAssemblyTimeout: TimeInterval
    public var maximumConnectionLifetime: TimeInterval
    public var hostOriginPolicy: HostOriginPolicy
    public var requiredInstanceID: UUID?

    public init(
        port: UInt16 = 34_837,
        maximumHeaderBytes: Int = 32 * 1_024,
        maximumRequestBodyBytes: Int = 1 * 1_024 * 1_024,
        maximumWebSocketMessageBytes: Int = 1 * 1_024 * 1_024,
        maximumConnections: Int = 64,
        maximumInFlightWebSocketRequests: Int = 4,
        idleTimeout: TimeInterval = 120,
        requestAssemblyTimeout: TimeInterval = 15,
        webSocketFrameAssemblyTimeout: TimeInterval = 15,
        maximumConnectionLifetime: TimeInterval = 60 * 60,
        hostOriginPolicy: HostOriginPolicy = HostOriginPolicy(),
        requiredInstanceID: UUID? = nil
    ) {
        self.port = port
        self.maximumHeaderBytes = max(maximumHeaderBytes, 1)
        self.maximumRequestBodyBytes = max(maximumRequestBodyBytes, 0)
        self.maximumWebSocketMessageBytes = max(maximumWebSocketMessageBytes, 125)
        self.maximumConnections = max(maximumConnections, 1)
        self.maximumInFlightWebSocketRequests = max(maximumInFlightWebSocketRequests, 1)
        self.idleTimeout = max(idleTimeout, 0)
        self.requestAssemblyTimeout = max(requestAssemblyTimeout, 0)
        self.webSocketFrameAssemblyTimeout = max(webSocketFrameAssemblyTimeout, 0)
        self.maximumConnectionLifetime = max(maximumConnectionLifetime, 0)
        self.hostOriginPolicy = hostOriginPolicy
        self.requiredInstanceID = requiredInstanceID
    }
}

public struct LocalAutomationServerEndpoint: Equatable, Sendable {
    public let host: String
    public let port: UInt16

    public init(host: String = "127.0.0.1", port: UInt16) {
        self.host = host
        self.port = port
    }

    public var url: URL {
        URL(string: "http://\(host):\(port)")!
    }
}

/// A loopback-only HTTP/1.1 and WebSocket server. The app owns lifecycle and supplies a handler,
/// authenticator, policy, and durable audit sink.
public actor LocalAutomationServer {
    private let configuration: LocalAutomationServerConfiguration
    private let authenticator: any BearerAuthenticating
    private let dispatcher: AutomationRPCDispatcher
    private let auditSink: any AutomationAuditSink
    private let listenerQueue = DispatchQueue(label: "app.gargantua.automation.listener", qos: .userInitiated)

    private var listener: NWListener?
    private var startContinuation: CheckedContinuation<LocalAutomationServerEndpoint, any Error>?
    private var connections: [UUID: AutomationServerConnection] = [:]
    private var currentEndpoint: LocalAutomationServerEndpoint?

    public init(
        configuration: LocalAutomationServerConfiguration = LocalAutomationServerConfiguration(),
        authenticator: any BearerAuthenticating,
        dispatcher: AutomationRPCDispatcher,
        auditSink: any AutomationAuditSink = NoopAutomationAuditSink()
    ) {
        self.configuration = configuration
        self.authenticator = authenticator
        self.dispatcher = dispatcher
        self.auditSink = auditSink
    }

    @discardableResult
    public func start() async throws -> LocalAutomationServerEndpoint {
        guard listener == nil else { throw LocalAutomationServerError.alreadyRunning }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = false
        let port: NWEndpoint.Port
        if configuration.port == 0 {
            port = .any
        } else if let configured = NWEndpoint.Port(rawValue: configuration.port) {
            port = configured
        } else {
            throw LocalAutomationServerError.invalidPort
        }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let listener = try NWListener(using: parameters)
        self.listener = listener

        listener.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleListenerState(state) }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection) }
        }

        return try await withCheckedThrowingContinuation { continuation in
            startContinuation = continuation
            listener.start(queue: listenerQueue)
        }
    }

    public func endpoint() -> LocalAutomationServerEndpoint? {
        currentEndpoint
    }

    public func stop() async {
        let endpoint = currentEndpoint
        listener?.cancel()
        listener = nil
        currentEndpoint = nil
        if let continuation = startContinuation {
            startContinuation = nil
            continuation.resume(throwing: LocalAutomationServerError.listenerCancelledBeforeReady)
        }
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        if let endpoint {
            await auditSink.record(.init(
                kind: .serverStopped,
                outcome: "stopped",
                metadata: ["endpoint": "\(endpoint.host):\(endpoint.port)"]
            ))
        }
    }

    private func handleListenerState(_ state: NWListener.State) async {
        switch state {
        case .ready:
            guard let boundPort = listener?.port?.rawValue else {
                startContinuation?.resume(throwing: LocalAutomationServerError.invalidPort)
                startContinuation = nil
                listener?.cancel()
                listener = nil
                return
            }
            let endpoint = LocalAutomationServerEndpoint(port: boundPort)
            currentEndpoint = endpoint
            startContinuation?.resume(returning: endpoint)
            startContinuation = nil
            await auditSink.record(.init(
                kind: .serverStarted,
                outcome: "ready",
                metadata: ["endpoint": "\(endpoint.host):\(endpoint.port)"]
            ))

        case let .failed(error):
            startContinuation?.resume(
                throwing: LocalAutomationServerError.listenerFailed(error.debugDescription)
            )
            startContinuation = nil
            listener = nil

        case .cancelled:
            if let continuation = startContinuation {
                startContinuation = nil
                continuation.resume(throwing: LocalAutomationServerError.listenerCancelledBeforeReady)
            }
            listener = nil

        default:
            break
        }
    }

    private func accept(_ networkConnection: NWConnection) async {
        guard let endpoint = currentEndpoint else {
            networkConnection.cancel()
            return
        }
        let remoteAddress = Self.remoteDescription(networkConnection.endpoint)
        guard connections.count < configuration.maximumConnections else {
            networkConnection.cancel()
            await auditSink.record(.init(
                kind: .connectionRejected,
                remoteAddress: remoteAddress,
                outcome: "connection-limit"
            ))
            return
        }
        guard Self.isLoopback(networkConnection.endpoint) else {
            networkConnection.cancel()
            await auditSink.record(.init(
                kind: .connectionRejected,
                remoteAddress: remoteAddress,
                outcome: "non-loopback-peer"
            ))
            return
        }

        let id = UUID()
        let connection = AutomationServerConnection(
            id: id,
            networkConnection: networkConnection,
            remoteAddress: remoteAddress,
            expectedPort: endpoint.port,
            configuration: configuration,
            authenticator: authenticator,
            dispatcher: dispatcher,
            auditSink: auditSink,
            onClose: { [weak self] id in
                Task { await self?.removeConnection(id) }
            }
        )
        connections[id] = connection
        connection.start()
    }

    private func removeConnection(_ id: UUID) {
        connections.removeValue(forKey: id)
    }

    private static func remoteDescription(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case let .hostPort(host, port): "\(host):\(port)"
        default: String(describing: endpoint)
        }
    }

    private static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        let value = String(describing: host).lowercased().split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
        return value == "localhost" || value == "127.0.0.1" || value == "::1"
    }
}

private final class AutomationServerConnection: @unchecked Sendable {
    private enum Mode {
        case http
        /// Keep the credential, not a principal snapshot. Every frame that can keep the
        /// connection alive is re-authenticated so revocation and scope narrowing take effect.
        case webSocket(bearerToken: String, origin: String?)
        case closed
    }

    private enum RouteOutcome: Sendable {
        case close(HTTPResponse)
        case upgrade(HTTPResponse, bearerToken: String, origin: String?, trailingData: Data)
    }

    private struct AuthenticatedCredential: Sendable {
        let bearerToken: String
        let principal: AutomationPrincipal
    }

    private struct ErrorEnvelope: Codable, Sendable {
        let error: String
    }

    private let id: UUID
    private let networkConnection: NWConnection
    private let remoteAddress: String
    private let expectedPort: UInt16
    private let configuration: LocalAutomationServerConfiguration
    private let authenticator: any BearerAuthenticating
    private let dispatcher: AutomationRPCDispatcher
    private let auditSink: any AutomationAuditSink
    private let onClose: @Sendable (UUID) -> Void
    private let queue: DispatchQueue
    private let parser: HTTPRequestParser

    // All mutable state below is confined to `queue`.
    private var mode: Mode = .http
    private var inputBuffer = Data()
    private var requestInFlight = false
    private var webSocketRequestsInFlight = 0
    private var idleGeneration: UInt64 = 0
    private var requestAssemblyGeneration: UInt64 = 0
    private var frameAssemblyGeneration: UInt64 = 0
    private var lifetimeGeneration: UInt64 = 0
    private var isClosing = false
    private var didClose = false

    init(
        id: UUID,
        networkConnection: NWConnection,
        remoteAddress: String,
        expectedPort: UInt16,
        configuration: LocalAutomationServerConfiguration,
        authenticator: any BearerAuthenticating,
        dispatcher: AutomationRPCDispatcher,
        auditSink: any AutomationAuditSink,
        onClose: @escaping @Sendable (UUID) -> Void
    ) {
        self.id = id
        self.networkConnection = networkConnection
        self.remoteAddress = remoteAddress
        self.expectedPort = expectedPort
        self.configuration = configuration
        self.authenticator = authenticator
        self.dispatcher = dispatcher
        self.auditSink = auditSink
        self.onClose = onClose
        self.queue = DispatchQueue(label: "app.gargantua.automation.connection.\(id.uuidString)")
        self.parser = HTTPRequestParser(
            maximumHeaderBytes: configuration.maximumHeaderBytes,
            maximumBodyBytes: configuration.maximumRequestBodyBytes
        )
    }

    func start() {
        networkConnection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.armIdleTimeout()
                self.armRequestAssemblyTimeout()
                self.armMaximumConnectionLifetime()
                self.receive()
            case .failed, .cancelled:
                self.finish()
            default:
                break
            }
        }
        networkConnection.start(queue: queue)
    }

    func cancel() {
        queue.async { [weak self] in self?.finish() }
    }

    private func receive() {
        guard !didClose, !isClosing else { return }
        networkConnection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1_024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.armIdleTimeout()
                let wasEmpty = self.inputBuffer.isEmpty
                self.inputBuffer.append(data)
                if wasEmpty, case .webSocket = self.mode { self.armFrameAssemblyTimeout() }
                self.processInput()
            }
            if isComplete || error != nil {
                self.finish()
                return
            }
            if !self.didClose && !self.isClosing && !self.requestInFlight {
                self.receive()
            }
        }
    }

    private func processInput() {
        switch mode {
        case .http:
            guard !requestInFlight else { return }
            do {
                switch try parser.parse(inputBuffer) {
                case .incomplete:
                    return
                case let .complete(request, consumedBytes):
                    requestAssemblyGeneration &+= 1
                    let trailing = inputBuffer.count > consumedBytes
                        ? inputBuffer.subdata(in: consumedBytes..<inputBuffer.count)
                        : Data()
                    inputBuffer.removeAll(keepingCapacity: true)
                    requestInFlight = true
                    Task { [weak self] in
                        guard let self else { return }
                        let outcome = await self.route(request, trailingData: trailing)
                        self.queue.async { [weak self] in self?.complete(outcome) }
                    }
                }
            } catch {
                sendAndClose(Self.errorResponse(status: 400, reason: "Bad Request", message: "Malformed HTTP request"))
            }

        case .webSocket:
            processWebSocketFrames()
        case .closed:
            break
        }
    }

    private func route(_ request: HTTPRequest, trailingData: Data) async -> RouteOutcome {
        do {
            try configuration.hostOriginPolicy.validate(request, expectedPort: expectedPort)
        } catch {
            await auditSink.record(.init(
                kind: .connectionRejected,
                remoteAddress: remoteAddress,
                outcome: String(describing: error)
            ))
            return .close(Self.errorResponse(status: 403, reason: "Forbidden", message: "Host or Origin rejected"))
        }

        let origin = request[header: "origin"]
        if request.method == "OPTIONS" {
            var headers = [
                "Access-Control-Allow-Methods": "POST, GET, OPTIONS",
                "Access-Control-Allow-Headers": "Authorization, Content-Type, X-Gargantua-Instance",
                "Access-Control-Max-Age": "600"
            ]
            if let origin { headers["Access-Control-Allow-Origin"] = origin }
            return .close(HTTPResponse(status: 204, reason: "No Content", headers: headers))
        }

        if let required = configuration.requiredInstanceID,
           request[header: "x-gargantua-instance"]?.lowercased() != required.uuidString.lowercased() {
            return .close(Self.errorResponse(status: 403, reason: "Forbidden", message: "Instance identity rejected"))
        }

        guard let credential = await authenticate(request) else {
            return .close(HTTPResponse(
                status: 401,
                reason: "Unauthorized",
                headers: ["WWW-Authenticate": "Bearer realm=\"Gargantua Local Automation\""],
                body: Data("{\"error\":\"unauthenticated\"}".utf8)
            ))
        }

        switch (request.method, request.path) {
        case ("POST", "/v1/rpc"):
            guard request[header: "content-type"]?.lowercased().hasPrefix("application/json") == true else {
                return .close(Self.errorResponse(
                    status: 415,
                    reason: "Unsupported Media Type",
                    message: "Content-Type must be application/json"
                ))
            }
            let rpcRequest: JSONRPCRequest
            do {
                rpcRequest = try JSONDecoder().decode(JSONRPCRequest.self, from: request.body)
            } catch {
                let response = JSONRPCResponse(id: .null, error: .parseError)
                return .close((try? HTTPResponse.json(status: 400, reason: "Bad Request", value: response))
                    ?? Self.errorResponse(status: 400, reason: "Bad Request", message: "Parse error"))
            }
            let context = AutomationRequestContext(
                principal: credential.principal,
                transport: .http,
                remoteAddress: remoteAddress,
                origin: origin
            )
            guard let rpcResponse = await dispatcher.dispatch(rpcRequest, context: context) else {
                return .close(HTTPResponse(status: 204, reason: "No Content"))
            }
            return .close((try? HTTPResponse.json(
                status: 200,
                reason: "OK",
                value: rpcResponse,
                additionalHeaders: Self.corsHeaders(origin)
            )) ?? Self.errorResponse(status: 500, reason: "Internal Server Error", message: "Encoding failed"))

        case ("GET", "/v1/status"):
            let rpcRequest = JSONRPCRequest(
                id: .string(UUID().uuidString),
                method: AutomationCommandName.serverStatus
            )
            let context = AutomationRequestContext(
                principal: credential.principal,
                transport: .http,
                remoteAddress: remoteAddress,
                origin: origin
            )
            guard let response = await dispatcher.dispatch(rpcRequest, context: context) else {
                return .close(Self.errorResponse(status: 500, reason: "Internal Server Error", message: "Missing response"))
            }
            return .close((try? HTTPResponse.json(
                status: 200,
                reason: "OK",
                value: response,
                additionalHeaders: Self.corsHeaders(origin)
            )) ?? Self.errorResponse(status: 500, reason: "Internal Server Error", message: "Encoding failed"))

        case ("GET", "/v1/ws"):
            do {
                let response = try WebSocketHandshake.response(for: request)
                return .upgrade(
                    response,
                    bearerToken: credential.bearerToken,
                    origin: origin,
                    trailingData: trailingData
                )
            } catch WebSocketError.unsupportedVersion {
                return .close(HTTPResponse(
                    status: 426,
                    reason: "Upgrade Required",
                    headers: ["Sec-WebSocket-Version": "13"]
                ))
            } catch {
                return .close(Self.errorResponse(status: 400, reason: "Bad Request", message: "Invalid WebSocket handshake"))
            }

        default:
            return .close(Self.errorResponse(status: 404, reason: "Not Found", message: "Unknown endpoint"))
        }
    }

    private func authenticate(_ request: HTTPRequest) async -> AuthenticatedCredential? {
        do {
            let token = try BearerAuthorization.token(from: request[header: "authorization"])
            guard let principal = try await authenticator.authenticate(bearerToken: token) else {
                await authenticationFailed("invalid-token")
                return nil
            }
            return AuthenticatedCredential(bearerToken: token, principal: principal)
        } catch {
            await authenticationFailed("malformed-or-invalid-token")
            return nil
        }
    }

    private func authenticationFailed(_ outcome: String) async {
        await auditSink.record(.init(
            kind: .authenticationFailed,
            remoteAddress: remoteAddress,
            outcome: outcome
        ))
    }

    private func complete(_ outcome: RouteOutcome) {
        requestInFlight = false
        switch outcome {
        case let .close(response):
            sendAndClose(response)
        case let .upgrade(response, bearerToken, origin, trailingData):
            mode = .webSocket(bearerToken: bearerToken, origin: origin)
            inputBuffer = trailingData
            send(response.serialized(), closeAfterSending: false)
            if !inputBuffer.isEmpty {
                armFrameAssemblyTimeout()
                processWebSocketFrames()
            }
            receive()
        }
    }

    private func processWebSocketFrames() {
        guard case let .webSocket(bearerToken, origin) = mode else { return }
        while !inputBuffer.isEmpty {
            guard !isClosing else {
                inputBuffer.removeAll(keepingCapacity: false)
                return
            }
            do {
                switch try WebSocketFrameCodec.decodeClientFrame(
                    from: inputBuffer,
                    maximumPayloadBytes: configuration.maximumWebSocketMessageBytes
                ) {
                case .incomplete:
                    return
                case let .complete(frame, consumedBytes):
                    inputBuffer.removeSubrange(0..<consumedBytes)
                    frameAssemblyGeneration &+= 1
                    handle(frame, bearerToken: bearerToken, origin: origin)
                    if !inputBuffer.isEmpty { armFrameAssemblyTimeout() }
                }
            } catch {
                let payload = WebSocketFrameCodec.closePayload(code: 1002, reason: "Protocol error")
                send(WebSocketFrameCodec.encodeServerFrame(.init(opcode: .close, payload: payload)), closeAfterSending: true)
                return
            }
        }
    }

    private func handle(_ frame: WebSocketFrame, bearerToken: String, origin: String?) {
        switch frame.opcode {
        case .text:
            guard String(data: frame.payload, encoding: .utf8) != nil,
                  let request = try? JSONDecoder().decode(JSONRPCRequest.self, from: frame.payload)
            else {
                let response = JSONRPCResponse(id: .null, error: .parseError)
                if let data = try? JSONEncoder().encode(response) {
                    send(WebSocketFrameCodec.encodeServerFrame(.init(opcode: .text, payload: data)), closeAfterSending: false)
                }
                return
            }
            guard webSocketRequestsInFlight < configuration.maximumInFlightWebSocketRequests else {
                let payload = WebSocketFrameCodec.closePayload(code: 1008, reason: "Too many requests")
                send(WebSocketFrameCodec.encodeServerFrame(.init(opcode: .close, payload: payload)), closeAfterSending: true)
                return
            }
            webSocketRequestsInFlight += 1
            Task { [weak self] in
                guard let self else { return }
                guard let principal = try? await self.authenticator.authenticate(bearerToken: bearerToken) else {
                    await self.authenticationFailed("revoked-websocket-token")
                    self.queue.async { [weak self] in self?.rejectRevokedWebSocketCredential() }
                    return
                }
                let context = AutomationRequestContext(
                    principal: principal,
                    transport: .webSocket,
                    remoteAddress: self.remoteAddress,
                    origin: origin
                )
                let response = await self.dispatcher.dispatch(request, context: context)
                let data = response.flatMap { try? JSONEncoder().encode($0) }
                self.queue.async { [weak self] in
                    guard let self else { return }
                    self.webSocketRequestsInFlight = max(self.webSocketRequestsInFlight - 1, 0)
                    if let data {
                        self.send(
                            WebSocketFrameCodec.encodeServerFrame(.init(opcode: .text, payload: data)),
                            closeAfterSending: false
                        )
                    }
                }
            }

        case .ping:
            reauthenticateWebSocket(bearerToken) { [weak self] in
                self?.send(
                    WebSocketFrameCodec.encodeServerFrame(.init(opcode: .pong, payload: frame.payload)),
                    closeAfterSending: false
                )
            }
        case .pong:
            reauthenticateWebSocket(bearerToken) {}
        case .close:
            guard frame.payload.count != 1,
                  frame.payload.count < 3
                    || String(data: frame.payload.dropFirst(2), encoding: .utf8) != nil
            else {
                let payload = WebSocketFrameCodec.closePayload(code: 1002, reason: "Invalid close frame")
                send(WebSocketFrameCodec.encodeServerFrame(.init(opcode: .close, payload: payload)), closeAfterSending: true)
                return
            }
            send(WebSocketFrameCodec.encodeServerFrame(frame), closeAfterSending: true)
        case .binary, .continuation:
            let payload = WebSocketFrameCodec.closePayload(code: 1003, reason: "Text messages only")
            send(WebSocketFrameCodec.encodeServerFrame(.init(opcode: .close, payload: payload)), closeAfterSending: true)
        }
    }

    private func reauthenticateWebSocket(_ bearerToken: String, onSuccess: @escaping @Sendable () -> Void) {
        Task { [weak self] in
            guard let self else { return }
            guard (try? await self.authenticator.authenticate(bearerToken: bearerToken)) != nil else {
                await self.authenticationFailed("revoked-websocket-token")
                self.queue.async { [weak self] in self?.rejectRevokedWebSocketCredential() }
                return
            }
            self.queue.async(execute: onSuccess)
        }
    }

    private func rejectRevokedWebSocketCredential() {
        webSocketRequestsInFlight = max(webSocketRequestsInFlight - 1, 0)
        guard !isClosing, !didClose else { return }
        let payload = WebSocketFrameCodec.closePayload(code: 1008, reason: "Credential revoked")
        send(WebSocketFrameCodec.encodeServerFrame(.init(opcode: .close, payload: payload)), closeAfterSending: true)
    }

    private func sendAndClose(_ response: HTTPResponse) {
        send(response.serialized(), closeAfterSending: true)
    }

    private func send(_ data: Data, closeAfterSending: Bool) {
        guard !didClose else { return }
        if isClosing { return }
        if closeAfterSending { isClosing = true }
        networkConnection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil || closeAfterSending { self.finish() }
        })
    }

    private func finish() {
        guard !didClose else { return }
        didClose = true
        idleGeneration &+= 1
        requestAssemblyGeneration &+= 1
        frameAssemblyGeneration &+= 1
        lifetimeGeneration &+= 1
        mode = .closed
        networkConnection.stateUpdateHandler = nil
        networkConnection.cancel()
        onClose(id)
    }

    private func armIdleTimeout() {
        guard configuration.idleTimeout > 0 else { return }
        idleGeneration &+= 1
        let generation = idleGeneration
        queue.asyncAfter(deadline: .now() + configuration.idleTimeout) { [weak self] in
            guard let self, self.idleGeneration == generation else { return }
            self.finish()
        }
    }

    private func armRequestAssemblyTimeout() {
        guard configuration.requestAssemblyTimeout > 0 else { return }
        requestAssemblyGeneration &+= 1
        let generation = requestAssemblyGeneration
        queue.asyncAfter(deadline: .now() + configuration.requestAssemblyTimeout) { [weak self] in
            guard let self,
                  self.requestAssemblyGeneration == generation,
                  case .http = self.mode else { return }
            self.finish()
        }
    }

    private func armFrameAssemblyTimeout() {
        guard configuration.webSocketFrameAssemblyTimeout > 0 else { return }
        frameAssemblyGeneration &+= 1
        let generation = frameAssemblyGeneration
        queue.asyncAfter(deadline: .now() + configuration.webSocketFrameAssemblyTimeout) { [weak self] in
            guard let self,
                  self.frameAssemblyGeneration == generation,
                  case .webSocket = self.mode,
                  !self.inputBuffer.isEmpty else { return }
            self.finish()
        }
    }

    private func armMaximumConnectionLifetime() {
        guard configuration.maximumConnectionLifetime > 0 else { return }
        lifetimeGeneration &+= 1
        let generation = lifetimeGeneration
        queue.asyncAfter(deadline: .now() + configuration.maximumConnectionLifetime) { [weak self] in
            guard let self, self.lifetimeGeneration == generation else { return }
            self.finish()
        }
    }

    private static func errorResponse(status: Int, reason: String, message: String) -> HTTPResponse {
        (try? HTTPResponse.json(status: status, reason: reason, value: ErrorEnvelope(error: message)))
            ?? HTTPResponse(status: status, reason: reason)
    }

    private static func corsHeaders(_ origin: String?) -> [String: String] {
        guard let origin else { return [:] }
        return ["Access-Control-Allow-Origin": origin, "Vary": "Origin"]
    }
}
