import Foundation
import GargantuaCore
import GargantuaEngine

extension GargantuaRuntime {
    public func hasActiveDownload(tabID: TabID) async -> Bool {
        await downloadBroker.hasActiveDownload(tabID: tabID)
    }

    @discardableResult
    public func beginDownload(
        _ request: EngineDownloadRequest,
        destination: URL,
        securityScopedBookmarkData: Data? = nil,
        parentSecurityScopedBookmarkData: Data? = nil
    ) async throws -> EngineDownloadLease {
        guard await core.profile(id: request.profileID) != nil else {
            throw BrowserCoreError.missingProfile(request.profileID)
        }
        guard let tab = await core.tab(id: request.tabID) else { throw BrowserCoreError.missingTab(request.tabID) }
        guard tab.profileID == request.profileID, tab.engineID == request.engineID else {
            throw GargantuaRuntimeError.boundaryViolation("download came from a stale or cross-profile engine session")
        }
        let preparation = try await downloadBroker.prepare(
            request: request,
            destination: destination,
            securityScopedBookmarkData: securityScopedBookmarkData,
            parentSecurityScopedBookmarkData: parentSecurityScopedBookmarkData
        )
        let download = BrowserDownload(
            id: request.id,
            profileID: request.profileID,
            tabID: request.tabID,
            sourceURL: request.sourceURL,
            destinationToken: preparation.destinationToken,
            suggestedFilename: request.suggestedFilename,
            state: .downloading,
            totalBytes: request.expectedByteCount
        )
        do {
            try await saveDownload(download)
            return preparation.lease
        } catch {
            _ = try? await downloadBroker.cancel(
                downloadID: request.id,
                leaseToken: preparation.lease.leaseToken,
                resumeData: nil
            )
            throw error
        }
    }

    public func declineDownload(_ request: EngineDownloadRequest) async {
        let download = BrowserDownload(
            id: request.id,
            profileID: request.profileID,
            tabID: request.tabID,
            sourceURL: request.sourceURL,
            suggestedFilename: request.suggestedFilename,
            state: .cancelled,
            failureDescription: "User did not select a destination"
        )
        try? await saveDownload(download)
    }

    public func updateDownloadProgress(
        id: DownloadID,
        leaseToken: String,
        receivedBytes: Int64,
        totalBytes: Int64?
    ) async throws {
        let progress = try await downloadBroker.progress(
            downloadID: id,
            leaseToken: leaseToken,
            receivedBytes: receivedBytes,
            totalBytes: totalBytes
        )
        guard var download = try await repository.download(id: id) else {
            throw BrowserCoreError.missingEntity(kind: "download", id: id.description)
        }
        guard download.state == .downloading else { return }
        download.receivedBytes = progress.receivedBytes
        download.totalBytes = progress.totalBytes
        download.updatedAt = Date()
        try await saveDownload(download)
    }

    public func finishDownload(id: DownloadID, leaseToken: String) async throws {
        let result: DownloadFinalization
        do {
            result = try await downloadBroker.finish(downloadID: id, leaseToken: leaseToken)
        } catch {
            if var download = try? await repository.download(id: id) {
                download.state = .failed
                download.failureDescription = error.localizedDescription
                download.updatedAt = Date()
                try? await saveDownload(download)
            }
            throw error
        }
        guard var download = try await repository.download(id: id) else {
            throw BrowserCoreError.missingEntity(kind: "download", id: id.description)
        }
        download.state = .completed
        download.receivedBytes = result.byteCount
        download.totalBytes = result.byteCount
        download.contentHash = result.sha256
        download.resumeDataToken = nil
        download.failureDescription = nil
        download.updatedAt = Date()
        // The destination is already durably committed. A metadata write failure must not relabel
        // the successfully saved user file as a failed filesystem operation.
        try await saveDownload(download)
    }

    public func failDownload(
        id: DownloadID,
        leaseToken: String,
        message: String,
        resumeData: Data?
    ) async throws {
        let interruption = try await downloadBroker.fail(
            downloadID: id,
            leaseToken: leaseToken,
            resumeData: resumeData
        )
        guard var download = try await repository.download(id: id) else {
            throw BrowserCoreError.missingEntity(kind: "download", id: id.description)
        }
        download.state = interruption.resumeDataToken == nil ? .failed : .paused
        download.resumeDataToken = interruption.resumeDataToken
        download.failureDescription = message
        download.updatedAt = Date()
        try await saveDownload(download)
    }

    public func cancelDownload(
        id: DownloadID,
        leaseToken: String,
        resumeData: Data?
    ) async throws {
        let interruption = try await downloadBroker.cancel(
            downloadID: id,
            leaseToken: leaseToken,
            resumeData: resumeData
        )
        guard var download = try await repository.download(id: id) else {
            throw BrowserCoreError.missingEntity(kind: "download", id: id.description)
        }
        download.state = .cancelled
        download.resumeDataToken = interruption.resumeDataToken
        download.failureDescription = "Download cancelled"
        download.updatedAt = Date()
        try await saveDownload(download)
    }

    func abandonDownloads(tabID: TabID? = nil, profileID: ProfileID? = nil) async {
        let ids = await downloadBroker.abandon(tabID: tabID, profileID: profileID)
        for id in ids {
            guard var download = try? await repository.download(id: id) else { continue }
            download.state = .cancelled
            download.failureDescription = "Download cancelled because its browsing context closed"
            download.updatedAt = Date()
            try? await saveDownload(download)
        }
    }
}
