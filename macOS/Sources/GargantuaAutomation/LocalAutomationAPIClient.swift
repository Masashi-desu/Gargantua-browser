import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum AutomationAPIClientError: Error, Equatable, Sendable, LocalizedError {
    case invalidEndpoint
    case nonLoopbackEndpoint
    case missingBearerToken
    case invalidHTTPResponse
    case httpFailure(status: Int, message: String)
    case notificationHasNoResult
    case rpc(JSONRPCErrorObject)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            "The automation endpoint URL is invalid."
        case .nonLoopbackEndpoint:
            "Automation credentials may only be sent to a loopback endpoint."
        case .missingBearerToken:
            "A bearer token is required. Set GARGANTUA_API_TOKEN or pass a token file."
        case .invalidHTTPResponse:
            "The automation server returned an invalid HTTP response."
        case let .httpFailure(status, message):
            "Automation HTTP request failed (\(status)): \(message)"
        case .notificationHasNoResult:
            "JSON-RPC notifications do not produce a result."
        case let .rpc(error):
            "Automation JSON-RPC error \(error.code): \(error.message)"
        }
    }
}

public struct LocalAutomationAPIClientConfiguration: Sendable {
    public let endpoint: URL
    public let bearerToken: String
    public let timeout: TimeInterval
    public let expectedInstanceID: UUID?

    public init(
        endpoint: URL,
        bearerToken: String,
        timeout: TimeInterval = 15,
        expectedInstanceID: UUID? = nil
    ) throws {
        guard endpoint.scheme?.lowercased() == "http",
              endpoint.user == nil,
              endpoint.password == nil,
              endpoint.host != nil
        else {
            throw AutomationAPIClientError.invalidEndpoint
        }
        guard Self.isLoopbackHost(endpoint.host) else {
            throw AutomationAPIClientError.nonLoopbackEndpoint
        }
        guard !bearerToken.isEmpty,
              bearerToken.utf8.allSatisfy({ (0x21...0x7E).contains($0) })
        else {
            throw AutomationAPIClientError.missingBearerToken
        }
        self.endpoint = endpoint
        self.bearerToken = bearerToken
        self.timeout = timeout
        self.expectedInstanceID = expectedInstanceID
    }

    private static func isLoopbackHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }
}

/// A small HTTP JSON-RPC client shared by the CLI and the MCP stdio bridge.
public final class LocalAutomationAPIClient: @unchecked Sendable {
    private let configuration: LocalAutomationAPIClientConfiguration
    private let session: URLSession
    private let redirectDelegate: RejectingRedirectDelegate

    public init(configuration: LocalAutomationAPIClientConfiguration) {
        self.configuration = configuration
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.timeoutIntervalForRequest = configuration.timeout
        sessionConfiguration.timeoutIntervalForResource = configuration.timeout
        sessionConfiguration.httpCookieStorage = nil
        sessionConfiguration.urlCache = nil
        sessionConfiguration.httpShouldSetCookies = false
        sessionConfiguration.connectionProxyDictionary = [:]
        let redirectDelegate = RejectingRedirectDelegate()
        self.redirectDelegate = redirectDelegate
        self.session = URLSession(
            configuration: sessionConfiguration,
            delegate: redirectDelegate,
            delegateQueue: nil
        )
    }

    public func call(method: String, arguments: JSONValue = .object([:])) async throws -> JSONValue {
        let requestID = JSONRPCID.string(UUID().uuidString)
        let rpcRequest = JSONRPCRequest(id: requestID, method: method, params: arguments)
        var request = URLRequest(url: rpcURL)
        request.httpMethod = "POST"
        request.timeoutInterval = configuration.timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(configuration.bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("GargantuaAutomationClient/1", forHTTPHeaderField: "User-Agent")
        if let instanceID = configuration.expectedInstanceID {
            request.setValue(instanceID.uuidString.lowercased(), forHTTPHeaderField: "X-Gargantua-Instance")
        }
        request.httpBody = try JSONEncoder().encode(rpcRequest)

        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw AutomationAPIClientError.invalidHTTPResponse
        }
        guard (200..<300).contains(response.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? ""
            throw AutomationAPIClientError.httpFailure(status: response.statusCode, message: message)
        }
        guard response.statusCode != 204 else {
            throw AutomationAPIClientError.notificationHasNoResult
        }
        let rpcResponse = try JSONDecoder().decode(JSONRPCResponse.self, from: data)
        if let error = rpcResponse.error { throw AutomationAPIClientError.rpc(error) }
        guard let result = rpcResponse.result else {
            throw AutomationAPIClientError.invalidHTTPResponse
        }
        return result
    }

    private var rpcURL: URL {
        var components = URLComponents(url: configuration.endpoint, resolvingAgainstBaseURL: false)!
        let basePath = components.path.hasSuffix("/")
            ? String(components.path.dropLast())
            : components.path
        components.path = basePath + "/v1/rpc"
        components.query = nil
        components.fragment = nil
        return components.url!
    }
}

private final class RejectingRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
