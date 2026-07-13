import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import GargantuaAutomation

final class AutomationTests: XCTestCase, @unchecked Sendable {
    func testJSONValueRoundTripAndExplicitNullID() throws {
        let value: JSONValue = [
            "integer": 42,
            "number": 4.5,
            "bool": true,
            "array": ["a", nil]
        ]
        let data = try JSONEncoder().encode(value)
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: data), value)

        let request = try JSONDecoder().decode(
            JSONRPCRequest.self,
            from: Data(#"{"jsonrpc":"2.0","id":null,"method":"server.status"}"#.utf8)
        )
        XCTAssertEqual(request.id, .null)
    }

    func testBearerParserAndAuthenticatorLifecycle() async throws {
        let token = String(repeating: "a", count: 32)
        let principal = AutomationPrincipal(
            id: "cli-1",
            kind: .commandLine,
            displayName: "CLI",
            scopes: [.profileRead]
        )
        let authenticator = try InMemoryBearerTokenAuthenticator(tokens: [(token, principal)])

        XCTAssertEqual(try BearerAuthorization.token(from: "Bearer \(token)"), token)
        let authenticated = try await authenticator.authenticate(bearerToken: token)
        XCTAssertEqual(authenticated, principal)
        await authenticator.revoke(token: token)
        let revoked = try await authenticator.authenticate(bearerToken: token)
        XCTAssertNil(revoked)
        XCTAssertThrowsError(try BearerAuthorization.token(from: "Basic abc"))
    }

    func testWildcardScopesOnlyMatchTheirNamespace() {
        let principal = AutomationPrincipal(
            id: "agent",
            kind: .mcpAgent,
            displayName: "Agent",
            scopes: ["tab.*", .profileRead]
        )
        XCTAssertTrue(principal.hasScope(.tabRead))
        XCTAssertTrue(principal.hasScope(.tabWrite))
        XCTAssertTrue(principal.hasScope(.profileRead))
        XCTAssertFalse(principal.hasScope(.profileWrite))
        XCTAssertFalse(principal.hasScope(.pageRead))
    }

    func testResourceBoundaryRoundTripsAndExpiryRevokesScopes() throws {
        let boundary = AutomationResourceBoundary(
            profileIDs: ["profile-1"],
            tabIDs: ["tab-1"],
            dataNamespaces: ["com.example.private"],
            workspaceRootIDs: ["workspace-1"],
            workspacePathPrefixes: ["workspace-1": ["Sources", "Tests/Fixtures"]],
            origins: ["https://example.com"],
            expiresAt: Date(timeIntervalSince1970: 1)
        )
        let encoded = try JSONEncoder().encode(boundary)
        XCTAssertEqual(try JSONDecoder().decode(AutomationResourceBoundary.self, from: encoded), boundary)

        let expired = AutomationPrincipal(
            id: "expired-agent",
            kind: .mcpAgent,
            displayName: "Expired",
            scopes: [.all],
            boundary: boundary
        )
        XCTAssertFalse(expired.hasScope(.profileRead))
        XCTAssertFalse(expired.hasAllScopes([.profileRead, .tabRead]))
    }

    func testDispatcherEnforcesScopeAndAudits() async throws {
        let audit = MemoryAutomationAuditSink()
        let handler = ClosureAutomationCommandHandler { command, _ in
            .object(["handled": .string(command.name)])
        }
        let dispatcher = AutomationRPCDispatcher(handler: handler, auditSink: audit)

        let readOnly = AutomationPrincipal(
            id: "read-only",
            kind: .mcpAgent,
            displayName: "Read only",
            scopes: [.tabRead]
        )
        let context = AutomationRequestContext(
            principal: readOnly,
            transport: .mcp,
            remoteAddress: "stdio"
        )
        let denied = await dispatcher.dispatch(
            JSONRPCRequest(id: .integer(1), method: AutomationCommandName.tabOpen),
            context: context
        )
        XCTAssertEqual(denied?.error?.code, JSONRPCErrorObject.forbidden.code)

        let allowed = await dispatcher.dispatch(
            JSONRPCRequest(id: .integer(2), method: AutomationCommandName.tabList),
            context: context
        )
        XCTAssertEqual(allowed?.result?["handled"]?.stringValue, AutomationCommandName.tabList)

        let events = await audit.events()
        XCTAssertEqual(events.map(\.kind), [.authorizationDenied, .commandStarted, .commandCompleted])
    }

    func testUnknownCommandsAreDeniedBeforeHandler() async {
        let handler = ClosureAutomationCommandHandler { _, _ in
            XCTFail("Handler should not receive an unregistered method")
            return .null
        }
        let dispatcher = AutomationRPCDispatcher(handler: handler)
        let principal = AutomationPrincipal(
            id: "root",
            kind: .internalService,
            displayName: "Root",
            scopes: [.all]
        )
        let response = await dispatcher.dispatch(
            JSONRPCRequest(id: .integer(1), method: "unregistered.command"),
            context: .init(principal: principal, transport: .internalCall, remoteAddress: "local")
        )
        XCTAssertEqual(response?.error?.code, JSONRPCErrorObject.methodNotFound.code)
        XCTAssertNil(response?.error?.data)
    }

    func testAuditListingRequiresDedicatedScope() async {
        let policy = StandardAutomationAuthorizationPolicy()
        let requirement = await policy.requirement(for: .init(name: AutomationCommandName.auditList))
        XCTAssertEqual(requirement, .scopes([.auditRead]))

        let handler = ClosureAutomationCommandHandler { _, _ in .array([]) }
        let dispatcher = AutomationRPCDispatcher(handler: handler)
        let ordinaryReader = AutomationPrincipal(
            id: "reader",
            kind: .mcpAgent,
            displayName: "Reader",
            scopes: [.serverRead, .dataRead]
        )
        let denied = await dispatcher.dispatch(
            .init(id: .integer(1), method: AutomationCommandName.auditList),
            context: .init(principal: ordinaryReader, transport: .mcp, remoteAddress: "stdio")
        )
        XCTAssertEqual(denied?.error?.code, JSONRPCErrorObject.forbidden.code)
    }

    func testInvalidOrOversizedMethodIsRejectedWithoutAuditReflection() async {
        let audit = MemoryAutomationAuditSink()
        let handler = ClosureAutomationCommandHandler { _, _ in
            XCTFail("Handler should not receive an invalid method")
            return .null
        }
        let dispatcher = AutomationRPCDispatcher(handler: handler, auditSink: audit)
        let principal = AutomationPrincipal(
            id: "root",
            kind: .internalService,
            displayName: "Root",
            scopes: [.all]
        )
        let oversized = String(repeating: "x", count: 4 * 1_024)
        let response = await dispatcher.dispatch(
            JSONRPCRequest(id: .integer(1), method: oversized),
            context: .init(principal: principal, transport: .internalCall, remoteAddress: "local")
        )
        XCTAssertEqual(response?.error, .invalidRequest)
        let events = await audit.events()
        XCTAssertEqual(events.count, 1)
        XCTAssertNil(events.first?.command)
        XCTAssertEqual(events.first?.metadata["methodBytes"], "4096")
        XCTAssertFalse(String(describing: events.first).contains(oversized))
    }

    func testHTTPParserIsIncrementalAndRejectsOversizedBody() throws {
        let parser = HTTPRequestParser(maximumHeaderBytes: 1_024, maximumBodyBytes: 8)
        let prefix = Data("POST /v1/rpc HTTP/1.1\r\nHost: 127.0.0.1:34837\r\nContent-Length: 2\r\n\r\n{".utf8)
        XCTAssertEqual(try parser.parse(prefix), .incomplete)

        var complete = prefix
        complete.append(Data("}".utf8))
        guard case let .complete(request, consumed) = try parser.parse(complete) else {
            return XCTFail("Expected a complete HTTP request")
        }
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/v1/rpc")
        XCTAssertEqual(request.body, Data("{}".utf8))
        XCTAssertEqual(consumed, complete.count)

        let oversized = Data("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 9\r\n\r\n".utf8)
        XCTAssertThrowsError(try parser.parse(oversized)) { error in
            XCTAssertEqual(error as? HTTPParserError, .bodyTooLarge)
        }
    }

    func testHostAndOriginPolicyBlocksDNSRebinding() throws {
        let policy = HostOriginPolicy(allowedOrigins: ["gargantua://app"])
        let allowed = HTTPRequest(
            method: "POST",
            target: "/v1/rpc",
            version: "HTTP/1.1",
            headers: ["Host": "localhost:34837", "Origin": "gargantua://app"],
            body: Data()
        )
        XCTAssertNoThrow(try policy.validate(allowed, expectedPort: 34_837))

        let rebound = HTTPRequest(
            method: "POST",
            target: "/v1/rpc",
            version: "HTTP/1.1",
            headers: ["Host": "attacker.example:34837", "Origin": "gargantua://app"],
            body: Data()
        )
        XCTAssertThrowsError(try policy.validate(rebound, expectedPort: 34_837))

        let webOrigin = HTTPRequest(
            method: "POST",
            target: "/v1/rpc",
            version: "HTTP/1.1",
            headers: ["Host": "127.0.0.1:34837", "Origin": "https://attacker.example"],
            body: Data()
        )
        XCTAssertThrowsError(try policy.validate(webOrigin, expectedPort: 34_837))
    }

    func testRFC6455HandshakeVector() throws {
        XCTAssertEqual(
            WebSocketHandshake.acceptValue(for: "dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        )
        let request = HTTPRequest(
            method: "GET",
            target: "/v1/ws",
            version: "HTTP/1.1",
            headers: [
                "Upgrade": "websocket",
                "Connection": "keep-alive, Upgrade",
                "Sec-WebSocket-Version": "13",
                "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ=="
            ],
            body: Data()
        )
        let response = try WebSocketHandshake.response(for: request)
        XCTAssertEqual(response.status, 101)
        XCTAssertEqual(response.headers["Sec-WebSocket-Accept"], "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    }

    func testWebSocketMaskedTextFrameDecode() throws {
        let payload = Array("hello".utf8)
        let mask: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]
        var encoded = Data([0x81, 0x80 | UInt8(payload.count)])
        encoded.append(contentsOf: mask)
        encoded.append(contentsOf: payload.enumerated().map { $0.element ^ mask[$0.offset % 4] })

        guard case let .complete(frame, consumed) = try WebSocketFrameCodec.decodeClientFrame(from: encoded) else {
            return XCTFail("Expected complete frame")
        }
        XCTAssertEqual(frame.opcode, .text)
        XCTAssertEqual(String(data: frame.payload, encoding: .utf8), "hello")
        XCTAssertEqual(consumed, encoded.count)

        let serverFrame = WebSocketFrameCodec.encodeServerFrame(.init(opcode: .text, payload: Data("ok".utf8)))
        XCTAssertEqual([UInt8](serverFrame), [0x81, 0x02, 0x6F, 0x6B])
    }

    func testLiveServerRoutesAuthorizedLocalRequest() async throws {
        let token = String(repeating: "z", count: 32)
        let principal = AutomationPrincipal(
            id: "integration-cli",
            kind: .commandLine,
            displayName: "Integration CLI",
            scopes: [.serverRead]
        )
        let authenticator = try InMemoryBearerTokenAuthenticator(tokens: [(token, principal)])
        let handler = ClosureAutomationCommandHandler { command, _ in
            XCTAssertEqual(command.name, AutomationCommandName.serverStatus)
            return .object(["state": .string("ready")])
        }
        let audit = MemoryAutomationAuditSink()
        let dispatcher = AutomationRPCDispatcher(handler: handler, auditSink: audit)
        let server = LocalAutomationServer(
            configuration: .init(port: 0),
            authenticator: authenticator,
            dispatcher: dispatcher,
            auditSink: audit
        )
        let endpoint = try await server.start()
        do {
            let client = LocalAutomationAPIClient(configuration: try .init(
                endpoint: endpoint.url,
                bearerToken: token
            ))
            let result = try await client.call(method: AutomationCommandName.serverStatus)
            XCTAssertEqual(result["state"]?.stringValue, "ready")
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testWebSocketReauthenticatesAfterTokenRevocation() async throws {
        let token = String(repeating: "w", count: 32)
        let principal = AutomationPrincipal(
            id: "websocket-client",
            kind: .commandLine,
            displayName: "WebSocket client",
            scopes: [.serverRead]
        )
        let authenticator = try InMemoryBearerTokenAuthenticator(tokens: [(token, principal)])
        let calls = HandlerInvocationCounter()
        let dispatcher = AutomationRPCDispatcher(handler: ClosureAutomationCommandHandler { _, _ in
            await calls.increment()
            return .object(["state": .string("ready")])
        })
        let server = LocalAutomationServer(
            configuration: .init(port: 0),
            authenticator: authenticator,
            dispatcher: dispatcher
        )
        let endpoint = try await server.start()
        let session = URLSession(configuration: .ephemeral)
        var request = URLRequest(url: endpoint.url.appendingPathComponent("v1/ws"))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let socket = session.webSocketTask(with: request)
        socket.resume()
        defer {
            socket.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }
        do {
            let rpc = JSONRPCRequest(id: .integer(1), method: AutomationCommandName.serverStatus)
            let encoded = try JSONEncoder().encode(rpc)
            let message = try XCTUnwrap(String(data: encoded, encoding: .utf8))
            try await socket.send(.string(message))
            _ = try await receive(from: socket, timeout: .seconds(3))
            let callsBeforeRevocation = await calls.value()
            XCTAssertEqual(callsBeforeRevocation, 1)

            await authenticator.revoke(token: token)
            do {
                try await socket.send(.string(message))
                _ = try await receive(from: socket, timeout: .seconds(3))
                XCTFail("A revoked WebSocket credential must close the connection")
            } catch {
                // The server sends RFC 6455 close code 1008, surfaced by URLSession as a receive error.
            }
            let callsAfterRevocation = await calls.value()
            XCTAssertEqual(callsAfterRevocation, 1)
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testDiscoveryRecordIsOwnerOnlyAndRemovedOnlyByItsInstance() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GargantuaDiscoveryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let discoveryURL = root.appendingPathComponent("automation.json")
        let instanceID = UUID()
        let record = LocalAutomationDiscoveryRecord(
            instanceID: instanceID,
            endpoint: try XCTUnwrap(URL(string: "http://127.0.0.1:38437")),
            startedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        try LocalAutomationDiscovery.write(record, to: discoveryURL)
        XCTAssertEqual(try LocalAutomationDiscovery.load(from: discoveryURL), record)
        let attributes = try FileManager.default.attributesOfItem(atPath: discoveryURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        LocalAutomationDiscovery.remove(ifOwnedBy: UUID(), from: discoveryURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: discoveryURL.path))
        LocalAutomationDiscovery.remove(ifOwnedBy: instanceID, from: discoveryURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: discoveryURL.path))
    }

    func testDiscoveryRejectsInsecureInvalidAndStaleRecords() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GargantuaDiscoveryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:38437"))

        let insecureURL = root.appendingPathComponent("insecure.json")
        try LocalAutomationDiscovery.write(.init(instanceID: UUID(), endpoint: endpoint), to: insecureURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: insecureURL.path)
        XCTAssertThrowsError(try LocalAutomationDiscovery.load(from: insecureURL)) { error in
            guard case LocalAutomationDiscoveryError.insecure = error else {
                return XCTFail("Expected insecure discovery error, got \(error)")
            }
        }

        let invalidURL = root.appendingPathComponent("invalid.json")
        let remoteEndpoint = try XCTUnwrap(URL(string: "http://example.com:38437"))
        try LocalAutomationDiscovery.write(.init(instanceID: UUID(), endpoint: remoteEndpoint), to: invalidURL)
        XCTAssertThrowsError(try LocalAutomationDiscovery.load(from: invalidURL)) { error in
            guard case LocalAutomationDiscoveryError.invalid = error else {
                return XCTFail("Expected invalid discovery error, got \(error)")
            }
        }

        let staleURL = root.appendingPathComponent("stale.json")
        try LocalAutomationDiscovery.write(
            .init(instanceID: UUID(), processID: Int32.max, endpoint: endpoint),
            to: staleURL
        )
        XCTAssertThrowsError(try LocalAutomationDiscovery.load(from: staleURL)) { error in
            guard case LocalAutomationDiscoveryError.stale = error else {
                return XCTFail("Expected stale discovery error, got \(error)")
            }
        }

        let targetURL = root.appendingPathComponent("target.json")
        try LocalAutomationDiscovery.write(.init(instanceID: UUID(), endpoint: endpoint), to: targetURL)
        let symlinkURL = root.appendingPathComponent("symlink.json")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: targetURL)
        XCTAssertThrowsError(try LocalAutomationDiscovery.load(from: symlinkURL)) { error in
            guard case LocalAutomationDiscoveryError.insecure = error else {
                return XCTFail("Expected insecure symlink error, got \(error)")
            }
        }
    }

    func testLiveServerRequiresMatchingInstanceIdentity() async throws {
        let token = String(repeating: "i", count: 32)
        let instanceID = UUID()
        let principal = AutomationPrincipal(
            id: "instance-client",
            kind: .commandLine,
            displayName: "Instance client",
            scopes: [.serverRead]
        )
        let authenticator = try InMemoryBearerTokenAuthenticator(tokens: [(token, principal)])
        let dispatcher = AutomationRPCDispatcher(handler: ClosureAutomationCommandHandler { _, _ in
            .object(["state": .string("ready")])
        })
        let server = LocalAutomationServer(
            configuration: .init(port: 0, requiredInstanceID: instanceID),
            authenticator: authenticator,
            dispatcher: dispatcher
        )
        let endpoint = try await server.start()
        do {
            let missingIdentity = LocalAutomationAPIClient(configuration: try .init(
                endpoint: endpoint.url,
                bearerToken: token
            ))
            do {
                _ = try await missingIdentity.call(method: AutomationCommandName.serverStatus)
                XCTFail("A request without the instance identity must be rejected")
            } catch let error as AutomationAPIClientError {
                guard case .httpFailure(status: 403, _) = error else {
                    throw error
                }
            }

            let wrongIdentity = LocalAutomationAPIClient(configuration: try .init(
                endpoint: endpoint.url,
                bearerToken: token,
                expectedInstanceID: UUID()
            ))
            do {
                _ = try await wrongIdentity.call(method: AutomationCommandName.serverStatus)
                XCTFail("A request for another instance must be rejected")
            } catch let error as AutomationAPIClientError {
                guard case .httpFailure(status: 403, _) = error else {
                    throw error
                }
            }

            let matchingIdentity = LocalAutomationAPIClient(configuration: try .init(
                endpoint: endpoint.url,
                bearerToken: token,
                expectedInstanceID: instanceID
            ))
            let result = try await matchingIdentity.call(method: AutomationCommandName.serverStatus)
            XCTAssertEqual(result["state"]?.stringValue, "ready")
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    private func receive(
        from socket: URLSessionWebSocketTask,
        timeout: Duration
    ) async throws -> URLSessionWebSocketTask.Message {
        try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
            group.addTask { try await socket.receive() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw WebSocketTestError.timeout
            }
            guard let result = try await group.next() else { throw WebSocketTestError.timeout }
            group.cancelAll()
            return result
        }
    }
}

private actor HandlerInvocationCounter {
    private var count = 0
    func increment() { count += 1 }
    func value() -> Int { count }
}

private enum WebSocketTestError: Error {
    case timeout
}
