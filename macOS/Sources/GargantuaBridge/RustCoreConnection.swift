import Foundation
#if os(iOS)
import GargantuaCoreFFI
#elseif os(macOS)
import Darwin
import Security
#endif

/// Swift values are encoded directly, including Codable enum tags, UUIDs and dates.
public struct CoreParameter: Encodable, Sendable {
    private let value: any Encodable & Sendable
    public init<T: Encodable & Sendable>(_ value: T) { self.value = value }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

public typealias CoreParameters = [String: CoreParameter]

public struct CoreFault: Error, Decodable, Sendable, LocalizedError {
    public let kind: String
    public let message: String
    public let entity: String?
    public let currentRevision: UInt64?
    public var errorDescription: String? { "\(message) (\(kind))" }
}

public enum CoreTransportError: Error, LocalizedError, Sendable {
    case unavailable, untrusted, disconnected, invalidResponse, timeout, incompatible, oversized, abi(Int32)

    public var errorDescription: String? {
        switch self {
        case .unavailable: "Gargantua Core の実行ファイルが見つかりません。"
        case .untrusted: "Gargantua Core の署名を確認できません。"
        case .disconnected: "Gargantua Core との接続が切れました。"
        case .invalidResponse: "Gargantua Core の応答が要求と一致しません。"
        case .timeout: "Gargantua Core の応答がタイムアウトしました。"
        case .incompatible: "Gargantua Core のバージョンが一致しません。"
        case .oversized: "Gargantua Core の通信サイズ上限を超えました。"
        case .abi(let code): "Gargantua Core が操作を受け付けませんでした（\(code)）。"
        }
    }
}

private struct CoreEnvelope: Encodable {
    struct Metadata: Encodable {
        let protocolVersion = 1
        let requestId: String
        let traceId: String
        let deadlineUnixMs: Int64
        let idempotencyKey: String?
    }
    let jsonrpc = "2.0"
    let id: String
    let method: String
    let params: CoreParameters
    let meta: Metadata
}

private struct CoreReply<T: Decodable>: Decodable {
    private struct Failure: Decodable { let data: CoreFault }
    private enum CodingKeys: String, CodingKey { case id, jsonrpc, error, result }
    let id: String?
    let result: Result<T, CoreFault>
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(String.self, forKey: .jsonrpc) == "2.0" else { throw CoreTransportError.invalidResponse }
        id = try c.decodeIfPresent(String.self, forKey: .id)
        if c.contains(.error) { result = .failure(try c.decode(Failure.self, forKey: .error).data) }
        else { result = .success(try c.decode(T.self, forKey: .result)) }
    }
}

private struct Hello: Decodable {
    let version: Int
    let nonce: String
    let connectionId: UUID
    let maxFrameBytes: Int
}

private struct EmptyReply: Decodable, Sendable {}
private let frameLimit = 32 * 1024 * 1024

/// Exactly one serial mailbox owns the transport. Its wire protocol is shared by SwiftUI on
/// iOS/iPadOS and the macOS shell. Blocking reads and writes stay off the UI and actor executors.
public final class RustCoreConnection: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.gargantua.core.rpc", qos: .userInitiated)
    private let databaseURL: URL?
    // Accessed only on queue after initialization.
    private var transport: NativeTransport
    private var generation: UUID
    public var connectionID: UUID { queue.sync { generation } }

    public init(databaseURL: URL? = nil) throws {
        let transport = try NativeTransport(databaseURL: databaseURL)
        self.databaseURL = databaseURL
        self.transport = transport
        generation = try Self.negotiate(transport)
    }

    private static func negotiate(_ transport: NativeTransport) throws -> UUID {
        let nonce = UUID().uuidString.lowercased()
        let hello: Hello = try Self.exchange(transport, method: "system.hello", params: [
            "minVersion": .init(1), "maxVersion": .init(1), "maxFrameBytes": .init(frameLimit),
            "nonce": .init(nonce), "requiredFeatures": .init(["browser.v1", "operations", "surface.generations", "switch.live", "media.one-use", "route.choices", "route.open", "recovery.v1", "sync.v1", "sync.pair.v2"])
        ])
        guard hello.version == 1, hello.nonce == nonce, hello.maxFrameBytes == frameLimit else {
            throw CoreTransportError.incompatible
        }
        return hello.connectionId
    }

    #if os(macOS)
    /// The sequence ends on termination even when no RPC is in flight.
    public func waitForServiceExit() async -> UUID? {
        let (id, stream): (UUID, AsyncStream<Void>) = await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: (generation, transport.termination)) }
        }
        for await _ in stream {}
        return Task.isCancelled ? nil : id
    }

    /// Explicitly establish a new connection. Only durable stores can recover.
    /// Never send an operation left in doubt by a transport failure again.
    public func reconnect(after id: UUID) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                continuation.resume(with: Result {
                    guard generation == id, !transport.process.isRunning, let databaseURL,
                          FileManager.default.fileExists(atPath: databaseURL.path) else {
                        throw CoreTransportError.disconnected
                    }
                    let next = try NativeTransport(databaseURL: databaseURL)
                    let nextID = try Self.negotiate(next)
                    transport = next
                    generation = nextID
                })
            }
        }
    }
    #endif

    public func request<T: Decodable & Sendable>(
        _ method: String, _ params: CoreParameters = [:], operation: UUID? = nil, as: T.Type = T.self
    ) async throws -> T {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    try Self.exchange(transport, method: method, params: params, operation: operation)
                })
            }
        }
    }

    public func perform(_ method: String, _ params: CoreParameters = [:], operation: UUID? = nil) async throws {
        let _: EmptyReply = try await request(method, params, operation: operation)
    }

    /// For seeding an isolated, not-yet-published in-memory connection.
    package func initialize(_ method: String, _ params: CoreParameters) throws {
        let _: EmptyReply = try queue.sync { try Self.exchange(transport, method: method, params: params) }
    }

    private static func exchange<T: Decodable>(
        _ transport: NativeTransport, method: String, params: CoreParameters, operation: UUID? = nil
    ) throws -> T {
        let id = UUID().uuidString.lowercased()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let request = CoreEnvelope(id: id, method: method, params: params, meta: .init(
            requestId: id, traceId: UUID().uuidString.lowercased(),
            deadlineUnixMs: Int64(Date().timeIntervalSince1970 * 1_000) + 30_000,
            idempotencyKey: operation?.uuidString.lowercased()
        ))
        let data = try encoder.encode(request)
        guard data.count <= frameLimit else { throw CoreTransportError.oversized }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let response = try decoder.decode(CoreReply<T>.self, from: transport.exchange(data))
        if response.id == nil, case .failure(let failure) = response.result { throw failure }
        guard response.id == id else { throw CoreTransportError.invalidResponse }
        return try response.result.get()
    }
}

#if os(macOS)
/// Verify the installed helper before launch, then match the running process
/// against its designated requirement before sending the first command.
private struct HelperIdentity {
    private var requirement: SecRequirement?

    init(_ executable: URL) throws {
        let helpers = executable.deletingLastPathComponent()
        let app = helpers.deletingLastPathComponent().deletingLastPathComponent()
        // Unbundled SwiftPM tools use their own local Cargo output.
        guard app.pathExtension == "app", helpers.lastPathComponent == "Helpers" else {
            guard Bundle.main.bundleURL.pathExtension != "app" else { throw CoreTransportError.untrusted }
            return
        }
        var helper: SecStaticCode?
        guard executable.resolvingSymlinksInPath() == executable.standardizedFileURL,
              SecStaticCodeCreateWithPath(executable as CFURL, [], &helper) == errSecSuccess,
              let helper, SecStaticCodeCheckValidity(helper, [], nil) == errSecSuccess,
              SecCodeCopyDesignatedRequirement(helper, [], &requirement) == errSecSuccess, requirement != nil
        else { throw CoreTransportError.untrusted }
        var own: SecCode?
        var parent: SecStaticCode?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, [], &parent) == errSecSuccess, let parent else {
            throw CoreTransportError.untrusted
        }
        let host = try Self.info(parent)
        let child = try Self.info(helper)
        guard child[kSecCodeInfoIdentifier as String] as? String == "org.gargantua.browser.core",
              host[kSecCodeInfoTeamIdentifier as String] as? String == child[kSecCodeInfoTeamIdentifier as String] as? String else {
            throw CoreTransportError.untrusted
        }
        // The outer bundle's resource seal pins the nested code in ad-hoc
        // previews as well, where neither binary has a team identifier.
        var bundle: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &bundle) == errSecSuccess,
              let bundle, SecStaticCodeCheckValidity(bundle, [], nil) == errSecSuccess else {
            throw CoreTransportError.untrusted
        }
    }

    private static func info(_ code: SecStaticCode) throws -> [String: Any] {
        var value: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &value) == errSecSuccess,
              let attributes = value as? [String: Any] else { throw CoreTransportError.untrusted }
        return attributes
    }

    func accepts(_ pid: pid_t) -> Bool {
        guard let requirement else { return true }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}

/// Only this process inherits the two private pipe ends. No filesystem or TCP listener.
private final class NativeTransport {
    let process: Process
    let input: FileHandle
    let output: FileHandle
    let exited = DispatchSemaphore(value: 0)
    let termination: AsyncStream<Void>
    private var unusable = false

    init(databaseURL: URL?) throws {
        let process = Process()
        let executable = try Self.executable()
        let proof = try HelperIdentity(executable)
        process.executableURL = executable
        process.arguments = databaseURL.map { ["--database", $0.standardizedFileURL.path] } ?? ["--memory"]
        // Only absolute, app-launch overrides for installed provider CLIs
        // cross the helper boundary. Never forward shell or API credentials.
        var environment = ["PATH": "/usr/bin:/bin"]
        for key in ["CODEX_HOME", "GARGANTUA_CODEX", "GROK_HOME", "GARGANTUA_GROK", "GARGANTUA_OPENCODE"] {
            if let value = ProcessInfo.processInfo.environment[key], value.hasPrefix("/") {
                environment[key] = value
            }
        }
        process.environment = environment
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let exited = self.exited
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        termination = stream
        process.terminationHandler = { _ in
            exited.signal()
            continuation.finish()
        }
        try process.run()
        if !proof.accepts(process.processIdentifier) {
            if process.isRunning { process.terminate() }
            throw CoreTransportError.untrusted
        }
        self.process = process
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        for descriptor in [input.fileDescriptor, output.fileDescriptor] {
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        }
    }

    deinit {
        try? input.close()
        try? output.close()
        if process.isRunning, exited.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
            process.terminate()
        }
    }

    private static func executable() throws -> URL {
        // The agent server lives under Contents/Helpers and may itself be
        // launched by absolute path or symlink. Never use argv[0] or cwd to
        // find the service, or fall back to a developer build inside an app.
        guard let host = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw CoreTransportError.unavailable
        }
        let contents = host.deletingLastPathComponent().deletingLastPathComponent()
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        if bundle.pathExtension == "app" ||
           (contents.lastPathComponent == "Contents" && contents.deletingLastPathComponent().pathExtension == "app") {
            let app = bundle.pathExtension == "app" ? bundle : contents.deletingLastPathComponent()
            let url = app.appendingPathComponent("Contents/Helpers/gargantua-core")
            guard FileManager.default.isExecutableFile(atPath: url.path),
                  url.resolvingSymlinksInPath() == url.standardizedFileURL else { throw CoreTransportError.unavailable }
            return url
        }
        #if SWIFT_PACKAGE
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let local = root.appendingPathComponent(".build/rust/gargantua-core")
        if FileManager.default.isExecutableFile(atPath: local.path) { return local }
        #endif
        throw CoreTransportError.unavailable
    }

    private func wait(_ fd: Int32, _ events: Int32, until deadline: DispatchTime) throws {
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline.uptimeNanoseconds else { throw CoreTransportError.timeout }
            let timeout = Int32((deadline.uptimeNanoseconds - now) / 1_000_000 + 1)
            let result = Darwin.poll(&descriptor, 1, timeout)
            if result < 0 && errno == EINTR { continue }
            if result == 0 { throw CoreTransportError.timeout }
            guard result > 0, descriptor.revents & Int16(events) != 0 else { throw CoreTransportError.disconnected }
            return
        }
    }

    private func read(_ count: Int, until deadline: DispatchTime) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            guard let base = buffer.baseAddress else { throw CoreTransportError.invalidResponse }
            var position = 0
            while position < count {
                try wait(output.fileDescriptor, POLLIN, until: deadline)
                let n = Darwin.read(output.fileDescriptor, base.advanced(by: position), count - position)
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard n > 0 else { throw CoreTransportError.disconnected }
                position += n
            }
        }
        return data
    }

    func exchange(_ data: Data) throws -> Data {
        guard !unusable else { throw CoreTransportError.disconnected }
        do { return try exchangeFrame(data) }
        catch {
            // Do not let a late or partially read frame be mistaken for the
            // response to another operation. End only our own child.
            unusable = true
            try? input.close()
            try? output.close()
            if process.isRunning { process.terminate() }
            throw error
        }
    }

    private func exchangeFrame(_ data: Data) throws -> Data {
        let deadline = DispatchTime.now() + 32
        var count = UInt32(data.count).bigEndian
        var frame = withUnsafeBytes(of: &count) { Data($0) }
        frame.append(data)
        try frame.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { throw CoreTransportError.invalidResponse }
            var position = 0
            while position < buffer.count {
                try wait(input.fileDescriptor, POLLOUT, until: deadline)
                let n = Darwin.write(input.fileDescriptor, base.advanced(by: position), buffer.count - position)
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard n > 0 else { throw CoreTransportError.disconnected }
                position += n
            }
        }
        let size = try read(4, until: deadline).reduce(0) { ($0 << 8) | Int($1) }
        guard (1...frameLimit).contains(size) else { throw CoreTransportError.oversized }
        return try read(size, until: deadline)
    }
}
#elseif os(iOS)
private final class NativeTransport {
    let handle: UInt64
    init(databaseURL: URL?) throws {
        guard ga_core_abi_version() == GA_CORE_ABI_VERSION,
              ga_core_buffer_size() == MemoryLayout<ga_core_buffer>.size else { throw CoreTransportError.incompatible }
        var handle: UInt64 = 0
        let bytes = Array((databaseURL?.standardizedFileURL.path ?? "").utf8)
        let status = bytes.withUnsafeBufferPointer {
            ga_core_open(GA_CORE_ABI_VERSION, $0.baseAddress, $0.count, &handle)
        }
        guard status == 0 else { throw CoreTransportError.abi(status) }
        self.handle = handle
    }
    deinit { _ = ga_core_close(handle) }

    func exchange(_ data: Data) throws -> Data {
        var ticket: UInt64 = 0
        let submitted = data.withUnsafeBytes {
            ga_core_submit(handle, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &ticket)
        }
        guard submitted == 0 else { throw CoreTransportError.abi(submitted) }
        var buffer = ga_core_buffer()
        let status = ga_core_drain(handle, 32_000, &buffer)
        if status == GA_CORE_EMPTY.rawValue {
            _ = ga_core_abandon(handle, ticket)
            throw CoreTransportError.timeout
        }
        guard status == 0 else { throw CoreTransportError.abi(status) }
        defer { _ = ga_core_release(buffer.token) }
        guard buffer.ticket == ticket, let bytes = buffer.bytes,
              (1...frameLimit).contains(buffer.length) else { throw CoreTransportError.invalidResponse }
        return Data(bytes: bytes, count: buffer.length)
    }
}
#endif
