import Foundation
import XCTest
import GargantuaCore
@testable import GargantuaData

final class SQLiteBrowserRepositoryTests: XCTestCase {
    func testMigrationsUseSafeRollbackJournalConfiguration() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GargantuaDataTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = try SQLiteBrowserRepository(databaseURL: directory.appendingPathComponent("browser.sqlite3"))
        let configuration = try await repository.databaseConfiguration()

        XCTAssertEqual(configuration.schemaVersion, 4)
        XCTAssertEqual(configuration.journalMode, "delete")
        XCTAssertEqual(configuration.synchronousLevel, 2) // SQLITE_SYNC_FULL
        XCTAssertTrue(configuration.foreignKeysEnabled)
    }

    func testProfileWindowAndTabRoundTripAndCascade() async throws {
        let repository = try SQLiteBrowserRepository(inMemory: ())
        let date = Date(timeIntervalSince1970: 1_700_000_000.125)
        let profile = BrowserProfile(
            name: "Work",
            preferredEngine: .chromium,
            browserSettings: .init(
                webKit: .init(javaScriptEnabled: false, extensionsEnabled: false),
                chrome: .init(
                    imagesEnabled: false,
                    localStorageEnabled: false,
                    developerToolsEnabled: false
                )
            ),
            appearance: .init(
                avatar: .init(kind: .image, colorHex: "#123456", imageData: Data([1, 2, 3])),
                theme: .init(identifier: "custom", colors: ["#112233", "#445566", "#778899"])
            ),
            settings: ["theme": .string("dark")],
            createdAt: date,
            updatedAt: date
        )
        let window = BrowserWindow(profileID: profile.id, createdAt: date, updatedAt: date)
        let tab = BrowserTab(
            windowID: window.id,
            profileID: profile.id,
            engineID: .chromium,
            url: try XCTUnwrap(URL(string: "https://example.com")),
            title: "Example",
            createdAt: date,
            updatedAt: date
        )
        var persistedWindow = window
        persistedWindow.tabIDs = [tab.id]
        persistedWindow.selectedTabID = tab.id

        try await repository.saveProfile(profile)
        try await repository.saveWindow(persistedWindow)
        try await repository.saveTab(tab)

        let loadedProfile = try await repository.profile(id: profile.id)
        let loadedWindow = try await repository.window(id: window.id)
        let loadedTab = try await repository.tab(id: tab.id)
        let loadedTabs = try await repository.tabs(windowID: window.id)
        XCTAssertEqual(loadedProfile, profile)
        XCTAssertEqual(loadedWindow, persistedWindow)
        XCTAssertEqual(loadedTab, tab)
        XCTAssertEqual(loadedTabs, [tab])

        try await repository.deleteProfile(id: profile.id)
        let deletedProfile = try await repository.profile(id: profile.id)
        let deletedWindow = try await repository.window(id: window.id)
        let deletedTab = try await repository.tab(id: tab.id)
        XCTAssertNil(deletedProfile)
        XCTAssertNil(deletedWindow)
        XCTAssertNil(deletedTab)
    }

    func testLauncherItemsAreOrderedIsolatedAndCascadeWithTheirProfile() async throws {
        let repository = try SQLiteBrowserRepository(inMemory: ())
        let firstProfile = BrowserProfile(name: "First")
        let secondProfile = BrowserProfile(name: "Second")
        try await repository.saveProfile(firstProfile)
        try await repository.saveProfile(secondProfile)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)

        let later = LauncherItem(
            profileID: firstProfile.id,
            title: "Later",
            url: try XCTUnwrap(URL(string: "https://later.example")),
            sortOrder: 1,
            createdAt: timestamp,
            updatedAt: timestamp
        )
        let earlier = LauncherItem(
            profileID: firstProfile.id,
            title: "Earlier",
            url: try XCTUnwrap(URL(string: "https://earlier.example")),
            sortOrder: 0,
            createdAt: timestamp,
            updatedAt: timestamp
        )
        let other = LauncherItem(
            profileID: secondProfile.id,
            title: "Other",
            url: try XCTUnwrap(URL(string: "https://other.example")),
            createdAt: timestamp,
            updatedAt: timestamp
        )
        try await repository.saveLauncherItem(later)
        try await repository.saveLauncherItem(earlier)
        try await repository.saveLauncherItem(other)

        let firstItems = try await repository.launcherItems(profileID: firstProfile.id)
        let secondItems = try await repository.launcherItems(profileID: secondProfile.id)
        XCTAssertEqual(firstItems, [earlier, later])
        XCTAssertEqual(secondItems, [other])

        try await repository.deleteProfile(id: firstProfile.id)
        let deletedEarlier = try await repository.launcherItem(id: earlier.id)
        let deletedLater = try await repository.launcherItem(id: later.id)
        let retainedOther = try await repository.launcherItem(id: other.id)
        XCTAssertNil(deletedEarlier)
        XCTAssertNil(deletedLater)
        XCTAssertEqual(retainedOther, other)
    }

    func testDatabaseOverviewShowsOnlySelectedProfileCountsAndLogicalSchemas() async throws {
        let repository = try SQLiteBrowserRepository(inMemory: ())
        let selectedProfile = BrowserProfile(name: "Selected")
        let otherProfile = BrowserProfile(name: "Other")
        try await repository.saveProfile(selectedProfile)
        try await repository.saveProfile(otherProfile)

        try await repository.saveLauncherItem(LauncherItem(
            profileID: selectedProfile.id,
            title: "Selected site",
            url: try XCTUnwrap(URL(string: "https://selected.example"))
        ))
        try await repository.saveLauncherItem(LauncherItem(
            profileID: otherProfile.id,
            title: "Other site",
            url: try XCTUnwrap(URL(string: "https://other.example"))
        ))

        let namespace = try DataNamespace(rawValue: "com.example.selected")
        try await repository.putArbitraryData(ArbitraryDataRecord(
            namespace: namespace,
            key: "preferences",
            owner: .user("local-owner"),
            profileID: selectedProfile.id,
            permissions: [.structuredDataRead],
            schemaVersion: 2,
            value: .object(["enabled": .bool(true)])
        ))
        try await repository.putArbitraryData(ArbitraryDataRecord(
            namespace: try DataNamespace(rawValue: "com.example.other"),
            key: "preferences",
            owner: .user("local-owner"),
            profileID: otherProfile.id,
            permissions: [.structuredDataRead],
            schemaVersion: 9,
            value: .object([:])
        ))

        let overview = try await repository.databaseOverview(profileID: selectedProfile.id)

        XCTAssertEqual(overview.structuredDataSchemas, [
            StructuredDataSchemaSummary(
                namespace: namespace.rawValue,
                ownerKind: "user",
                schemaVersion: 2,
                recordCount: 1
            ),
        ])
        let profileTable = try XCTUnwrap(overview.tables.first { $0.name == "profiles" })
        let launcherTable = try XCTUnwrap(overview.tables.first { $0.name == "launcher_items" })
        let arbitraryDataTable = try XCTUnwrap(overview.tables.first { $0.name == "arbitrary_data" })
        XCTAssertEqual(profileTable.profileRowCount, 1)
        XCTAssertEqual(launcherTable.profileRowCount, 1)
        XCTAssertEqual(arbitraryDataTable.profileRowCount, 1)
        XCTAssertTrue(launcherTable.columns.contains { $0.name == "profile_id" && $0.isRequired })
        XCTAssertTrue(launcherTable.creationSQL.contains("CREATE TABLE launcher_items"))
        XCTAssertFalse(overview.tables.contains { $0.name == "settings" })
        XCTAssertFalse(overview.tables.contains { $0.name == "schema_migrations" })
        XCTAssertFalse(overview.tables.contains { $0.name == "extensions" })
    }

    func testDatabaseOverviewUsesDeclaredForeignKeysIncludingSelfReferences() async throws {
        let repository = try SQLiteBrowserRepository(inMemory: ())
        let profile = BrowserProfile(name: "Selected")
        try await repository.saveProfile(profile)
        let overview = try await repository.databaseOverview(profileID: profile.id)

        let references = overview.foreignKeys.flatMap { key in
            key.columns.map { "\(key.sourceTableID).\($0.source) → \(key.targetTableID).\($0.target)" }
        }
        XCTAssertTrue(references.contains("main.tabs.window_id → main.windows.id"))
        XCTAssertTrue(references.contains("main.tabs.profile_id → main.profiles.id"))
        XCTAssertTrue(references.contains("main.bookmarks.parent_id → main.bookmarks.id"))
        XCTAssertTrue(references.contains("main.url_rules.profile_id → main.profiles.id"))
        // audit_log has a profile_id column but no REFERENCES constraint.
        XCTAssertFalse(overview.foreignKeys.contains { $0.sourceTableID == "main.audit_log" })
    }

    private func databaseOverview(adding statements: [String]) async throws -> ProfileDatabaseOverview {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GargantuaDataTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("browser.sqlite3")
        let repository = try SQLiteBrowserRepository(databaseURL: url)
        let connection = try SQLiteConnection(path: url.path)
        for statement in statements { try connection.execute(statement) }
        return try await repository.databaseOverview(profileID: ProfileID())
    }

    func testDatabaseOverviewUsesSQLiteIdentifierCaseRules() async throws {
        let overview = try await databaseOverview(adding: [
            "CREATE TABLE Ä (profile_id TEXT, Ö TEXT PRIMARY KEY)",
            "CREATE TABLE ä (profile_id TEXT, Ö TEXT, ö TEXT PRIMARY KEY)",
            "CREATE TABLE links (profile_id TEXT, Ü TEXT, ü TEXT REFERENCES ä(ö))",
        ])
        XCTAssertEqual(overview.foreignKeys.filter { $0.sourceTableID == "main.links" }, [
            SQLiteForeignKeySummary(
                sourceTableID: "main.links",
                targetTableID: "main.ä",
                columns: [.init(source: "ü", target: "ö")]
            ),
        ])
    }

    func testDatabaseOverviewResolvesCompositeKeysAndOmitsHiddenTargets() async throws {
        let overview = try await databaseOverview(adding: [
            "CREATE TABLE items (profile_id TEXT, code TEXT, PRIMARY KEY (code, profile_id))",
            """
            CREATE TABLE "item links" (
                profile_id TEXT, item_code TEXT, setting TEXT REFERENCES settings(key),
                FOREIGN KEY (item_code, profile_id) REFERENCES ITEMS
            )
            """,
        ])
        let keys = overview.foreignKeys.filter { $0.sourceTableID == "main.item links" }
        XCTAssertEqual(keys.count, 1)
        let key = try XCTUnwrap(keys.first)
        XCTAssertEqual(key.targetTableID, "main.items")
        XCTAssertEqual(key.columns, [
            .init(source: "item_code", target: "code"),
            .init(source: "profile_id", target: "profile_id"),
        ])
    }

    func testProfilePayloadDefaultsBrowserSettings() throws {
        struct LegacyProfile: Encodable {
            let id: ProfileID
            let name: String
            let preferredEngine: RenderingEngineID
            let isEphemeral: Bool
            let appearance: ProfileAppearanceSettings
            let settings: [String: JSONValue]
            let createdAt: Date
            let updatedAt: Date
        }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let legacy = LegacyProfile(
            id: ProfileID(),
            name: "Legacy",
            preferredEngine: .chromium,
            isEphemeral: false,
            appearance: ProfileAppearanceSettings(),
            settings: [:],
            createdAt: date,
            updatedAt: date
        )
        let decoded = try JSONDecoder().decode(
            BrowserProfile.self,
            from: JSONEncoder().encode(legacy)
        )
        XCTAssertEqual(decoded.browserSettings, ProfileBrowserSettings())
    }

    func testProfilePayloadRequiresAppearance() throws {
        struct ProfileWithoutAppearance: Encodable {
            let id = ProfileID()
            let name = "No appearance"
            let preferredEngine = RenderingEngineID.webkit
            let isEphemeral = false
            let settings: [String: JSONValue] = [:]
            let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
            let updatedAt = Date(timeIntervalSince1970: 1_700_000_000)
        }

        let data = try JSONEncoder().encode(ProfileWithoutAppearance())
        XCTAssertThrowsError(try JSONDecoder().decode(BrowserProfile.self, from: data))
    }

    func testSaveTabAndWindowRollBackTogetherWhenWindowPersistenceFails() async throws {
        let repository = try SQLiteBrowserRepository(inMemory: ())
        let profile = BrowserProfile(name: "Atomic save")
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000.125)
        let originalWindow = BrowserWindow(profileID: profile.id, createdAt: timestamp, updatedAt: timestamp)
        let tab = BrowserTab(
            windowID: originalWindow.id,
            profileID: profile.id,
            engineID: .webkit,
            url: try XCTUnwrap(URL(string: "https://example.com")),
            createdAt: timestamp,
            updatedAt: timestamp
        )
        try await repository.saveProfile(profile)
        try await repository.saveWindow(originalWindow)

        var invalidWindow = originalWindow
        invalidWindow.profileID = ProfileID()
        invalidWindow.tabIDs = [tab.id]
        invalidWindow.selectedTabID = tab.id
        do {
            try await repository.saveTab(tab, with: invalidWindow)
            XCTFail("The invalid window foreign key must fail")
        } catch {
            // Expected: this failure occurs after the tab insert within the same transaction.
        }

        let persistedTab = try await repository.tab(id: tab.id)
        let persistedWindow = try await repository.window(id: originalWindow.id)
        XCTAssertNil(persistedTab)
        XCTAssertEqual(persistedWindow, originalWindow)
    }

    func testDeleteTabAndWindowRollBackTogetherWhenWindowPersistenceFails() async throws {
        let repository = try SQLiteBrowserRepository(inMemory: ())
        let profile = BrowserProfile(name: "Atomic delete")
        let tabID = TabID()
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000.125)
        let originalWindow = BrowserWindow(
            profileID: profile.id,
            tabIDs: [tabID],
            selectedTabID: tabID,
            createdAt: timestamp,
            updatedAt: timestamp
        )
        let tab = BrowserTab(
            id: tabID,
            windowID: originalWindow.id,
            profileID: profile.id,
            engineID: .webkit,
            createdAt: timestamp,
            updatedAt: timestamp
        )
        try await repository.saveProfile(profile)
        try await repository.saveWindow(originalWindow)
        try await repository.saveTab(tab)

        var invalidWindow = originalWindow
        invalidWindow.profileID = ProfileID()
        invalidWindow.tabIDs = []
        invalidWindow.selectedTabID = nil
        do {
            try await repository.deleteTab(id: tab.id, saving: invalidWindow)
            XCTFail("The invalid window foreign key must fail")
        } catch {
            // Expected: this failure occurs after the tab delete within the same transaction.
        }

        let persistedTab = try await repository.tab(id: tab.id)
        let persistedWindow = try await repository.window(id: originalWindow.id)
        XCTAssertEqual(persistedTab, tab)
        XCTAssertEqual(persistedWindow, originalWindow)
    }

    func testNavigationTabAndHistoryPersistAtomically() async throws {
        let repository = try SQLiteBrowserRepository(inMemory: ())
        let profile = BrowserProfile(name: "Navigation")
        let window = BrowserWindow(profileID: profile.id)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000.125)
        let original = BrowserTab(
            windowID: window.id,
            profileID: profile.id,
            engineID: .webkit,
            createdAt: timestamp,
            updatedAt: timestamp
        )
        try await repository.saveProfile(profile)
        try await repository.saveWindow(window)
        try await repository.saveTab(original)

        let url = try XCTUnwrap(URL(string: "https://example.com/final"))
        var completed = original
        completed.url = url
        completed.title = "Final title"
        completed.loadingState = .complete
        let history = HistoryEntry(
            profileID: profile.id,
            tabID: completed.id,
            url: url,
            title: completed.title,
            visitedAt: timestamp,
            transition: .redirect
        )
        try await repository.saveNavigation(completed, historyEntry: history)
        let persistedTab = try await repository.tab(id: completed.id)
        let persistedHistory = try await repository.history(profileID: profile.id, limit: 10)
        XCTAssertEqual(persistedTab, completed)
        XCTAssertEqual(persistedHistory, [history])
    }

    func testNavigationTransactionRollsBackTabWhenHistoryInsertFails() async throws {
        let repository = try SQLiteBrowserRepository(inMemory: ())
        let profile = BrowserProfile(name: "Navigation rollback")
        let window = BrowserWindow(profileID: profile.id)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000.125)
        let original = BrowserTab(
            windowID: window.id,
            profileID: profile.id,
            engineID: .webkit,
            createdAt: timestamp,
            updatedAt: timestamp
        )
        try await repository.saveProfile(profile)
        try await repository.saveWindow(window)
        try await repository.saveTab(original)

        var changed = original
        changed.url = try XCTUnwrap(URL(string: "https://example.com/should-rollback"))
        changed.loadingState = .complete
        let invalidHistory = HistoryEntry(
            profileID: ProfileID(),
            tabID: changed.id,
            url: try XCTUnwrap(changed.url),
            transition: .link
        )
        do {
            try await repository.saveNavigation(changed, historyEntry: invalidHistory)
            XCTFail("Invalid history profile must fail the navigation transaction")
        } catch {
            // Expected foreign-key failure after the tab upsert.
        }
        let persistedTab = try await repository.tab(id: original.id)
        let invalidProfileHistory = try await repository.history(profileID: invalidHistory.profileID, limit: 10)
        XCTAssertEqual(persistedTab, original)
        XCTAssertTrue(invalidProfileHistory.isEmpty)
    }

    func testExternalOpenPolicyIsSafeByDefaultAndRoundTripsExplicitChoice() async throws {
        let repository = try SQLiteBrowserRepository(inMemory: ())
        let defaultPolicy = try await repository.externalOpenPolicy()
        XCTAssertEqual(defaultPolicy, ExternalOpenPolicy())

        let profile = BrowserProfile(name: "Explicit")
        try await repository.saveProfile(profile)
        let policy = ExternalOpenPolicy(
            defaultProfile: .explicitlySelected(profile.id),
            urlRuleHandling: .explicitlyEnabled
        )
        try await repository.saveExternalOpenPolicy(policy)
        let loadedPolicy = try await repository.externalOpenPolicy()
        XCTAssertEqual(loadedPolicy, policy)

        try await repository.deleteProfile(id: profile.id)
        let resetPolicy = try await repository.externalOpenPolicy()
        XCTAssertEqual(resetPolicy, ExternalOpenPolicy())
    }

    func testArbitraryStructuredDataIsIsolatedByProfileNamespaceAndOwner() async throws {
        let repository = try SQLiteBrowserRepository(inMemory: ())
        let profile = BrowserProfile(name: "Dashboard")
        try await repository.saveProfile(profile)
        let namespace = try DataNamespace(rawValue: "com.example.weather")
        let owner = StructuredDataOwner.dashboard(DashboardID())
        // SQLite payloads intentionally normalize Date values to millisecond precision.
        let timestamp = Date(timeIntervalSince1970: 500)
        var record = ArbitraryDataRecord(
            namespace: namespace,
            key: "preferences",
            owner: owner,
            profileID: profile.id,
            permissions: [.structuredDataRead, .structuredDataWrite],
            schemaVersion: 3,
            value: .object(["units": .string("metric")]),
            createdAt: timestamp,
            updatedAt: timestamp
        )
        try await repository.putArbitraryData(record)

        let loadedRecord = try await repository.arbitraryData(
            profileID: profile.id,
            namespace: namespace,
            owner: owner,
            key: "preferences"
        )
        XCTAssertEqual(loadedRecord, record)
        let query = StructuredDataQuery(
            profileID: profile.id,
            namespace: namespace,
            owner: owner,
            minimumSchemaVersion: 2
        )
        let initialMatches = try await repository.arbitraryData(matching: query)
        XCTAssertEqual(initialMatches, [record])

        record.schemaVersion = 4
        record.value = .object(["units": .string("imperial")])
        try await repository.putArbitraryData(record)
        let updatedMatches = try await repository.arbitraryData(matching: query)
        XCTAssertEqual(updatedMatches, [record])
    }

    func testAuditEventsAreQueryableAndSurviveProfileDeletion() async throws {
        let repository = try SQLiteBrowserRepository(inMemory: ())
        let profile = BrowserProfile(name: "Audited")
        try await repository.saveProfile(profile)
        let event = AuditEvent(
            timestamp: Date(timeIntervalSince1970: 500),
            actor: .mcp(agentID: "agent-1"),
            action: "tab.navigate",
            resource: AuditResource(kind: "tab", identifier: TabID().description),
            profileID: profile.id,
            outcome: .succeeded,
            metadata: ["url": .string("https://example.com")]
        )
        try await repository.appendAuditEvent(event)

        let matchingEvents = try await repository.auditEvents(
            matching: AuditQuery(profileID: profile.id, actor: .mcp(agentID: "agent-1"))
        )
        XCTAssertEqual(matchingEvents, [event])

        try await repository.deleteProfile(id: profile.id)
        let retainedEvents = try await repository.auditEvents(matching: AuditQuery(profileID: profile.id))
        XCTAssertEqual(retainedEvents, [event])
    }

    func testBookmarkDeletionDetachesChildrenInPayloadAndColumns() async throws {
        let repository = try SQLiteBrowserRepository(inMemory: ())
        let profile = BrowserProfile(name: "Bookmarks")
        try await repository.saveProfile(profile)
        let folder = Bookmark(profileID: profile.id, title: "Folder")
        let child = Bookmark(
            profileID: profile.id,
            parentID: folder.id,
            title: "Child",
            url: try XCTUnwrap(URL(string: "https://example.com"))
        )
        try await repository.saveBookmark(folder)
        try await repository.saveBookmark(child)
        try await repository.deleteBookmark(id: folder.id)

        let persistedChild = try await repository.bookmark(id: child.id)
        let updatedChild = try XCTUnwrap(persistedChild)
        XCTAssertNil(updatedChild.parentID)
    }

    func testPermissionGrantBatchRollsBackEveryRowWhenOneGrantIsInvalid() async throws {
        let repository = try SQLiteBrowserRepository(inMemory: ())
        let profile = BrowserProfile(name: "Atomic permissions")
        try await repository.saveProfile(profile)
        let subject = ActorIdentity.user("local-owner")
        let valid = PermissionGrant(
            subject: subject,
            profileID: profile.id,
            scope: .cameraCapture,
            resource: .host("https://example.com"),
            decision: .allow,
            grantedBy: subject
        )
        let invalid = PermissionGrant(
            subject: subject,
            profileID: ProfileID(),
            scope: .microphoneCapture,
            resource: .host("https://example.com"),
            decision: .allow,
            grantedBy: subject
        )

        do {
            try await repository.savePermissionGrants([valid, invalid])
            XCTFail("The invalid profile foreign key must fail the batch")
        } catch {
            // Expected: the valid row was inserted first and must be rolled back with the batch.
        }

        let persisted = try await repository.permissionGrants()
        XCTAssertTrue(persisted.isEmpty)
    }
}
