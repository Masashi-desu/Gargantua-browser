import Foundation
import GargantuaCore

extension GargantuaRuntime {
    public func launcherItems(profileID: ProfileID) async throws -> [LauncherItem] {
        try ensureProfileIsActive(profileID)
        return try await repository.launcherItems(profileID: profileID)
    }

    @discardableResult
    public func saveLauncherItem(
        profileID: ProfileID,
        id: LauncherItemID? = nil,
        title: String,
        urlText: String
    ) async throws -> LauncherItem {
        try ensureProfileIsActive(profileID)
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTitle.isEmpty, normalizedTitle.utf8.count <= 100 else {
            throw GargantuaRuntimeError.boundaryViolation("Launcher titles must contain 1 to 100 UTF-8 bytes")
        }
        let url = try Self.launcherURL(from: urlText)
        let existing: LauncherItem?
        if let id {
            existing = try await repository.launcherItem(id: id)
            guard existing?.profileID == profileID else {
                throw GargantuaRuntimeError.boundaryViolation("Launcher item does not belong to this profile")
            }
        } else {
            existing = nil
        }
        let now = Date()
        let sortOrder: Int
        if let existing {
            sortOrder = existing.sortOrder
        } else {
            sortOrder = (try await repository.launcherItems(profileID: profileID).map(\.sortOrder).max() ?? -1) + 1
        }
        let item = LauncherItem(
            id: existing?.id ?? LauncherItemID(),
            profileID: profileID,
            title: normalizedTitle,
            url: url,
            sortOrder: sortOrder,
            createdAt: existing?.createdAt ?? now,
            updatedAt: now
        )
        try await repository.saveLauncherItem(item)
        return item
    }

    public func deleteLauncherItem(id: LauncherItemID, profileID: ProfileID) async throws {
        try ensureProfileIsActive(profileID)
        guard let item = try await repository.launcherItem(id: id), item.profileID == profileID else {
            throw GargantuaRuntimeError.boundaryViolation("Launcher item does not belong to this profile")
        }
        try await repository.deleteLauncherItem(id: id)
    }

    private nonisolated static func launcherURL(from input: String) throws -> URL {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = value.contains("://") ? value : "https://\(value)"
        guard candidate.utf8.count <= 8_192,
              let url = URL(string: candidate),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false,
              url.user == nil,
              url.password == nil else {
            throw GargantuaRuntimeError.boundaryViolation(
                "Launcher items require a bounded HTTP(S) URL without embedded credentials"
            )
        }
        return url
    }
}
