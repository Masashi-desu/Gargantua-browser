import Foundation
import GargantuaCore

public enum DashboardTransportError: Error, Equatable, Sendable, LocalizedError {
    case invalidCapabilityToken
    case invalidEntryPoint
    case invalidLogicalURL
    case invalidPhysicalURL
    case invalidPath

    public var errorDescription: String? {
        switch self {
        case .invalidCapabilityToken:
            "The dashboard transport capability is invalid."
        case .invalidEntryPoint:
            "The dashboard entry point is invalid."
        case .invalidLogicalURL:
            "The URL is outside the dashboard's logical origin."
        case .invalidPhysicalURL:
            "The URL is outside the dashboard's loopback transport."
        case .invalidPath:
            "The dashboard path is invalid."
        }
    }
}

/// A process-local mapping between Gargantua's durable internal URL and an ephemeral loopback
/// transport. The loopback port and capability must never be written to browser history or Core.
public struct DashboardTransport: Hashable, Sendable {
    public static let logicalScheme = "gargantua-dashboard"
    public static let loopbackHost = "127.0.0.1"

    public let profileID: ProfileID
    public let port: UInt16
    public let capabilityToken: String
    public let entryPoint: String
    public let logicalOrigin: URL
    public let physicalOrigin: URL
    public let logicalBaseURL: URL
    public let transportBaseURL: URL
    public let logicalEntryURL: URL
    public let physicalEntryURL: URL

    static let pathPrefix = "/_gargantua/dashboard"

    init(
        profileID: ProfileID,
        port: UInt16,
        capabilityToken: String,
        entryPoint: String
    ) throws {
        guard port != 0,
              capabilityToken.utf8.count == 64,
              capabilityToken.utf8.allSatisfy(Self.isLowercaseHexDigit) else {
            throw DashboardTransportError.invalidCapabilityToken
        }
        let validatedEntry = try Self.validateEntryPoint(entryPoint)
        guard let logicalOrigin = URL(string: "\(Self.logicalScheme)://\(profileID.description)"),
              let physicalOrigin = URL(string: "http://\(Self.loopbackHost):\(port)") else {
            throw DashboardTransportError.invalidPhysicalURL
        }

        self.profileID = profileID
        self.port = port
        self.capabilityToken = capabilityToken
        self.entryPoint = validatedEntry
        self.logicalOrigin = logicalOrigin
        self.physicalOrigin = physicalOrigin

        var logicalBaseComponents = URLComponents()
        logicalBaseComponents.scheme = Self.logicalScheme
        logicalBaseComponents.host = profileID.description
        logicalBaseComponents.percentEncodedPath = "/"
        var transportBaseComponents = URLComponents()
        transportBaseComponents.scheme = "http"
        transportBaseComponents.host = Self.loopbackHost
        transportBaseComponents.port = Int(port)
        transportBaseComponents.percentEncodedPath = Self.pathPrefix + "/" + capabilityToken + "/"
        guard let logicalBaseURL = logicalBaseComponents.url,
              let transportBaseURL = transportBaseComponents.url else {
            throw DashboardTransportError.invalidPhysicalURL
        }
        self.logicalBaseURL = logicalBaseURL
        self.transportBaseURL = transportBaseURL

        var logicalComponents = URLComponents()
        logicalComponents.scheme = Self.logicalScheme
        logicalComponents.host = profileID.description
        logicalComponents.percentEncodedPath = "/" + Self.percentEncodePath(validatedEntry)
        guard let logicalEntryURL = logicalComponents.url else {
            throw DashboardTransportError.invalidEntryPoint
        }
        self.logicalEntryURL = logicalEntryURL
        self.physicalEntryURL = try Self.makePhysicalURL(
            logicalURL: logicalEntryURL,
            profileID: profileID,
            port: port,
            capabilityToken: capabilityToken
        )
    }

    /// Converts only URLs belonging to this profile's private logical origin.
    public func physicalURL(for logicalURL: URL) throws -> URL {
        try Self.makePhysicalURL(
            logicalURL: logicalURL,
            profileID: profileID,
            port: port,
            capabilityToken: capabilityToken
        )
    }

    /// Converts only URLs carrying this exact loopback port and capability path.
    public func logicalURL(for physicalURL: URL) throws -> URL {
        guard let components = URLComponents(url: physicalURL, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "http",
              components.host?.lowercased() == Self.loopbackHost,
              components.port == Int(port),
              components.user == nil,
              components.password == nil else {
            throw DashboardTransportError.invalidPhysicalURL
        }
        let prefix = physicalPathPrefix
        let encodedPath = components.percentEncodedPath
        let logicalPath: String
        if encodedPath == prefix {
            logicalPath = "/"
        } else if encodedPath.hasPrefix(prefix + "/") {
            logicalPath = String(encodedPath.dropFirst(prefix.count))
        } else {
            throw DashboardTransportError.invalidPhysicalURL
        }
        _ = try Self.validatedPath(percentEncodedPath: logicalPath, allowsRoot: true)

        var logical = URLComponents()
        logical.scheme = Self.logicalScheme
        logical.host = profileID.description
        logical.percentEncodedPath = logicalPath
        logical.percentEncodedQuery = components.percentEncodedQuery
        logical.percentEncodedFragment = components.percentEncodedFragment
        guard let result = logical.url else { throw DashboardTransportError.invalidLogicalURL }
        return result
    }

    /// Resolves a physical request URL to a relative asset path. A root request selects the
    /// configured entry point.
    func assetPath(for physicalURL: URL) throws -> String {
        let logical = try logicalURL(for: physicalURL)
        let components = try Self.logicalComponents(logical, profileID: profileID)
        let path = try Self.validatedPath(percentEncodedPath: components.percentEncodedPath, allowsRoot: true)
        return path.isEmpty ? entryPoint : path
    }

    var physicalPathPrefix: String {
        Self.pathPrefix + "/" + capabilityToken
    }

    private static func makePhysicalURL(
        logicalURL: URL,
        profileID: ProfileID,
        port: UInt16,
        capabilityToken: String
    ) throws -> URL {
        let logical = try logicalComponents(logicalURL, profileID: profileID)
        _ = try validatedPath(percentEncodedPath: logical.percentEncodedPath, allowsRoot: true)

        var physical = URLComponents()
        physical.scheme = "http"
        physical.host = loopbackHost
        physical.port = Int(port)
        let suffix = logical.percentEncodedPath == "/" ? "" : logical.percentEncodedPath
        physical.percentEncodedPath = pathPrefix + "/" + capabilityToken + suffix
        physical.percentEncodedQuery = logical.percentEncodedQuery
        physical.percentEncodedFragment = logical.percentEncodedFragment
        guard let result = physical.url else { throw DashboardTransportError.invalidPhysicalURL }
        return result
    }

    private static func logicalComponents(_ url: URL, profileID: ProfileID) throws -> URLComponents {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == logicalScheme,
              components.host?.lowercased() == profileID.description,
              components.port == nil,
              components.user == nil,
              components.password == nil else {
            throw DashboardTransportError.invalidLogicalURL
        }
        return components
    }

    private static func validateEntryPoint(_ entryPoint: String) throws -> String {
        guard !entryPoint.isEmpty, !entryPoint.hasPrefix("/") else {
            throw DashboardTransportError.invalidEntryPoint
        }
        let encoded = percentEncodePath(entryPoint)
        let decoded = try validatedPath(percentEncodedPath: "/" + encoded, allowsRoot: false)
        guard decoded == entryPoint else { throw DashboardTransportError.invalidEntryPoint }
        return decoded
    }

    private static func validatedPath(percentEncodedPath: String, allowsRoot: Bool) throws -> String {
        guard percentEncodedPath.hasPrefix("/"),
              !percentEncodedPath.hasPrefix("//"),
              !percentEncodedPath.hasSuffix("/") || percentEncodedPath == "/" else {
            throw DashboardTransportError.invalidPath
        }
        if percentEncodedPath == "/" {
            if allowsRoot { return "" }
            throw DashboardTransportError.invalidPath
        }

        let lowercased = percentEncodedPath.lowercased()
        guard !lowercased.contains("%2f"),
              !lowercased.contains("%5c"),
              !lowercased.contains("%00") else {
            throw DashboardTransportError.invalidPath
        }
        let encodedSegments = percentEncodedPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !encodedSegments.isEmpty else { throw DashboardTransportError.invalidPath }
        var decodedSegments: [String] = []
        decodedSegments.reserveCapacity(encodedSegments.count)
        for encodedSegment in encodedSegments {
            guard !encodedSegment.isEmpty,
                  let decoded = String(encodedSegment).removingPercentEncoding,
                  !decoded.isEmpty,
                  decoded != ".",
                  decoded != "..",
                  !decoded.contains("/"),
                  !decoded.contains("\\"),
                  !decoded.unicodeScalars.contains(where: { $0.value == 0 }) else {
                throw DashboardTransportError.invalidPath
            }
            decodedSegments.append(decoded)
        }
        return decodedSegments.joined(separator: "/")
    }

    private static func percentEncodePath(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: false).map { segment in
            String(segment).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(
                CharacterSet(charactersIn: "/?#[ ]")
            )) ?? ""
        }.joined(separator: "/")
    }

    private static func isLowercaseHexDigit(_ value: UInt8) -> Bool {
        (48...57).contains(value) || (97...102).contains(value)
    }
}
