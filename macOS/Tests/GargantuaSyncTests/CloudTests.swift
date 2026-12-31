import Foundation
import GargantuaBridge
import XCTest
@testable import GargantuaSync

final class CloudTests: XCTestCase, @unchecked Sendable {
    func testDeviceOperationsKeepTheDestinationSeparateFromTheSource() throws {
        let id = UUID(), share = UUID()
        let changes: [(DeviceFiles.Change, String)] = [
            (.rename("別名.txt"), "rename"), (.trash, "trash"),
            (.move(share: share, parts: ["資料", "a"]), "move"),
            (.copy(share: share, parts: ["資料", "a"]), "copy")
        ]
        for (change, kind) in changes {
            let data = try JSONEncoder().encode(DeviceWrite.operation(change, transfer: id))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["kind"] as? String, kind)
            XCTAssertEqual(json["transfer"] as? String, id.uuidString)
            XCTAssertNil(json["data"])
            if kind == "move" || kind == "copy" {
                let target = try XCTUnwrap(json["destination"] as? [String: Any])
                XCTAssertEqual(target["share"] as? String, share.uuidString)
                XCTAssertEqual(target["parts"] as? [String], ["資料", "a"])
            } else { XCTAssertNil(json["destination"]) }
            if kind == "rename" { XCTAssertEqual(json["name"] as? String, "別名.txt") }
        }
    }

    func testTemporaryPreviewIsPrivateAndRemovedAfterUse() throws {
        let manager = FileManager.default
        func permissions(_ url: URL) throws -> Int {
            let attributes = try manager.attributesOfItem(atPath: url.path)
            return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
        }
        let root: URL
        do {
            let preview = try DeviceFiles.Download(data: Data("private".utf8), name: "資料.txt")
            root = preview.url.deletingLastPathComponent()
            XCTAssertEqual(try permissions(root), 0o700)
            XCTAssertEqual(try permissions(preview.url), 0o600)
            XCTAssertEqual(try Data(contentsOf: preview.url), Data("private".utf8))
            withExtendedLifetime(preview) {}
        }
        XCTAssertFalse(manager.fileExists(atPath: root.path))
    }

    func testDeviceExportPreservesNestedAndEmptyDirectoriesAndChecksEachVersion() async throws {
        let path: URL
        do {
            let export = try await DevicePage.export(parts: ["資料"], version: "root", directory: true) { parts, expected in
                switch parts {
                case ["資料"]:
                    XCTAssertEqual(expected, "root")
                    return .init(network: "lan", version: "root", content: .directory([
                        .init(name: "empty", directory: true, share: nil, size: 0, writable: nil, version: "dir"),
                        .init(name: "nested", directory: true, share: nil, size: 0, writable: nil, version: "child")
                    ]))
                case ["資料", "empty"]:
                    XCTAssertEqual(expected, "dir")
                    return .init(network: "lan", version: "dir", content: .directory([]))
                case ["資料", "nested"]:
                    XCTAssertEqual(expected, "child")
                    return .init(network: "lan", version: "child", content: .directory([
                        .init(name: "猫#.txt", directory: false, share: nil, size: 3, writable: nil, version: "file")
                    ]))
                case ["資料", "nested", "猫#.txt"]:
                    XCTAssertEqual(expected, "file")
                    let file = try DeviceFiles.Download(data: Data("猫".utf8), name: "猫#.txt", version: "file")
                    return .init(network: "lan", version: "file", content: .file(file))
                default: throw SyncError.invalidFile
                }
            }
            path = export.url
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: path.appending(path: "empty").path), [])
            XCTAssertEqual(try Data(contentsOf: path.appending(path: "nested/猫#.txt")), Data("猫".utf8))
            withExtendedLifetime(export) {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        do {
            _ = try await DevicePage.export(parts: ["資料"], version: "before", directory: true) { _, _ in
                .init(network: "lan", version: "after", content: .directory([]))
            }
            XCTFail("A replaced folder must not be exported")
        } catch SyncError.invalidFile {}
        XCTAssertThrowsError(try DeviceFiles.Download(name: "../other", folder: true))
    }

    func makeFolder() throws -> (URL, Destination) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let bookmark = try CloudFolder.bookmark(root)
        return (root, Destination(label: "Test", location: .folder(bookmark)))
    }

    func testInterruptedPreviewsAreRemovedWithoutTouchingUnrelatedItems() throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appending(path: UUID().uuidString)
        try manager.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: base) }
        let folder = base.appending(path: "DevicePreview-" + UUID().uuidString)
        let other = base.appending(path: "DevicePreview-Notes")
        let file = base.appending(path: "DevicePreview-" + UUID().uuidString)
        let link = base.appending(path: "DevicePreview-" + UUID().uuidString)
        for item in [folder, other] {
            try manager.createDirectory(at: item, withIntermediateDirectories: false)
            try Data([1]).write(to: item.appending(path: "sample"))
        }
        try Data([2]).write(to: file)
        try manager.createSymbolicLink(at: link, withDestinationURL: other)
        DeviceFiles.Download.removeInterrupted(in: base)
        XCTAssertFalse(manager.fileExists(atPath: folder.path))
        XCTAssertEqual(try Data(contentsOf: other.appending(path: "sample")), Data([1]))
        XCTAssertEqual(try Data(contentsOf: file), Data([2]))
        XCTAssertNotNil(try manager.destinationOfSymbolicLink(atPath: link.path))
    }

    private func linkedCores(_ host: RustCoreConnection, _ phone: RustCoreConnection) async throws -> (CloudCore, CloudCore, String) {
        let key: CloudCore.Key = try await host.request("sync.key")
        let pc = CloudCore(host, SyncConfiguration(), key: key.key)
        let code: SyncKeyQR = try await host.request("sync.key.qr", pc.params)
        let joined: CloudCore.Key = try await phone.request("sync.key.join", [
            "code": .init(code.code), "deviceName": .init("Phone")
        ])
        let client = CloudCore(phone, SyncConfiguration(), key: joined.key)
        let plan = try await client.pairing()
        let request = try XCTUnwrap(plan.client?.request)
        let pending = try await pc.pairing("receive", ["fileName": .init(request.fileName), "payload": .init(request.payload)])
        let device = try XCTUnwrap(pending.pending)
        let confirmed = try await pc.pairing("approve", ["device": .init(device.id), "code": .init(device.code)])
        let post = try XCTUnwrap(confirmed.posts.first)
        _ = try await client.pairing("check", ["fileName": .init(post.fileName), "payload": .init(post.payload)])
        return (pc, client, device.id)
    }

    func testTwoDirectoriesMirrorAndRejectAChangedFile() async throws {
        let (left, first) = try makeFolder()
        let (right, second) = try makeFolder()
        let a = try RustCoreConnection()
        let b = try RustCoreConnection()
        let (desktop, mobile, link) = try await linkedCores(a, b)
        let identity = try await desktop.linked(to: link).identify()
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

    func testLargeTextPagesKeepMultibyteCharactersAndUneditedBytes() async throws {
        let width = DeviceFiles.TextPage.width
        let first = String(repeating: "a", count: width - 1)
        let middle = "🪐" + String(repeating: "b", count: width - 4)
        let last = "\r\n終わり"
        let data = Data((first + middle + last).utf8)
        let file = try DeviceFiles.Download(data: data, name: "sample.txt")
        let zero = try await file.textPage(at: 0)
        let one = try await file.textPage(at: 1)
        let two = try await file.textPage(at: 2)
        XCTAssertEqual(zero.text, first)
        XCTAssertEqual(one.text, middle)
        XCTAssertEqual(two.text, last)
        XCTAssertEqual(one.count, 3)

        for (page, edit, expected) in [(zero, "", middle + last), (one, "変更あり", first + "変更あり" + last),
                                      (two, "", first + middle), (two, last, first + middle + last)] {
            var output = Data()
            var committed = false
            try await DevicePage.stream(.edit(page, edit)) { offset, bytes, final, size in
                XCTAssertFalse(committed)
                XCTAssertEqual(output.count, offset)
                XCTAssertEqual(expected.utf8.count, size)
                output.append(bytes)
                committed = final
            }
            XCTAssertTrue(committed)
            XCTAssertEqual(output, Data(expected.utf8))
        }
        XCTAssertEqual(try Data(contentsOf: file.url), data)
        let binary = try DeviceFiles.Download(data: Data([0, 0xff]), name: "binary")
        do {
            _ = try await binary.textPage(at: 0)
            XCTFail("Binary input must not be editable as text")
        } catch SyncError.invalidFile {}
    }

    func testDeviceTransferStreamsBeyondTheOldLimitsAndRejectsChangedOrTruncatedFiles() async throws {
        let block = Data(repeating: 0x51, count: 1024 * 1024)
        let last = Data("終".utf8)
        let length = block.count + last.count
        func file(_ bytes: Data, _ size: Int, _ version: String) throws -> DevicePage {
            let encoded = bytes.base64EncodedString()
            let json = #"{"network":"vpn","page":{"kind":"file","version":"\#(version)","data":"\#(encoded)","size":\#(size)}}"#
            return try JSONDecoder().decode(DevicePage.self, from: Data(json.utf8))
        }
        let result = try await DevicePage.collect(name: "資料.bin") { offset, version in
            XCTAssertEqual(version, offset == 0 ? nil : "v1")
            XCTAssertTrue(offset == 0 || offset == block.count)
            return try file(offset == 0 ? block : last, length, "v1")
        }
        XCTAssertEqual(result.network, "vpn")
        guard case let .file(data) = result.content else { return XCTFail("Expected a file") }
        XCTAssertEqual(try Data(contentsOf: data.url), block + last)
        XCTAssertEqual(data.version, "v1")

        // More than the old 16 MiB size AND 128-request limits. Keep only
        // one 1 MiB source block and the final short block in memory.
        let total = 129 * block.count + last.count
        let full = try file(block, total, "v3")
        let end = try file(last, total, "v3")
        let large = try await DevicePage.collect(name: "large.bin") { offset, version in
            XCTAssertEqual(version, offset == 0 ? nil : "v3")
            return offset == total - last.count ? end : full
        }
        guard case let .file(download) = large.content else { return XCTFail("Expected a file") }
        var received = 0
        try await DevicePage.stream(.file(download.url)) { offset, bytes, final, length in
            XCTAssertEqual(total, length)
            XCTAssertEqual(received, offset)
            XCTAssertEqual(bytes, final ? last : block)
            received += bytes.count
        }
        XCTAssertEqual(received, total)
        var empty = false
        try await DevicePage.stream(.text("")) { offset, bytes, final, size in
            empty = final && offset == 0 && size == 0 && bytes.isEmpty
        }
        XCTAssertTrue(empty)

        let first = try file(block, length, "v1")
        for invalid in [try file(last, length, "v2"), try file(Data(), length, "v1"),
                        try file(last, length + 1, "v1")] {
            do {
                _ = try await DevicePage.collect(name: "broken") { offset, _ in
                    offset == 0 ? first : invalid
                }
                XCTFail("The transfer should have failed")
            } catch is SyncError {} catch is DeviceIssue {}
        }
    }

    func testDeviceCardsAreOptionalIsolatedAndWithdrawn() async throws {
        let (directory, target) = try makeFolder()
        let first = try RustCoreConnection()
        let second = try RustCoreConnection()
        let (a, b, link) = try await linkedCores(first, second)
        let identity = try await a.linked(to: link).identify()
        let send = CloudCycle(core: a, destinations: [target]) { CloudFolder(location: $0.location) }
        let receive = CloudCycle(core: b, destinations: [target]) { CloudFolder(location: $0.location) }
        _ = try await send.run()
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix(identity.prefix) && $0.hasSuffix(".gfd") })
        _ = try await b.identify()
        for device in [a, b] {
            var params = device.params
            params["enabled"] = .init(true)
            try await device.connection.perform("sync.files.configure", params)
        }
        _ = try await send.run()
        let result = try await receive.run()
        XCTAssertNil(result.deviceIssue)
        let own: DeviceFiles = try await first.request("sync.files.state", a.params)
        let others: DeviceFiles = try await second.request("sync.files.state", b.params)
        XCTAssertEqual(others.peers.map(\.id), [own.code])
        XCTAssertTrue(others.grants.isEmpty)
        var disable = a.params
        disable["enabled"] = .init(false)
        try await first.perform("sync.files.configure", disable)
        _ = try await send.run()
        _ = try await receive.run()
        let after: DeviceFiles = try await second.request("sync.files.state", b.params)
        XCTAssertTrue(after.peers.isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(names.filter { $0.hasPrefix(identity.prefix) && $0.hasSuffix(".gfd") }.count, 2)
        let card = try XCTUnwrap(names.first { $0.hasPrefix(identity.prefix) && $0.hasSuffix(".gfd") })
        try Data("invalid".utf8).write(to: directory.appendingPathComponent(card))
        let failed = try await receive.run()
        XCTAssertNotNil(failed.deviceIssue)
        XCTAssertEqual(failed.successes, [target.id])
    }
}
