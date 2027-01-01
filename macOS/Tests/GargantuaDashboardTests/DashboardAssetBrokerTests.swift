import Darwin
import Foundation
import GargantuaCore
import Testing
@testable import GargantuaDashboard

@Suite("Profile dashboard asset broker")
struct DashboardAssetBrokerTests {
    @Test("configuration limits dashboard connection fan-out by default")
    func safeConfigurationDefaults() {
        let configuration = DashboardAssetBroker.Configuration()
        #expect(configuration.maximumConnections == 8)
        #expect(configuration.requestAssemblyTimeout == 10)
    }

    @Test("logical and physical dashboard URLs round-trip without persisting transport authority")
    func transportMapping() throws {
        let profileID = ProfileID()
        let token = String(repeating: "ab", count: 32)
        let transport = try DashboardTransport(
            profileID: profileID,
            port: 48_321,
            capabilityToken: token,
            entryPoint: "pages/index.html"
        )
        let logical = try #require(URL(
            string: "gargantua-dashboard://\(profileID.description)/pages/index.html?theme=dark#top"
        ))
        let physical = try transport.physicalURL(for: logical)
        #expect(physical.scheme == "http")
        #expect(physical.host == "127.0.0.1")
        #expect(physical.port == 48_321)
        #expect(physical.path(percentEncoded: true).hasPrefix("/_gargantua/dashboard/\(token)/"))
        #expect(try transport.logicalURL(for: physical) == logical)
        #expect(transport.logicalEntryURL.absoluteString ==
            "gargantua-dashboard://\(profileID.description)/pages/index.html")

        let otherProfile = ProfileID()
        let wrongLogical = try #require(URL(
            string: "gargantua-dashboard://\(otherProfile.description)/pages/index.html"
        ))
        #expect(throws: DashboardTransportError.invalidLogicalURL) {
            try transport.physicalURL(for: wrongLogical)
        }
        let wrongPhysical = try #require(URL(
            string: "http://127.0.0.1:48321/_gargantua/dashboard/\(String(repeating: "cd", count: 32))/index.html"
        ))
        #expect(throws: DashboardTransportError.invalidPhysicalURL) {
            try transport.logicalURL(for: wrongPhysical)
        }
        let traversal = try #require(URL(
            string: "gargantua-dashboard://\(profileID.description)/%2e%2e/secret"
        ))
        #expect(throws: DashboardTransportError.invalidPath) {
            try transport.physicalURL(for: traversal)
        }
    }

    @Test("GET serves the configured entry point with restrictive security headers")
    func getEntryPointAndHeaders() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("<html><body>custom</body></html>".utf8)
            .write(to: root.appendingPathComponent("home.html"))
        try Data("body { color: blue; }".utf8)
            .write(to: root.appendingPathComponent("style.css"))

        try await withBroker(root: root, entryPoint: "home.html") { _, transport in
            let rootTarget = transport.physicalPathPrefix + "/"
            let response = try parsedResponse(try rawRequest(
                port: transport.port,
                request: request(method: "GET", target: rootTarget, port: transport.port)
            ))
            #expect(response.status == 200)
            #expect(String(data: response.body, encoding: .utf8) == "<html><body>custom</body></html>")
            #expect(response.headers["content-type"] == "text/html; charset=utf-8")
            #expect(response.headers["cache-control"] == "no-store")
            #expect(response.headers["referrer-policy"] == "no-referrer")
            #expect(response.headers["x-dns-prefetch-control"] == "off")
            #expect(response.headers["x-content-type-options"] == "nosniff")
            #expect(response.headers["cross-origin-resource-policy"] == "same-origin")
            #expect(response.headers["x-frame-options"] == "DENY")
            #expect(response.headers["permissions-policy"]?.contains("camera=()") == true)
            #expect(response.headers["content-security-policy"]?.contains("connect-src 'none'") == true)
            #expect(response.headers["content-security-policy"]?.contains(
                "script-src 'self' 'unsafe-inline'"
            ) == true)
            #expect(response.headers["content-security-policy"]?.contains("frame-ancestors 'none'") == true)
            #expect(response.headers["content-security-policy"]?.contains(
                "sandbox allow-scripts allow-same-origin"
            ) == true)
            #expect(response.headers["access-control-allow-origin"] == nil)
        }
    }

    @Test("only the unchanged starter receives the profile palette; canonical assets are never rewritten")
    func starterAppearance() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = ["index.html": "starter", "dashboard.css": "body {}", "dashboard.js": "const init = 1;"]
        for (name, source) in assets { try Data(source.utf8).write(to: root.appendingPathComponent(name)) }
        try await withBroker(root: root) { broker, transport in
            func getCSS(_ method: String = "GET") throws -> ParsedHTTPResponse {
                try parsedResponse(rawRequest(
                    port: transport.port,
                    request: request(method: method, target: transport.physicalPathPrefix + "/dashboard.css",
                                     port: transport.port)
                ))
            }
            func apply(_ color: String) async -> Bool {
                await broker.setStarterStylesheet(.init(html: Data("starter".utf8),
                    script: Data("const init = 1;".utf8), css: Data("body {}".utf8),
                    addition: Data("body { color: \(color); }".utf8)))
            }
            #expect(try getCSS().body == Data("body {}".utf8))
            #expect(await apply("black"))
            let combined = try getCSS().body
            #expect(combined == Data("body {}body { color: black; }".utf8))
            #expect(try getCSS("HEAD").headers["content-length"] == String(combined.count))
            #expect(await apply("white"))
            #expect(try getCSS().body == Data("body {}body { color: white; }".utf8))
            for (name, source) in assets {
                let url = root.appendingPathComponent(name)
                #expect(try Data(contentsOf: url) == Data(source.utf8))
                try Data("custom".utf8).write(to: url, options: .atomic)
                let expected = name == "dashboard.css" ? "custom" : "body {}"
                #expect(try getCSS().body == Data(expected.utf8))
                #expect(await apply("black") == false)
                try Data(source.utf8).write(to: url, options: .atomic)
            }
        }
    }

    @Test("broker reads the canonical asset again after an in-place edit")
    func canonicalAssetEditsAreServedWithoutRestartingBroker() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let entryPoint = root.appendingPathComponent("index.html")
        try Data("<html>before</html>".utf8).write(to: entryPoint)

        try await withBroker(root: root) { _, transport in
            let target = transport.physicalPathPrefix + "/index.html"
            let initial = try parsedResponse(try rawRequest(
                port: transport.port,
                request: request(method: "GET", target: target, port: transport.port)
            ))
            #expect(String(data: initial.body, encoding: .utf8) == "<html>before</html>")

            try Data("<html>after</html>".utf8).write(to: entryPoint, options: .atomic)
            let updated = try parsedResponse(try rawRequest(
                port: transport.port,
                request: request(method: "GET", target: target, port: transport.port)
            ))
            #expect(String(data: updated.body, encoding: .utf8) == "<html>after</html>")
        }
    }

    @Test("asset monitor reports recursive editor saves")
    func assetMonitorReportsRecursiveChanges() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("styles", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let stylesheet = nested.appendingPathComponent("theme.css")
        try Data("body { color: blue; }".utf8).write(to: stylesheet)

        let recorder = DashboardChangeRecorder()
        let monitor = DashboardAssetChangeMonitor(root: root, latency: 0.05) {
            Task { await recorder.record() }
        }
        #expect(monitor.start())
        defer { monitor.stop() }

        try await Task.sleep(for: .milliseconds(150))
        try Data("body { color: green; }".utf8).write(to: stylesheet, options: .atomic)
        var detected = false
        for _ in 0..<40 {
            if await recorder.count > 0 {
                detected = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(detected)
    }

    @Test("HEAD returns GET metadata without an asset body")
    func headRequest() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = Data("console.log('dashboard')".utf8)
        try contents.write(to: root.appendingPathComponent("dashboard.js"))

        try await withBroker(root: root) { _, transport in
            let url = try transport.physicalURL(for: URL(
                string: "gargantua-dashboard://\(transport.profileID.description)/dashboard.js"
            )!)
            let response = try parsedResponse(try rawRequest(
                port: transport.port,
                request: request(
                    method: "HEAD",
                    target: url.path(percentEncoded: true),
                    port: transport.port
                )
            ))
            #expect(response.status == 200)
            #expect(response.body.isEmpty)
            #expect(response.headers["content-length"] == String(contents.count))
            #expect(response.headers["content-type"] == "text/javascript; charset=utf-8")
        }
    }

    @Test("wrong token, Host, Origin, method, and traversal requests fail closed")
    func requestBoundary() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("ok".utf8).write(to: root.appendingPathComponent("index.html"))
        let outside = root.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("secret".utf8).write(to: outside)

        try await withBroker(root: root) { _, transport in
            let wrongToken = String(repeating: "0", count: 64)
            let wrongTokenTarget = DashboardTransport.pathPrefix + "/" + wrongToken + "/index.html"
            let wrongTokenStatus = try status(try rawRequest(
                port: transport.port,
                request: request(method: "GET", target: wrongTokenTarget, port: transport.port)
            ))
            #expect(wrongTokenStatus == 404)

            let wrongHostStatus = try status(try rawRequest(
                port: transport.port,
                request: request(
                    method: "GET",
                    target: transport.physicalPathPrefix + "/index.html",
                    port: transport.port,
                    host: "localhost:\(transport.port)"
                )
            ))
            #expect(wrongHostStatus == 403)

            let wrongOriginStatus = try status(try rawRequest(
                port: transport.port,
                request: request(
                    method: "GET",
                    target: transport.physicalPathPrefix + "/index.html",
                    port: transport.port,
                    extraHeaders: ["Origin": "https://attacker.example"]
                )
            ))
            #expect(wrongOriginStatus == 403)

            let wrongMethodStatus = try status(try rawRequest(
                port: transport.port,
                request: request(
                    method: "POST",
                    target: transport.physicalPathPrefix + "/index.html",
                    port: transport.port
                )
            ))
            #expect(wrongMethodStatus == 405)

            let traversalTarget = transport.physicalPathPrefix + "/%2e%2e/" + outside.lastPathComponent
            let traversalStatus = try status(try rawRequest(
                port: transport.port,
                request: request(method: "GET", target: traversalTarget, port: transport.port)
            ))
            #expect(traversalStatus == 404)
            let encodedSlash = transport.physicalPathPrefix + "/nested%2fsecret.html"
            let encodedSlashStatus = try status(try rawRequest(
                port: transport.port,
                request: request(method: "GET", target: encodedSlash, port: transport.port)
            ))
            #expect(encodedSlashStatus == 404)
        }
    }

    @Test("final and intermediate symbolic links and assets over 16 MiB are not served")
    func fileBoundary() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("entry".utf8).write(to: root.appendingPathComponent("index.html"))
        let regular = root.appendingPathComponent("regular.txt")
        try Data("linked".utf8).write(to: regular)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("link.txt"),
            withDestinationURL: regular
        )
        let outsideDirectory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: outsideDirectory) }
        try Data("outside".utf8).write(to: outsideDirectory.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("linked-directory"),
            withDestinationURL: outsideDirectory
        )
        let oversized = root.appendingPathComponent("oversized.bin")
        #expect(FileManager.default.createFile(atPath: oversized.path, contents: Data()))
        let handle = try FileHandle(forWritingTo: oversized)
        try handle.truncate(atOffset: UInt64(16 * 1_024 * 1_024 + 1))
        try handle.close()

        try await withBroker(root: root) { _, transport in
            let symlinkStatus = try status(try rawRequest(
                port: transport.port,
                request: request(
                    method: "GET",
                    target: transport.physicalPathPrefix + "/link.txt",
                    port: transport.port
                )
            ))
            #expect(symlinkStatus == 404)
            let intermediateSymlinkStatus = try status(try rawRequest(
                port: transport.port,
                request: request(
                    method: "GET",
                    target: transport.physicalPathPrefix + "/linked-directory/secret.txt",
                    port: transport.port
                )
            ))
            #expect(intermediateSymlinkStatus == 404)
            let oversizedStatus = try status(try rawRequest(
                port: transport.port,
                request: request(
                    method: "GET",
                    target: transport.physicalPathPrefix + "/oversized.bin",
                    port: transport.port
                )
            ))
            #expect(oversizedStatus == 413)
        }
    }

    @Test("asset lookup remains rooted in the directory opened at broker start")
    func pinnedRootDirectory() async throws {
        let root = try temporaryDirectory()
        let movedRoot = root.deletingLastPathComponent()
            .appendingPathComponent("GargantuaDashboardPinned-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: movedRoot)
        }
        try Data("original".utf8).write(to: root.appendingPathComponent("index.html"))

        try await withBroker(root: root) { _, transport in
            try FileManager.default.moveItem(at: root, to: movedRoot)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("replacement".utf8).write(to: root.appendingPathComponent("index.html"))

            let response = try parsedResponse(try rawRequest(
                port: transport.port,
                request: request(
                    method: "GET",
                    target: transport.physicalPathPrefix + "/index.html",
                    port: transport.port
                )
            ))
            #expect(response.status == 200)
            #expect(String(data: response.body, encoding: .utf8) == "original")
        }
    }

    @Test("partial requests are disconnected after the assembly deadline")
    func partialRequestTimeout() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("entry".utf8).write(to: root.appendingPathComponent("index.html"))
        let configuration = DashboardAssetBroker.Configuration(requestAssemblyTimeout: 0.1)

        try await withBroker(root: root, configuration: configuration) { _, transport in
            let partialRequest = "GET \(transport.physicalPathPrefix)/index.html HTTP/1.1\r\nHost: 127.0.0.1"
            let didClose = try connectionClosesAfterPartialRequest(
                port: transport.port,
                request: partialRequest
            )
            #expect(didClose)
        }
    }

    @Test("stop revokes the transport and restart rotates its capability")
    func stopAndRotate() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("entry".utf8).write(to: root.appendingPathComponent("index.html"))
        let broker = DashboardAssetBroker(profileID: ProfileID(), root: root)
        let first = try await broker.start()
        #expect(await broker.transport() == first)
        await broker.stop()
        #expect(await broker.transport() == nil)

        let second = try await broker.start()
        #expect(first.capabilityToken != second.capabilityToken)
        if first.port == second.port {
            let oldCapabilityStatus = try status(try rawRequest(
                port: second.port,
                request: request(
                    method: "GET",
                    target: first.physicalPathPrefix + "/index.html",
                    port: second.port
                )
            ))
            #expect(oldCapabilityStatus == 404)
        }
        await broker.stop()
    }

    @Test("simultaneous profiles receive distinct browser origins")
    func profileOriginIsolation() async throws {
        let firstRoot = try temporaryDirectory()
        let secondRoot = try temporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: firstRoot)
            try? FileManager.default.removeItem(at: secondRoot)
        }
        try Data("first".utf8).write(to: firstRoot.appendingPathComponent("index.html"))
        try Data("second".utf8).write(to: secondRoot.appendingPathComponent("index.html"))
        let firstBroker = DashboardAssetBroker(profileID: ProfileID(), root: firstRoot)
        let secondBroker = DashboardAssetBroker(profileID: ProfileID(), root: secondRoot)
        let first = try await firstBroker.start()
        do {
            let second = try await secondBroker.start()
            #expect(first.port != second.port)
            #expect(first.physicalOrigin != second.physicalOrigin)
            #expect(first.logicalOrigin != second.logicalOrigin)
            #expect(first.capabilityToken != second.capabilityToken)
            await secondBroker.stop()
        } catch {
            await firstBroker.stop()
            await secondBroker.stop()
            throw error
        }
        await firstBroker.stop()
    }
}

private actor DashboardChangeRecorder {
    private(set) var count = 0

    func record() { count += 1 }
}

private struct ParsedHTTPResponse {
    var status: Int
    var headers: [String: String]
    var body: Data
}

private enum DashboardTestError: Error {
    case socket(String)
    case malformedResponse
}

private func withBroker<T: Sendable>(
    root: URL,
    entryPoint: String = "index.html",
    configuration: DashboardAssetBroker.Configuration = .init(),
    operation: (DashboardAssetBroker, DashboardTransport) async throws -> T
) async throws -> T {
    let broker = DashboardAssetBroker(
        profileID: ProfileID(),
        root: root,
        entryPoint: entryPoint,
        configuration: configuration
    )
    let transport = try await broker.start()
    do {
        let result = try await operation(broker, transport)
        await broker.stop()
        return result
    } catch {
        await broker.stop()
        throw error
    }
}

private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("GargantuaDashboardTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func request(
    method: String,
    target: String,
    port: UInt16,
    host: String? = nil,
    extraHeaders: [String: String] = [:]
) -> String {
    var lines = [
        "\(method) \(target) HTTP/1.1",
        "Host: \(host ?? "127.0.0.1:\(port)")",
        "Connection: close",
    ]
    lines.append(contentsOf: extraHeaders.sorted(by: { $0.key < $1.key }).map { "\($0.key): \($0.value)" })
    return lines.joined(separator: "\r\n") + "\r\n\r\n"
}

private func rawRequest(port: UInt16, request: String) throws -> Data {
    let descriptor = try connectedSocket(port: port)
    defer { close(descriptor) }

    try send(Data(request.utf8), to: descriptor)
    _ = shutdown(descriptor, SHUT_WR)

    var response = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
    while true {
        let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
        if count == 0 { break }
        guard count > 0 else {
            if errno == EINTR { continue }
            throw DashboardTestError.socket(lastSocketError())
        }
        response.append(contentsOf: buffer.prefix(count))
    }
    return response
}

private func connectedSocket(port: UInt16, receiveTimeoutSeconds: Int = 3) throws -> Int32 {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw DashboardTestError.socket(lastSocketError()) }
    var timeout = timeval(tv_sec: receiveTimeoutSeconds, tv_usec: 0)
    _ = withUnsafePointer(to: &timeout) {
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
    }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let connected = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else {
        let error = lastSocketError()
        close(descriptor)
        throw DashboardTestError.socket(error)
    }
    return descriptor
}

private func send(_ data: Data, to descriptor: Int32) throws {
    try data.withUnsafeBytes { rawBuffer in
        guard let baseAddress = rawBuffer.baseAddress else { return }
        var offset = 0
        while offset < rawBuffer.count {
            let written = Darwin.send(descriptor, baseAddress.advanced(by: offset), rawBuffer.count - offset, 0)
            guard written > 0 else { throw DashboardTestError.socket(lastSocketError()) }
            offset += written
        }
    }
}

private func connectionClosesAfterPartialRequest(port: UInt16, request: String) throws -> Bool {
    let descriptor = try connectedSocket(port: port, receiveTimeoutSeconds: 2)
    defer { close(descriptor) }
    try send(Data(request.utf8), to: descriptor)

    var byte: UInt8 = 0
    while true {
        let count = Darwin.recv(descriptor, &byte, 1, 0)
        if count == 0 { return true }
        if count > 0 { return false }
        if errno == EINTR { continue }
        return errno == ECONNRESET || errno == ENOTCONN
    }
}

private func parsedResponse(_ data: Data) throws -> ParsedHTTPResponse {
    let separator = Data([13, 10, 13, 10])
    guard let range = data.range(of: separator),
          let headerText = String(data: data[..<range.lowerBound], encoding: .utf8) else {
        throw DashboardTestError.malformedResponse
    }
    let lines = headerText.components(separatedBy: "\r\n")
    guard let first = lines.first else { throw DashboardTestError.malformedResponse }
    let fields = first.split(separator: " ", maxSplits: 2)
    guard fields.count == 3, let status = Int(fields[1]) else {
        throw DashboardTestError.malformedResponse
    }
    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { throw DashboardTestError.malformedResponse }
        headers[String(line[..<colon]).lowercased()] = line[line.index(after: colon)...]
            .trimmingCharacters(in: .whitespaces)
    }
    return ParsedHTTPResponse(
        status: status,
        headers: headers,
        body: data.subdata(in: range.upperBound..<data.count)
    )
}

private func status(_ data: Data) throws -> Int {
    try parsedResponse(data).status
}

private func lastSocketError() -> String {
    String(cString: strerror(errno))
}
