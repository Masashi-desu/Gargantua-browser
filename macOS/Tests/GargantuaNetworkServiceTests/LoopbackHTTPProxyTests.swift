import Foundation
import Network
import Testing
@testable import GargantuaNetworkService

@Suite("Loopback HTTP proxy", .serialized)
struct LoopbackHTTPProxyTests {
    @Test("start binds loopback and rotates its credential after stop")
    func lifecycle() async throws {
        let fixture = try makeServiceFixture()
        defer { fixture.remove() }
        let proxy = LoopbackHTTPProxy(networkService: fixture.service, profilePartition: "profile-a")

        let first = try await proxy.start()
        #expect(first.host == "127.0.0.1")
        #expect(first.port != 0)
        #expect(first.bearerToken.count >= 40)
        #expect(first.username == "gargantua")
        #expect(first.password == first.bearerToken)
        #expect(first.proxyUsername == "gargantua")
        #expect(first.proxyPassword == first.bearerToken)
        #expect(await proxy.endpoint() == first)

        await proxy.stop()
        #expect(await proxy.endpoint() == nil)

        let second = try await proxy.start()
        #expect(second.bearerToken != first.bearerToken)
        await proxy.stop()
    }

    @Test("absolute-form HTTP is authenticated, sanitized, and profile-partition cached")
    func authenticatedCachedHTTP() async throws {
        StubURLProtocol.recorder.reset()
        let fixture = try makeServiceFixture()
        defer { fixture.remove() }
        let proxyA = LoopbackHTTPProxy(networkService: fixture.service, profilePartition: "profile-a")
        let endpointA = try await proxyA.start()
        defer { Task { await proxyA.stop() } }

        let requestA = """
        GET http://example.test/resource HTTP/1.1\r
        Host: example.test\r
        Proxy-Authorization: \(endpointA.proxyAuthorizationHeader)\r
        Connection: keep-alive, X-Remove-Me\r
        X-Remove-Me: secret\r
        Accept: text/plain\r
        \r

        """
        let first = try await exchange(requestA, through: endpointA)
        let second = try await exchange(requestA, through: endpointA)

        #expect(first.statusCode == 200)
        #expect(first.body == Data("origin-body".utf8))
        #expect(second.statusCode == 200)
        #expect(second.body == first.body)
        #expect(StubURLProtocol.recorder.requestCount == 1)
        let originHeaders = try #require(StubURLProtocol.recorder.lastHeaders)
        #expect(header("Proxy-Authorization", in: originHeaders) == nil)
        #expect(header("Connection", in: originHeaders) == nil)
        #expect(header("X-Remove-Me", in: originHeaders) == nil)
        #expect(header("X-Origin-Hop", in: first.headers) == nil)
        #expect(header("Connection", in: first.headers)?.lowercased() == "close")

        let proxyB = LoopbackHTTPProxy(networkService: fixture.service, profilePartition: "profile-b")
        let endpointB = try await proxyB.start()
        defer { Task { await proxyB.stop() } }
        let requestB = requestA.replacingOccurrences(
            of: endpointA.proxyAuthorizationHeader,
            with: endpointB.basicProxyAuthorizationHeader
        )
        let third = try await exchange(requestB, through: endpointB)
        #expect(third.statusCode == 200)
        #expect(StubURLProtocol.recorder.requestCount == 2)
    }

    @Test("invalid credentials, mismatched Host, and oversized bodies are rejected")
    func requestGuards() async throws {
        StubURLProtocol.recorder.reset()
        let fixture = try makeServiceFixture()
        defer { fixture.remove() }
        var configuration = LoopbackHTTPProxy.Configuration(maximumRequestBodyBytes: 4)
        configuration.headerTimeout = 2
        let proxy = LoopbackHTTPProxy(
            networkService: fixture.service,
            profilePartition: "profile-a",
            configuration: configuration
        )
        let endpoint = try await proxy.start()
        defer { Task { await proxy.stop() } }

        let unauthorized = try await exchange(
            "GET http://example.test/ HTTP/1.1\r\nHost: example.test\r\nProxy-Authorization: Bearer wrong\r\n\r\n",
            through: endpoint
        )
        #expect(unauthorized.statusCode == 407)
        let challenge = header("Proxy-Authenticate", in: unauthorized.headers) ?? ""
        #expect(challenge.contains("Basic"))
        #expect(!challenge.contains("Bearer"))

        let mismatchedHost = try await exchange(
            "GET http://example.test/ HTTP/1.1\r\nHost: attacker.test\r\nProxy-Authorization: \(endpoint.proxyAuthorizationHeader)\r\n\r\n",
            through: endpoint
        )
        #expect(mismatchedHost.statusCode == 400)

        let tooLarge = try await exchange(
            "POST http://example.test/upload HTTP/1.1\r\nHost: example.test\r\nProxy-Authorization: \(endpoint.proxyAuthorizationHeader)\r\nContent-Length: 5\r\n\r\n12345",
            through: endpoint
        )
        #expect(tooLarge.statusCode == 413)

        let nonOpaqueHTTPS = try await exchange(
            "GET https://example.test/ HTTP/1.1\r\nHost: example.test\r\nProxy-Authorization: \(endpoint.proxyAuthorizationHeader)\r\n\r\n",
            through: endpoint
        )
        #expect(nonOpaqueHTTPS.statusCode == 400)
        #expect(StubURLProtocol.recorder.requestCount == 0)
    }

    @Test("CONNECT is an opaque byte tunnel and does not enter NetworkService")
    func connectTunnel() async throws {
        StubURLProtocol.recorder.reset()
        let echo = try await LoopbackEchoServer.start()
        defer { echo.stop() }
        let fixture = try makeServiceFixture()
        defer { fixture.remove() }
        let configuration = LoopbackHTTPProxy.Configuration(
            tunnelConnectTimeout: 2,
            tunnelIdleTimeout: 2,
            permittedConnectPorts: [echo.port]
        )
        let proxy = LoopbackHTTPProxy(
            networkService: fixture.service,
            profilePartition: "profile-a",
            configuration: configuration
        )
        let endpoint = try await proxy.start()
        defer { Task { await proxy.stop() } }

        let client = try await RawProxyClient.connect(to: endpoint)
        defer { client.stop() }
        try await client.send(Data("""
        CONNECT 127.0.0.1:\(echo.port) HTTP/1.1\r
        Host: 127.0.0.1:\(echo.port)\r
        Proxy-Authorization: \(endpoint.basicProxyAuthorizationHeader)\r
        \r

        """.utf8))
        let established = try await client.readHeader()
        #expect(String(decoding: established.header, as: UTF8.self).hasPrefix("HTTP/1.1 200 Connection Established"))

        let opaqueBytes = Data([0x16, 0x03, 0x03, 0x00, 0x04, 0xde, 0xad, 0xbe, 0xef])
        try await client.send(opaqueBytes)
        let echoed = try await client.readExactly(opaqueBytes.count)
        #expect(echoed == opaqueBytes)
        #expect(StubURLProtocol.recorder.requestCount == 0)
    }

    private struct ServiceFixture {
        let service: NetworkService
        let root: URL

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeServiceFixture() throws -> ServiceFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gargantua-proxy-tests-\(UUID().uuidString)")
        let cache = try SharedHTTPCache(root: root)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        return ServiceFixture(service: NetworkService(cache: cache, session: session), root: root)
    }

    private func exchange(
        _ request: String,
        through endpoint: LoopbackHTTPProxy.Endpoint
    ) async throws -> ParsedResponse {
        let client = try await RawProxyClient.connect(to: endpoint)
        defer { client.stop() }
        try await client.send(Data(request.utf8), final: true)
        return try ParsedResponse(data: await client.readToEnd())
    }

    private func header(_ name: String, in headers: [String: String]) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    static let recorder = RequestRecorder()

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.recorder.record(request)
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: 200,
                  httpVersion: "HTTP/1.1",
                  headerFields: [
                      "Cache-Control": "max-age=600",
                      "Connection": "X-Origin-Hop",
                      "X-Origin-Hop": "remove-this",
                      "X-Origin": "kept",
                  ]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("origin-body".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.count
    }

    var lastHeaders: [String: String]? {
        lock.lock()
        defer { lock.unlock() }
        return requests.last?.allHTTPHeaderFields
    }

    func record(_ request: URLRequest) {
        lock.lock()
        requests.append(request)
        lock.unlock()
    }

    func reset() {
        lock.lock()
        requests.removeAll()
        lock.unlock()
    }
}

private struct ParsedResponse {
    let statusCode: Int
    let headers: [String: String]
    let body: Data

    init(data: Data) throws {
        let delimiter = Data("\r\n\r\n".utf8)
        let range = try #require(data.range(of: delimiter))
        let head = String(decoding: data[..<range.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let statusParts = try #require(lines.first?.split(separator: " "))
        statusCode = try #require(Int(statusParts[1]))
        var parsedHeaders: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon])
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            parsedHeaders[name] = value
        }
        headers = parsedHeaders
        body = Data(data[range.upperBound...])
    }
}

private actor RawProxyClient {
    enum ClientError: Error {
        case failed(String)
        case closed
    }

    struct HeaderResult {
        let header: Data
    }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "dev.gargantua.tests.proxy-client")
    private var buffered = Data()

    private init(connection: NWConnection) {
        self.connection = connection
    }

    static func connect(to endpoint: LoopbackHTTPProxy.Endpoint) async throws -> RawProxyClient {
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else { throw ClientError.closed }
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: .tcp)
        let client = RawProxyClient(connection: connection)
        try await client.start()
        return client
    }

    private func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    self.connection.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    self.connection.stateUpdateHandler = nil
                    continuation.resume(throwing: ClientError.failed(String(describing: error)))
                case .setup, .waiting, .preparing, .cancelled:
                    break
                @unknown default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func send(_ data: Data, final: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(
                content: data,
                contentContext: final ? .finalMessage : .defaultMessage,
                isComplete: true,
                completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: ClientError.failed(String(describing: error)))
                    } else {
                        continuation.resume()
                    }
                }
            )
        }
    }

    func readHeader() async throws -> HeaderResult {
        let delimiter = Data("\r\n\r\n".utf8)
        while true {
            if let range = buffered.range(of: delimiter) {
                let header = Data(buffered[..<range.lowerBound])
                buffered = Data(buffered[range.upperBound...])
                return HeaderResult(header: header)
            }
            let received = try await receive()
            buffered.append(received.data)
            if received.complete { throw ClientError.closed }
        }
    }

    func readExactly(_ count: Int) async throws -> Data {
        while buffered.count < count {
            let received = try await receive()
            buffered.append(received.data)
            if received.complete, buffered.count < count { throw ClientError.closed }
        }
        let result = Data(buffered.prefix(count))
        buffered.removeFirst(count)
        return result
    }

    func readToEnd() async -> Data {
        while true {
            do {
                let received = try await receive()
                buffered.append(received.data)
                if received.complete { return buffered }
            } catch {
                return buffered
            }
        }
    }

    private func receive() async throws -> (data: Data, complete: Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1_024) { data, _, complete, error in
                if let error {
                    continuation.resume(throwing: ClientError.failed(String(describing: error)))
                } else {
                    continuation.resume(returning: (data ?? Data(), complete))
                }
            }
        }
    }

    nonisolated func stop() {
        connection.cancel()
    }
}

private final class LoopbackEchoServer: @unchecked Sendable {
    enum ServerError: Error {
        case failed(String)
        case unavailablePort
    }

    let port: UInt16
    private let listener: NWListener
    private let queue: DispatchQueue

    private init(listener: NWListener, port: UInt16, queue: DispatchQueue) {
        self.listener = listener
        self.port = port
        self.queue = queue
    }

    static func start() async throws -> LoopbackEchoServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.acceptLocalOnly = true
        let listener = try NWListener(using: parameters, on: .any)
        let queue = DispatchQueue(label: "dev.gargantua.tests.echo")
        let server = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<LoopbackEchoServer, Error>) in
            listener.newConnectionHandler = { connection in
                echo(connection, queue: queue)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard let port = listener.port?.rawValue else {
                        continuation.resume(throwing: ServerError.unavailablePort)
                        return
                    }
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: LoopbackEchoServer(listener: listener, port: port, queue: queue))
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: ServerError.failed(String(describing: error)))
                case .setup, .waiting, .cancelled:
                    break
                @unknown default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        return server
    }

    func stop() {
        listener.cancel()
    }

    private static func echo(_ connection: NWConnection, queue: DispatchQueue) {
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                pump(connection)
            case .failed, .cancelled:
                connection.cancel()
            case .setup, .waiting, .preparing:
                break
            @unknown default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private static func pump(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1_024) { data, _, complete, error in
            if let data, !data.isEmpty {
                connection.send(content: data, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { sendError in
                    if sendError == nil, error == nil, !complete {
                        pump(connection)
                    } else {
                        connection.cancel()
                    }
                })
            } else if error == nil, !complete {
                pump(connection)
            } else {
                connection.cancel()
            }
        }
    }
}
