import CryptoKit
import Darwin
import Foundation
import Testing
import GargantuaCore
import GargantuaEngine
@testable import GargantuaRuntime

@Suite("Download broker security and lifecycle")
struct DownloadBrokerTests {
    @Test("one-time lease verifies hash and size, persists opaque token, and applies quarantine")
    func successfulFinalization() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let destinationDirectory = root.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let destination = destinationDirectory.appendingPathComponent("artifact.bin")
        let payload = Data("verified payload".utf8)
        let broker = try DownloadBroker(applicationSupportRoot: root)
        let request = makeRequest(
            expectedByteCount: Int64(payload.count),
            expectedSHA256: sha256(payload)
        )
        let preparation = try await broker.prepare(request: request, destination: destination)

        #expect(preparation.lease.stagingURL.path.contains("/Downloads/Staging/"))
        #expect(!preparation.lease.stagingURL.path.contains(destinationDirectory.path))
        #expect(!preparation.destinationToken.contains(destination.path))
        #expect(preparation.destinationToken != preparation.lease.leaseToken)
        try payload.write(to: preparation.lease.stagingURL)
        let finalized = try await broker.finish(
            downloadID: request.id,
            leaseToken: preparation.lease.leaseToken
        )

        #expect(try Data(contentsOf: destination) == payload)
        #expect(finalized.byteCount == Int64(payload.count))
        #expect(finalized.sha256 == sha256(payload))
        let quarantine = try extendedAttribute("com.apple.quarantine", at: destination)
        #expect(String(decoding: quarantine, as: UTF8.self) == finalized.quarantineValue)
        #expect(finalized.quarantineValue.contains("Gargantua"))

        let store = root.appendingPathComponent("Downloads/destinations.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: store.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        await #expect(throws: DownloadBrokerError.unknownOrConsumedLease) {
            try await broker.finish(downloadID: request.id, leaseToken: preparation.lease.leaseToken)
        }
    }

    @Test("digest mismatch and insecure staging preserve an existing destination")
    func failuresPreserveExistingFile() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let destinationDirectory = root.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let destination = destinationDirectory.appendingPathComponent("existing.txt")
        let original = Data("do not replace".utf8)
        try original.write(to: destination)
        let broker = try DownloadBroker(applicationSupportRoot: root)

        let mismatch = makeRequest(expectedSHA256: String(repeating: "0", count: 64))
        let mismatchLease = try await broker.prepare(request: mismatch, destination: destination)
        try Data("malicious replacement".utf8).write(to: mismatchLease.lease.stagingURL)
        await #expect(throws: DownloadBrokerError.self) {
            try await broker.finish(downloadID: mismatch.id, leaseToken: mismatchLease.lease.leaseToken)
        }
        #expect(try Data(contentsOf: destination) == original)
        #expect(!FileManager.default.fileExists(atPath: mismatchLease.lease.stagingURL.path))

        let wrongSize = makeRequest(expectedByteCount: 4_096)
        let sizeLease = try await broker.prepare(request: wrongSize, destination: destination)
        try Data("short".utf8).write(to: sizeLease.lease.stagingURL)
        await #expect(throws: DownloadBrokerError.byteCountMismatch(expected: 4_096, actual: 5)) {
            try await broker.finish(downloadID: wrongSize.id, leaseToken: sizeLease.lease.leaseToken)
        }
        #expect(try Data(contentsOf: destination) == original)

        let linked = makeRequest()
        let linkedLease = try await broker.prepare(request: linked, destination: destination)
        let outside = root.appendingPathComponent("outside")
        try Data("linked bytes".utf8).write(to: outside)
        try FileManager.default.linkItem(at: outside, to: linkedLease.lease.stagingURL)
        await #expect(throws: DownloadBrokerError.insecureStagingFile) {
            try await broker.finish(downloadID: linked.id, leaseToken: linkedLease.lease.leaseToken)
        }
        #expect(try Data(contentsOf: destination) == original)
        #expect(try Data(contentsOf: outside) == Data("linked bytes".utf8))
    }

    @Test("atomic swap replaces an existing file only after verification")
    func atomicOverwrite() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("replace.txt")
        try Data("old".utf8).write(to: destination)
        let newValue = Data("new verified value".utf8)
        let broker = try DownloadBroker(applicationSupportRoot: root)
        let request = makeRequest(
            expectedByteCount: Int64(newValue.count),
            expectedSHA256: sha256(newValue)
        )
        let preparation = try await broker.prepare(request: request, destination: destination)
        try newValue.write(to: preparation.lease.stagingURL)
        _ = try await broker.finish(downloadID: request.id, leaseToken: preparation.lease.leaseToken)
        #expect(try Data(contentsOf: destination) == newValue)
        let hiddenSiblings = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(".gargantua-") }
        #expect(hiddenSiblings.isEmpty)
    }

    @Test("cancel stores owner-only resume data and consumes its lease")
    func cancellationResumeData() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let broker = try DownloadBroker(applicationSupportRoot: root)
        let request = makeRequest()
        let preparation = try await broker.prepare(
            request: request,
            destination: directory.appendingPathComponent("cancelled.bin")
        )
        try Data("partial".utf8).write(to: preparation.lease.stagingURL)
        let resumeData = Data("opaque WebKit resume state".utf8)
        let interruption = try await broker.cancel(
            downloadID: request.id,
            leaseToken: preparation.lease.leaseToken,
            resumeData: resumeData
        )
        let resumeToken = try #require(interruption.resumeDataToken)
        #expect(!resumeToken.contains("/"))
        #expect(try await broker.resumeData(for: resumeToken) == resumeData)
        let reopened = try DownloadBroker(applicationSupportRoot: root)
        #expect(try await reopened.resumeData(for: resumeToken) == resumeData)
        let resumeURL = root.appendingPathComponent("Downloads/Resume/\(resumeToken).bin")
        let attributes = try FileManager.default.attributesOfItem(atPath: resumeURL.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(!FileManager.default.fileExists(atPath: preparation.lease.stagingURL.path))
        await #expect(throws: DownloadBrokerError.unknownOrConsumedLease) {
            try await broker.cancel(
                downloadID: request.id,
                leaseToken: preparation.lease.leaseToken,
                resumeData: nil
            )
        }
    }

    @Test("parent bookmark fallback resolves a not-yet-created destination")
    func parentBookmarkFallback() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("SelectedDirectory", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let parentBookmark = try directory.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let destination = directory.appendingPathComponent("not-created-yet.txt")
        let broker = try DownloadBroker(applicationSupportRoot: root)
        let request = makeRequest()
        let preparation = try await broker.prepare(
            request: request,
            destination: destination,
            securityScopedBookmarkData: nil,
            parentSecurityScopedBookmarkData: parentBookmark
        )
        try Data("parent scoped".utf8).write(to: preparation.lease.stagingURL)
        _ = try await broker.finish(downloadID: request.id, leaseToken: preparation.lease.leaseToken)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "parent scoped")
    }

    @Test("runtime persists opaque metadata, blocks engine switch, and recovers interrupted staging")
    func runtimeLifecycleAndRecovery() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let destinationDirectory = root.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let interruptedDownloadID: DownloadID
        let interruptedStagingURL: URL
        do {
            let runtime = try await GargantuaRuntime.open(at: root)
            let profile = try await runtime.createProfile(name: "Download")
            try await runtime.registerEngines([
                .init(id: .webkit, displayName: "WebKit", version: "test"),
                .init(id: .chromium, displayName: "Chromium", version: "test"),
            ])
            let tab = try await runtime.openTab(
                profileID: profile.id,
                url: URL(string: "https://example.com/file.bin"),
                engineID: .webkit
            )
            let request = makeRequest(profileID: profile.id, tabID: tab.id)
            let destination = destinationDirectory.appendingPathComponent("runtime.bin")
            let lease = try await runtime.beginDownload(request, destination: destination)
            let inProgress = try #require(try await runtime.repository.download(id: request.id))
            #expect(inProgress.state == .downloading)
            #expect(inProgress.destinationToken?.hasPrefix("dst_") == true)
            #expect(inProgress.destinationToken?.contains(destination.path) == false)
            #expect(inProgress.destinationToken != lease.leaseToken)
            await #expect(throws: GargantuaRuntimeError.self) {
                try await runtime.prepareEngineSwitch(tabID: tab.id, to: .chromium)
            }

            try Data("runtime bytes".utf8).write(to: lease.stagingURL)
            try await runtime.updateDownloadProgress(
                id: request.id,
                leaseToken: lease.leaseToken,
                receivedBytes: 13,
                totalBytes: 13
            )
            try await runtime.finishDownload(id: request.id, leaseToken: lease.leaseToken)
            let completed = try #require(try await runtime.repository.download(id: request.id))
            #expect(completed.state == .completed)
            #expect(completed.contentHash == sha256(Data("runtime bytes".utf8)))

            let interruptedRequest = makeRequest(profileID: profile.id, tabID: tab.id)
            let interruptedLease = try await runtime.beginDownload(
                interruptedRequest,
                destination: destinationDirectory.appendingPathComponent("interrupted.bin")
            )
            try Data("partial".utf8).write(to: interruptedLease.stagingURL)
            interruptedDownloadID = interruptedRequest.id
            interruptedStagingURL = interruptedLease.stagingURL
        }
        let reopened = try await GargantuaRuntime.open(at: root)
        let recovered = try #require(try await reopened.repository.download(id: interruptedDownloadID))
        #expect(recovered.state == .failed)
        #expect(recovered.failureDescription?.contains("interrupted") == true)
        #expect(!FileManager.default.fileExists(atPath: interruptedStagingURL.path))
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GargantuaDownloadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        return root
    }

    private func makeRequest(
        profileID: ProfileID = ProfileID(),
        tabID: TabID = TabID(),
        expectedByteCount: Int64? = nil,
        expectedSHA256: String? = nil
    ) -> EngineDownloadRequest {
        .init(
            sessionID: UUID(),
            engineID: .webkit,
            tabID: tabID,
            profileID: profileID,
            sourceURL: URL(string: "https://example.com/download.bin")!,
            suggestedFilename: "download.bin",
            expectedByteCount: expectedByteCount,
            expectedSHA256: expectedSHA256,
            mimeType: "application/octet-stream"
        )
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func extendedAttribute(_ name: String, at url: URL) throws -> Data {
        let count = getxattr(url.path, name, nil, 0, 0, 0)
        guard count >= 0 else {
            throw DownloadBrokerError.posix(operation: "read quarantine size", code: errno)
        }
        var bytes = [UInt8](repeating: 0, count: count)
        let result = getxattr(url.path, name, &bytes, bytes.count, 0, 0)
        guard result == count else {
            throw DownloadBrokerError.posix(operation: "read quarantine data", code: errno)
        }
        return Data(bytes)
    }
}
