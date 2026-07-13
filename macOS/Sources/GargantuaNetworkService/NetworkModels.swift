import Foundation

public struct NetworkRequest: Sendable {
    public var url: URL
    public var method: String
    public var headers: [String: String]
    public var body: Data?
    public var partition: String
    public var permitsPrivateCaching: Bool

    public init(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        partition: String,
        permitsPrivateCaching: Bool = false
    ) {
        self.url = url
        self.method = method.uppercased()
        self.headers = headers
        self.body = body
        self.partition = partition
        self.permitsPrivateCaching = permitsPrivateCaching
    }
}

public struct NetworkResponse: Sendable {
    public var url: URL
    public var statusCode: Int
    public var headers: [String: String]
    public var body: Data
    public var source: ResponseSource

    public enum ResponseSource: String, Sendable, Codable {
        case network
        case sharedCache
        case revalidated
    }

    public init(
        url: URL,
        statusCode: Int,
        headers: [String: String],
        body: Data,
        source: ResponseSource
    ) {
        self.url = url
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.source = source
    }
}

public enum NetworkServiceError: Error, LocalizedError {
    case unsupportedScheme
    case nonHTTPResponse
    case malformedProxyRequest
    case payloadTooLarge

    public var errorDescription: String? {
        switch self {
        case .unsupportedScheme: "Only HTTP and HTTPS requests are supported."
        case .nonHTTPResponse: "The origin did not return an HTTP response."
        case .malformedProxyRequest: "The proxy request is malformed."
        case .payloadTooLarge: "The request exceeds the configured limit."
        }
    }
}
