import Foundation
import Testing
@testable import GargantuaNetworkService

@Suite("Shared HTTP cache")
struct SharedHTTPCacheTests {
    @Test("partitions keep profile resources isolated")
    func profilePartitioning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = try SharedHTTPCache(root: root)
        let url = try #require(URL(string: "https://example.com/resource"))
        let first = NetworkRequest(url: url, partition: "profile-a")
        let second = NetworkRequest(url: url, partition: "profile-b")
        let response = NetworkResponse(
            url: url,
            statusCode: 200,
            headers: ["Cache-Control": "max-age=600"],
            body: Data("a".utf8),
            source: .network
        )

        try await cache.store(response, for: first)

        #expect(await cache.response(for: first) != nil)
        #expect(await cache.response(for: second) == nil)
        let firstReferences = await cache.references(partition: "profile-a")
        #expect(firstReferences.count == 1)
        #expect(firstReferences.first?.url == url)
        #expect(await cache.references(partition: "profile-b").isEmpty)
    }

    @Test("credentialed responses require explicit private caching")
    func credentialsAreNotSharedByDefault() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = try SharedHTTPCache(root: root)
        let url = try #require(URL(string: "https://example.com/account"))
        let request = NetworkRequest(
            url: url,
            headers: ["Cookie": "session=secret"],
            partition: "profile-a"
        )
        let response = NetworkResponse(
            url: url,
            statusCode: 200,
            headers: ["Cache-Control": "private, max-age=600"],
            body: Data("private".utf8),
            source: .network
        )

        try await cache.store(response, for: request)
        #expect(await cache.response(for: request) == nil)
    }

    @Test("partial and unsupported Vary responses are never reused")
    func unsafeRepresentationsAreRejected() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = try SharedHTTPCache(root: root)
        let url = try #require(URL(string: "https://example.com/archive"))
        let request = NetworkRequest(
            url: url,
            headers: ["Range": "bytes=0-9", "X-Experiment": "one"],
            partition: "profile-a"
        )
        let partial = NetworkResponse(
            url: url,
            statusCode: 206,
            headers: ["Cache-Control": "max-age=600", "Content-Range": "bytes 0-9/100"],
            body: Data(repeating: 1, count: 10),
            source: .network
        )
        try await cache.store(partial, for: request)
        #expect(await cache.response(for: request) == nil)

        let unsupportedVary = NetworkResponse(
            url: url,
            statusCode: 200,
            headers: ["Cache-Control": "max-age=600", "Vary": "X-Experiment"],
            body: Data("variant".utf8),
            source: .network
        )
        try await cache.store(unsupportedVary, for: request)
        #expect(await cache.response(for: request) == nil)
    }
}
