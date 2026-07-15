import GargantuaCore
import GargantuaData

extension GargantuaRuntime {
    /// Returns profile-isolated, read-only SQLite and structured-data metadata for Settings.
    public func databaseOverview(profileID: ProfileID) async throws -> ProfileDatabaseOverview {
        try ensureProfileIsActive(profileID)
        guard await core.profile(id: profileID) != nil else {
            throw BrowserCoreError.missingProfile(profileID)
        }
        return try await repository.databaseOverview(profileID: profileID)
    }
}
