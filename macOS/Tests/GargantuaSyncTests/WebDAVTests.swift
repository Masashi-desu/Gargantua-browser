import Foundation
import GargantuaBridge
import XCTest
@testable import GargantuaSync

private final class LocalDAV: URLProtocol, @unchecked Sendable {
    static let filename = "gargantua-" + String(repeating: "a", count: 32) + "-11111111-1111-4111-8111-111111111111.gcs"
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        XCTAssertEqual(url.host, "dav.example.org")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Basic " + Data("test:only".utf8).base64EncodedString())
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        let status: Int
        var body = ""
        switch request.httpMethod {
        case "PROPFIND":
            XCTAssertEqual(request.value(forHTTPHeaderField: "Depth"), "1")
            status = 207
            let file = Self.filename
            body = """
            <d:multistatus xmlns:d="DAV:">
              <d:response><d:href>/vault/</d:href></d:response>
              <d:response><d:href>/vault/\(file)</d:href></d:response>
              <d:response><d:href>https://dav.example.org/vault/\(file)</d:href></d:response>
              <d:response><d:href>https://elsewhere.example.org/vault/\(file.replacingOccurrences(of: "1111", with: "2222"))</d:href></d:response>
              <d:response><d:href>/other/\(file.replacingOccurrences(of: "1111", with: "3333"))</d:href></d:response>
            </d:multistatus>
            """
            if url.path.contains("invalid") { body = "<!DOCTYPE html><html/>" }
        case "GET":
            if request.value(forHTTPHeaderField: "If-None-Match") == "\"snapshot\"" {
                status = 304
            } else {
                status = 200
                body = "GCS1.test"
            }
        case "PUT":
            if let tag = request.value(forHTTPHeaderField: "If-Match") {
                status = tag == "\"snapshot\"" ? 204 : 412
            } else {
                XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "*")
                status = 201
            }
        default:
            XCTFail("Unexpected request")
            status = 405
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["ETag": "\"snapshot\""])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: Data(body.utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class WebDAVTests: XCTestCase, @unchecked Sendable {
    private func dav(_ path: String = "vault") throws -> CloudWebDAV {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LocalDAV.self]
        return try CloudWebDAV(root: XCTUnwrap(URL(string: "https://dav.example.org/\(path)")),
                               user: "test", password: "only", configuration: configuration)
    }

    func testHTTPSOriginDepthOneAndOptimisticWrites() async throws {
        for url in ["http://example.org/", "https://user@host/", "https://host/query?token=1",
                    "https://host/path#param", "https://host/%2e%2e/"] {
            XCTAssertThrowsError(try CloudWebDAV.directory(url))
        }
        let target = try dav()
        let items = try await target.list()
        XCTAssertEqual(items, [LocalDAV.filename])
        let file = try await target.read(LocalDAV.filename)
        XCTAssertEqual(file.tag, "\"snapshot\"")
        let unchanged = try await target.read(LocalDAV.filename, ifNoneMatch: file.signature.strongTag)
        XCTAssertNil(unchanged)
        XCTAssertNil(CloudSignature(data: file.data, tag: "W/\"weak\"").strongTag)
        let next = CloudCore.Export(fileName: LocalDAV.filename, version: "ignored", payload: "body")
        try await target.write(next, replacing: nil)
        try await target.write(next, replacing: file.signature)
        do {
            try await target.write(next, replacing: CloudSignature(data: file.data, tag: "\"stale\""))
            XCTFail("Expected precondition failure")
        } catch SyncError.conflict {}
        do {
            _ = try await dav("invalid").list()
            XCTFail("Expected XML rejection")
        } catch SyncError.transport {}
    }
}
