import Foundation
import GargantuaBridge
import XCTest
@testable import GargantuaSync

final class CloudTests: XCTestCase, @unchecked Sendable {
    func makeFolder() throws -> (URL, Destination) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let bookmark = try CloudFolder.bookmark(root)
        return (root, Destination(label: "Test", location: .folder(bookmark)))
    }

    func testTwoDirectoriesMirrorAndRejectAChangedFile() async throws {
        let (left, first) = try makeFolder()
        let (right, second) = try makeFolder()
        let a = try RustCoreConnection()
        let b = try RustCoreConnection()
        let key: CloudCore.Key = try await a.request("sync.key")
        let desktop = CloudCore(a, SyncConfiguration(), key: key.key)
        let mobile = CloudCore(b, SyncConfiguration(), key: key.key)
        let identity = try await desktop.identify()
        XCTAssertTrue(CloudFile.validName(identity.fileName))
        XCTAssertFalse(CloudFile.validName("../" + identity.fileName))
        try await a.perform("profile.create", ["name": .init("研究"), "engineId": .init("org.gargantua.engine.webkit")])
        let publish = CloudCycle(core: desktop, destinations: [first, second]) { CloudFolder(location: $0.location) }
        let result = try await publish.run()
        XCTAssertEqual(result.errors, [:])
        XCTAssertEqual(result.successes, Set([first.id, second.id]))
        let url = left.appendingPathComponent(identity.fileName)
        let data = try Data(contentsOf: url)
        XCTAssertEqual(data, try Data(contentsOf: right.appendingPathComponent(identity.fileName)))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("研究"))
        _ = try await publish.run()
        XCTAssertEqual(data, try Data(contentsOf: url))
        try Data("damaged".utf8).write(to: url)
        let receive = CloudCycle(core: mobile, destinations: [first, second]) { CloudFolder(location: $0.location) }
        let incoming = try await receive.run()
        XCTAssertTrue(incoming.changed)
        XCTAssertEqual(incoming.successes, [second.id])
        XCTAssertNotNil(incoming.errors[first.id])
        XCTAssertEqual(try Data(contentsOf: url), Data("damaged".utf8))
        struct Profile: Decodable, Sendable { let name: String }
        let profiles: [Profile] = try await b.request("profile.list")
        XCTAssertEqual(profiles.map(\.name), ["研究"])
    }
}
