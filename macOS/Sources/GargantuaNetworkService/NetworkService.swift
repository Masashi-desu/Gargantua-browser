import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public actor NetworkService {
    private let cache: SharedHTTPCache
    private let session: URLSession

    public init(cache: SharedHTTPCache, session: URLSession? = nil) {
        self.cache = cache
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.waitsForConnectivity = true
            self.session = URLSession(configuration: configuration)
        }
    }

    public func fetch(_ request: NetworkRequest) async throws -> NetworkResponse {
        guard ["http", "https"].contains(request.url.scheme?.lowercased() ?? "") else {
            throw NetworkServiceError.unsupportedScheme
        }
        if let cached = await cache.response(for: request) { return cached }

        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        for (name, value) in request.headers where name.caseInsensitiveCompare("Proxy-Authorization") != .orderedSame {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        let (body, rawResponse) = try await session.data(for: urlRequest)
        guard let http = rawResponse as? HTTPURLResponse else { throw NetworkServiceError.nonHTTPResponse }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            headers[String(describing: key)] = String(describing: value)
        }
        let response = NetworkResponse(
            url: http.url ?? request.url,
            statusCode: http.statusCode,
            headers: headers,
            body: body,
            source: .network
        )
        try await cache.store(response, for: request)
        return response
    }
}
