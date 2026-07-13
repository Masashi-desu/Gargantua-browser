import Foundation
import GargantuaCore

public struct EnginePluginManifest: Codable, Sendable, Hashable {
    public static let currentABIVersion = 1

    public var identifier: String
    public var abiVersion: Int
    public var executable: String
    public var descriptor: EngineDescriptor
    public var requiresDedicatedProcess: Bool
    public var signatureRequirement: String?

    public init(
        identifier: String,
        abiVersion: Int = currentABIVersion,
        executable: String,
        descriptor: EngineDescriptor,
        requiresDedicatedProcess: Bool = true,
        signatureRequirement: String? = nil
    ) {
        self.identifier = identifier
        self.abiVersion = abiVersion
        self.executable = executable
        self.descriptor = descriptor
        self.requiresDedicatedProcess = requiresDedicatedProcess
        self.signatureRequirement = signatureRequirement
    }
}

public struct DiscoveredEnginePlugin: Sendable, Hashable {
    public var manifest: EnginePluginManifest
    public var bundleURL: URL
    public var executableURL: URL
}

public struct EnginePluginDiscovery {
    public init() {}

    public func discover(in roots: [URL]) -> [DiscoveredEnginePlugin] {
        roots.flatMap(discover(in:))
    }

    public func discover(in root: URL) -> [DiscoveredEnginePlugin] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.compactMap { bundle in
            guard bundle.pathExtension == "gargantuaengine" else { return nil }
            let normalizedBundle = bundle.standardizedFileURL.resolvingSymlinksInPath()
            let manifestURL = normalizedBundle.appendingPathComponent("manifest.json")
            guard let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(EnginePluginManifest.self, from: data),
                  manifest.abiVersion == EnginePluginManifest.currentABIVersion else { return nil }
            let executable = normalizedBundle.appendingPathComponent(manifest.executable).standardizedFileURL.resolvingSymlinksInPath()
            let prefix = normalizedBundle.path.hasSuffix("/") ? normalizedBundle.path : normalizedBundle.path + "/"
            guard executable.path.hasPrefix(prefix), FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
            return DiscoveredEnginePlugin(manifest: manifest, bundleURL: normalizedBundle, executableURL: executable)
        }
    }
}

public struct EngineHostMessage: Codable, Sendable {
    public var version: Int
    public var id: UUID
    public var method: String
    public var payload: Data?

    public init(version: Int = 1, id: UUID = UUID(), method: String, payload: Data? = nil) {
        self.version = version
        self.id = id
        self.method = method
        self.payload = payload
    }
}

/// Length-prefixed JSON avoids newline ambiguity and is equally usable over pipes, Unix sockets,
/// XPC data messages, or a future Windows named-pipe transport.
public enum EngineMessageCodec {
    public static func encode(_ message: EngineHostMessage) throws -> Data {
        let payload = try JSONEncoder().encode(message)
        var length = UInt32(payload.count).bigEndian
        var output = Data(bytes: &length, count: MemoryLayout<UInt32>.size)
        output.append(payload)
        return output
    }

    public static func decode(from buffer: inout Data, maximumBytes: Int = 16 * 1_024 * 1_024) throws -> EngineHostMessage? {
        guard buffer.count >= 4 else { return nil }
        let length = buffer.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length <= maximumBytes else { throw RenderingEngineError.invalidResponse }
        guard buffer.count >= 4 + Int(length) else { return nil }
        let payload = buffer.subdata(in: 4..<(4 + Int(length)))
        buffer.removeSubrange(0..<(4 + Int(length)))
        let message = try JSONDecoder().decode(EngineHostMessage.self, from: payload)
        guard message.version == EnginePluginManifest.currentABIVersion else {
            throw RenderingEngineError.protocolMismatch(
                expected: EnginePluginManifest.currentABIVersion,
                actual: message.version
            )
        }
        return message
    }
}
