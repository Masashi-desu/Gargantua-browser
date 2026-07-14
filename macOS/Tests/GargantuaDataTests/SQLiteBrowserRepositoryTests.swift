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

        XCTAssertEqual(configuration.schemaVersion, 2)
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
