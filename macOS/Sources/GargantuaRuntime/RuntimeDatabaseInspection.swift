import GargantuaCore
import GargantuaData

extension GargantuaRuntime {
    /// Returns profile-isolated, read-only SQLite and structured-data metadata for Settings.
    public func databaseOverview(profileID: ProfileID) async throws -> ProfileDatabaseOverview {
        try await requirePersistentProfile(profileID)
        return try await repository.databaseOverview(profileID: profileID)
    }
}
