import Foundation

// Credentials are restricted to the configured HTTPS origin. Redirects,
// implicit credential storage, caches, cookies and server-selected URLs
// are intentionally excluded from this transport.
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

struct CloudWebDAV: CloudTransport {
    private let root: URL
    private let authorization: String
    private let session: URLSession

    static func directory(_ input: String) throws -> URL {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: trimmed),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !parts.path.contains("\\"), !parts.path.split(separator: "/").contains(".."),
              !parts.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw SyncError.invalidURL }
        if !parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath += "/" }
        guard let url = parts.url else { throw SyncError.invalidURL }
        return url
    }

    init(root: URL, user: String, password: String, configuration: URLSessionConfiguration = .ephemeral) throws {
        self.root = try Self.directory(root.absoluteString)
        guard !user.isEmpty, !user.contains(":"), !password.isEmpty else { throw SyncError.authentication }
        self.authorization = "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        session = URLSession(configuration: configuration)
    }

    private func request(_ method: String, name: String? = nil, data: Data? = nil,
                         precondition: String? = nil, ifNoneMatch: String? = nil) async throws -> (Data, String) {
        if let name, !CloudFile.validName(name) { throw SyncError.invalidFile }
        var request = URLRequest(url: name.map { root.appendingPathComponent($0) } ?? root)
        request.httpMethod = method
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        if method == "PROPFIND" {
            request.setValue("1", forHTTPHeaderField: "Depth")
            request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        } else if method == "PUT" {
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            if let precondition {
                request.setValue(precondition, forHTTPHeaderField: precondition == "*" ? "If-None-Match" : "If-Match")
            }
        }
        if let ifNoneMatch { request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match") }
        request.httpBody = data
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirect())
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw SyncError.transport }
            switch (method, http.statusCode) {
            case ("PROPFIND", 207), ("GET", 200), ("PUT", 200), ("PUT", 201), ("PUT", 204): break
            case ("GET", 304) where ifNoneMatch != nil: return (Data(), "")
            case (_, 401), (_, 403): throw SyncError.authentication
            case (_, 409), (_, 412), (_, 423): throw SyncError.conflict
            default: throw SyncError.transport
            }
            let limit = method == "GET" ? CloudFile.limit(name ?? "") : 1024 * 1024
            guard response.expectedContentLength <= limit else { throw SyncError.tooLarge }
            var result = Data()
            for try await byte in bytes {
                guard result.count < limit else { throw SyncError.tooLarge }
                result.append(byte)
            }
            if method == "GET" && result.isEmpty { throw SyncError.invalidFile }
            return (result, http.value(forHTTPHeaderField: "ETag") ?? "")
        } catch let error as SyncError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch { throw SyncError.transport }
    }

    func list() async throws -> [String] {
        let query = #"<d:propfind xmlns:d="DAV:"><d:prop><d:getetag/></d:prop></d:propfind>"#
        let (data, _) = try await request("PROPFIND", data: Data(query.utf8))
        return try DAVListing.parse(data, root: root)
    }

    func read(_ name: String) async throws -> CloudFile {
        guard let file = try await read(name, ifNoneMatch: nil) else { throw SyncError.invalidFile }
        return file
    }

    func read(_ name: String, ifNoneMatch tag: String?) async throws -> CloudFile? {
        let (data, nextTag) = try await request("GET", name: name, ifNoneMatch: tag)
        if tag != nil && data.isEmpty && nextTag.isEmpty { return nil }
        return try CloudFile(data: data, tag: nextTag)
    }

    func write(_ file: CloudCore.Export, replacing: CloudSignature?) async throws {
        var condition: String? = "*"
        if let old = replacing {
            if let tag = old.strongTag {
                condition = tag
            } else {
                guard try await read(file.fileName).signature.digest == old.digest else { throw SyncError.conflict }
                condition = nil
            }
        }
        _ = try await request("PUT", name: file.fileName, data: Data(file.payload.utf8), precondition: condition)
    }
}

private final class DAVListing: NSObject, XMLParserDelegate {
    private let root: URL
    private var elements: [String] = []
    private var foundRoot = false
    private var href = ""
    private var files = Set<String>()

    init(root: URL) { self.root = root }

    static func parse(_ data: Data, root: URL) throws -> [String] {
        guard let xml = String(data: data, encoding: .utf8), !xml.contains("\0"),
              !xml.localizedCaseInsensitiveContains("<!DOCTYPE"), !xml.localizedCaseInsensitiveContains("<!ENTITY")
        else { throw SyncError.transport }
        let parser = XMLParser(data: data)
        let listing = DAVListing(root: root)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = listing
        guard parser.parse(), listing.foundRoot else { throw SyncError.transport }
        return listing.files.sorted()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        guard elements.count < 32 else { parser.abortParsing(); return }
        elements.append(namespaceURI == "DAV:" ? name : "")
        if elements == ["multistatus"] { foundRoot = true }
        if elements == ["multistatus", "response", "href"] { href = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if elements == ["multistatus", "response", "href"] { href += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        defer { _ = elements.popLast() }
        guard elements == ["multistatus", "response", "href"],
              let url = URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: root)?.absoluteURL,
              url.scheme == root.scheme, url.host == root.host, url.port == root.port,
              url.user == nil, url.password == nil, url.fragment == nil, url.query == nil,
              CloudFile.validName(url.lastPathComponent),
              url.path == root.appendingPathComponent(url.lastPathComponent).path else { return }
        files.insert(url.lastPathComponent)
    }
}
