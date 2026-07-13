import Foundation

public enum HTTPParserError: Error, Equatable, Sendable {
    case headerTooLarge
    case bodyTooLarge
    case malformedRequestLine
    case malformedHeader
    case unsupportedTransferEncoding
    case invalidContentLength
}

public struct HTTPRequest: Equatable, Sendable {
    public let method: String
    public let target: String
    public let version: String
    /// Header names are normalized to lowercase. Repeated values are comma-joined.
    public let headers: [String: String]
    public let body: Data

    public init(method: String, target: String, version: String, headers: [String: String], body: Data) {
        self.method = method
        self.target = target
        self.version = version
        self.headers = Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
        self.body = body
    }

    public subscript(header name: String) -> String? {
        headers[name.lowercased()]
    }

    public var path: String {
        guard let components = URLComponents(string: target) else { return target }
        return components.path.isEmpty ? "/" : components.path
    }
}

public enum HTTPParseResult: Equatable, Sendable {
    case incomplete
    case complete(HTTPRequest, consumedBytes: Int)
}

public struct HTTPRequestParser: Sendable {
    public let maximumHeaderBytes: Int
    public let maximumBodyBytes: Int

    public init(maximumHeaderBytes: Int = 32 * 1_024, maximumBodyBytes: Int = 1_024 * 1_024) {
        self.maximumHeaderBytes = max(maximumHeaderBytes, 1)
        self.maximumBodyBytes = max(maximumBodyBytes, 0)
    }

    public func parse(_ data: Data) throws -> HTTPParseResult {
        let terminator = Data([13, 10, 13, 10])
        guard let headerRange = data.range(of: terminator) else {
            if data.count > maximumHeaderBytes { throw HTTPParserError.headerTooLarge }
            return .incomplete
        }
        let headerByteCount = headerRange.lowerBound
        guard headerByteCount <= maximumHeaderBytes else { throw HTTPParserError.headerTooLarge }
        guard let headerText = String(data: data[..<headerRange.lowerBound], encoding: .utf8) else {
            throw HTTPParserError.malformedHeader
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { throw HTTPParserError.malformedRequestLine }
        let requestParts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard requestParts.count == 3,
              !requestParts[0].isEmpty,
              !requestParts[1].isEmpty,
              requestParts[2] == "HTTP/1.1"
        else {
            throw HTTPParserError.malformedRequestLine
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let first = line.first, first != " ", first != "\t" else {
                throw HTTPParserError.malformedHeader
            }
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else {
                throw HTTPParserError.malformedHeader
            }
            let name = line[..<colon].lowercased()
            guard name.unicodeScalars.allSatisfy(Self.isHeaderNameCharacter) else {
                throw HTTPParserError.malformedHeader
            }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[name] {
                headers[name] = existing + ", " + value
            } else {
                headers[name] = value
            }
        }

        if headers["transfer-encoding"] != nil {
            throw HTTPParserError.unsupportedTransferEncoding
        }

        let contentLength: Int
        if let rawLength = headers["content-length"] {
            guard !rawLength.contains(","),
                  let parsed = Int(rawLength), parsed >= 0
            else {
                throw HTTPParserError.invalidContentLength
            }
            contentLength = parsed
        } else {
            contentLength = 0
        }
        guard contentLength <= maximumBodyBytes else { throw HTTPParserError.bodyTooLarge }

        let bodyStart = headerRange.upperBound
        guard contentLength <= Int.max - bodyStart else { throw HTTPParserError.bodyTooLarge }
        let totalLength = bodyStart + contentLength
        guard data.count >= totalLength else { return .incomplete }
        let body = data.subdata(in: bodyStart..<totalLength)
        return .complete(
            HTTPRequest(
                method: String(requestParts[0]),
                target: String(requestParts[1]),
                version: String(requestParts[2]),
                headers: headers,
                body: body
            ),
            consumedBytes: totalLength
        )
    }

    private static func isHeaderNameCharacter(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        if (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value) {
            return true
        }
        return [33, 35, 36, 37, 38, 39, 42, 43, 45, 46, 94, 95, 96, 124, 126].contains(value)
    }
}

public struct HTTPResponse: Equatable, Sendable {
    public let status: Int
    public let reason: String
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, reason: String, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.reason = reason
        self.headers = headers
        self.body = body
    }

    public func serialized() -> Data {
        var allHeaders = headers
        allHeaders["Content-Length"] = String(body.count)
        allHeaders["Connection"] = allHeaders["Connection"] ?? "close"
        allHeaders["X-Content-Type-Options"] = allHeaders["X-Content-Type-Options"] ?? "nosniff"
        var text = "HTTP/1.1 \(status) \(reason)\r\n"
        for (name, value) in allHeaders.sorted(by: { $0.key.lowercased() < $1.key.lowercased() }) {
            text += "\(name): \(value)\r\n"
        }
        text += "\r\n"
        var data = Data(text.utf8)
        data.append(body)
        return data
    }

    public static func json<T: Encodable>(
        status: Int,
        reason: String,
        value: T,
        additionalHeaders: [String: String] = [:]
    ) throws -> HTTPResponse {
        var headers = additionalHeaders
        headers["Content-Type"] = "application/json; charset=utf-8"
        return HTTPResponse(
            status: status,
            reason: reason,
            headers: headers,
            body: try JSONEncoder().encode(value)
        )
    }
}

public enum HostOriginRejection: Error, Equatable, Sendable {
    case missingHost
    case invalidHost
    case wrongPort
    case disallowedOrigin
}

/// Validates HTTP Host before routing and Origin before authentication. This blocks DNS rebinding
/// and drive-by requests from ordinary web pages even though the listener is loopback-only.
public struct HostOriginPolicy: Equatable, Sendable {
    public var allowedHosts: Set<String>
    public var allowedOrigins: Set<String>
    public var allowMissingOrigin: Bool

    public init(
        allowedHosts: Set<String> = ["localhost", "127.0.0.1", "::1"],
        allowedOrigins: Set<String> = ["gargantua://app", "gargantua://dashboard"],
        allowMissingOrigin: Bool = true
    ) {
        self.allowedHosts = Set(allowedHosts.map { $0.lowercased() })
        self.allowedOrigins = Set(allowedOrigins.map(Self.canonicalOrigin))
        self.allowMissingOrigin = allowMissingOrigin
    }

    public func validate(_ request: HTTPRequest, expectedPort: UInt16) throws {
        guard let hostHeader = request[header: "host"], !hostHeader.isEmpty else {
            throw HostOriginRejection.missingHost
        }
        let parsed = try Self.parseHostHeader(hostHeader)
        guard allowedHosts.contains(parsed.host) else { throw HostOriginRejection.invalidHost }
        if let port = parsed.port, port != expectedPort { throw HostOriginRejection.wrongPort }

        guard let origin = request[header: "origin"] else {
            if !allowMissingOrigin { throw HostOriginRejection.disallowedOrigin }
            return
        }
        guard origin != "null", allowedOrigins.contains(Self.canonicalOrigin(origin)) else {
            throw HostOriginRejection.disallowedOrigin
        }
    }

    private static func parseHostHeader(_ value: String) throws -> (host: String, port: UInt16?) {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.contains(where: { $0 == "/" || $0 == "@" || $0.isWhitespace }) else {
            throw HostOriginRejection.invalidHost
        }
        if value.hasPrefix("[") {
            guard let closing = value.firstIndex(of: "]") else { throw HostOriginRejection.invalidHost }
            let host = String(value[value.index(after: value.startIndex)..<closing])
            let remainder = value[value.index(after: closing)...]
            if remainder.isEmpty { return (host, nil) }
            guard remainder.first == ":", let port = UInt16(remainder.dropFirst()) else {
                throw HostOriginRejection.invalidHost
            }
            return (host, port)
        }

        let colonCount = value.reduce(into: 0) { if $1 == ":" { $0 += 1 } }
        guard colonCount <= 1 else { throw HostOriginRejection.invalidHost }
        if let colon = value.lastIndex(of: ":") {
            guard let port = UInt16(value[value.index(after: colon)...]) else {
                throw HostOriginRejection.invalidHost
            }
            return (String(value[..<colon]), port)
        }
        return (value, nil)
    }

    private static func canonicalOrigin(_ origin: String) -> String {
        var value = origin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }
}
