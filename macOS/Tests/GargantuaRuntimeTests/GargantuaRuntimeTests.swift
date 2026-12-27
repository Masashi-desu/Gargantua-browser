import Foundation
import Testing
import GargantuaAutomation
import GargantuaCore
import GargantuaWorkspace
@testable import GargantuaRuntime

@Suite("Composed browser runtime")
struct GargantuaRuntimeTests {
    private actor DeletionGate {
        private var started = false
        private var startWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiter: CheckedContinuation<Void, Never>?

        func block() async {
            started = true
            let waiters = startWaiters
            startWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            await withCheckedContinuation { releaseWaiter = $0 }
        }

        func waitUntilStarted() async {
            if started { return }
            await withCheckedContinuation { startWaiters.append($0) }
        }

        func release() { releaseWaiter?.resume(); releaseWaiter = nil }
    }

    @MainActor
    private final class BlockingProfileLifecycle: RuntimeProfileLifecycle {
        let gate: DeletionGate
        init(gate: DeletionGate) { self.gate = gate }
        func prepareForProfileDeletion(_ profileID: ProfileID) async throws { await gate.block() }
    }

    @Test("automation token files are owner-only and never follow symlinks")
    func secureTokenFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let tokenURL = root.appendingPathComponent("token")
        let token = try SecureTokenFile.loadOrCreate(at: tokenURL)
        #expect(token.utf8.count >= 32)
        let attributes = try FileManager.default.attributesOfItem(atPath: tokenURL.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try SecureTokenFile.loadOrCreate(at: tokenURL) == token)

        let target = root.appendingPathComponent("target")
        try Data("not-a-secret".utf8).write(to: target)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: SecureTokenFileError.self) { try SecureTokenFile.loadOrCreate(at: link) }
    }

    @Test("automation token files reject weak modes, hard links, and invalid contents")
    func secureTokenFileRejectsInsecureExistingFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let weakMode = root.appendingPathComponent("weak-mode")
        try Data(String(repeating: "w", count: 32).utf8).write(to: weakMode)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: weakMode.path)
        #expect(throws: SecureTokenFileError.self) { try SecureTokenFile.loadOrCreate(at: weakMode) }

        let hardLinkSource = root.appendingPathComponent("hard-link-source")
        try Data(String(repeating: "h", count: 32).utf8).write(to: hardLinkSource)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hardLinkSource.path)
        let hardLink = root.appendingPathComponent("hard-link")
        try FileManager.default.linkItem(at: hardLinkSource, to: hardLink)
        #expect(throws: SecureTokenFileError.self) { try SecureTokenFile.loadOrCreate(at: hardLink) }

        let invalid = root.appendingPathComponent("invalid")
        try Data("too-short".utf8).write(to: invalid)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: invalid.path)
        #expect(throws: SecureTokenFileError.self) { try SecureTokenFile.loadOrCreate(at: invalid) }
    }

    @Test("external URL never chooses an implicit profile")
    func explicitExternalOpenPolicy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let profile = try await runtime.createProfile(name: "Personal")
        let url = try #require(URL(string: "https://example.com"))

        let unresolved = try await runtime.requestExternalOpen(.init(url: url, source: .airDrop))
        #expect(unresolved.0 == nil)
        #expect(unresolved.1 != nil)

        try await runtime.setExplicitDefaultProfile(profile.id)
        let resolved = try await runtime.requestExternalOpen(.init(url: url, source: .airDrop))
        #expect(resolved.0?.profileID == profile.id)
        #expect(resolved.0?.url == url)

        for invalid in [
            URL(string: "file:///etc/passwd")!,
            URL(string: "https://user:password@example.com/private")!,
            URL(string: "https://example.com/\(String(repeating: "x", count: 8_192))")!,
        ] {
            await #expect(throws: GargantuaRuntimeError.self) {
                _ = try await runtime.requestExternalOpen(.init(url: invalid, source: .airDrop))
            }
        }
    }

    @Test("private tabs cannot reach external automation, persistent settings or shared folders")
    func privateProfileBoundary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        try await runtime.ensureLocalOwnerAutomationGrant()
        let normal = try await runtime.createProfile(name: "Regular")
        let group = try await runtime.createProfile(name: "Private", isEphemeral: true)
        let marker = UUID().uuidString
        let url = try #require(URL(string: "https://example.org/\(marker)"))
        let tab = try await runtime.openTab(profileID: group.id, url: url)
        let folder = await runtime.profileStorageRoot(group.id)
        let context = AutomationRequestContext(
            principal: .init(id: "local-owner", kind: .commandLine, displayName: "Owner",
                             scopes: [.profileRead, .tabRead, .tabWrite], boundary: .init()),
            transport: .commandLine, remoteAddress: "local"
        )
        let profiles = try await runtime.handle(.init(name: AutomationCommandName.profileList), context: context)
        guard case let .array(items) = profiles else {
            Issue.record("Missing public profile list")
            return
        }
        #expect(items.count == 1)
        #expect(items.first?.objectValue?["id"] == .string(normal.id.description))
        let tabs = try await runtime.handle(.init(name: AutomationCommandName.tabList), context: context)
        #expect(tabs == .array([]))
        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(.init(
                name: AutomationCommandName.tabGet,
                arguments: .object(["tabID": .string(tab.id.description)])
            ), context: context)
        }
        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(.init(
                name: AutomationCommandName.tabOpen,
                arguments: .object(["profileID": .string(group.id.description), "url": .string(url.absoluteString)])
            ), context: context)
        }
        await #expect(throws: GargantuaRuntimeError.self) {
            try await runtime.setExplicitDefaultProfile(group.id)
        }
        await #expect(throws: GargantuaRuntimeError.self) {
            try await runtime.dashboardSources(profileID: group.id)
        }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        try await runtime.deleteProfile(group.id)
        let state = await runtime.snapshot()
        #expect(state.profiles.map(\.id) == [normal.id])
        #expect(state.tabs.isEmpty)
        let disk = try Data(contentsOf: root.appendingPathComponent("Gargantua.sqlite3"))
        #expect(disk.range(of: Data(marker.utf8)) == nil)
    }

    @Test("launcher items normalize URLs and remain isolated to their profile")
    func launcherItemPersistenceAndValidation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let firstProfile = try await runtime.createProfile(name: "First")
        let secondProfile = try await runtime.createProfile(name: "Second")

        let item = try await runtime.saveLauncherItem(
            profileID: firstProfile.id,
            title: "  GitHub  ",
            urlText: "github.com"
        )
        #expect(item.title == "GitHub")
        #expect(item.url.absoluteString == "https://github.com")
        let persistedItems = try await runtime.launcherItems(profileID: firstProfile.id)
        let persistedItem = try #require(persistedItems.first)
        #expect(persistedItems.count == 1)
        #expect(persistedItem.id == item.id)
        #expect(persistedItem.profileID == firstProfile.id)
        #expect(persistedItem.title == item.title)
        #expect(persistedItem.url == item.url)
        #expect(persistedItem.sortOrder == item.sortOrder)
        #expect(try await runtime.launcherItems(profileID: secondProfile.id).isEmpty)

        await #expect(throws: GargantuaRuntimeError.self) {
            _ = try await runtime.saveLauncherItem(
                profileID: firstProfile.id,
                title: "Invalid",
                urlText: "https://user:secret@example.com"
            )
        }
        await #expect(throws: GargantuaRuntimeError.self) {
            try await runtime.deleteLauncherItem(id: item.id, profileID: secondProfile.id)
        }

        try await runtime.deleteLauncherItem(id: item.id, profileID: firstProfile.id)
        #expect(try await runtime.launcherItems(profileID: firstProfile.id).isEmpty)
    }

    @Test("profile deletion tombstone rejects new tabs until lifecycle cleanup completes")
    func profileDeletionTombstone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let profile = try await runtime.createProfile(name: "Deleting")
        let gate = DeletionGate()
        let lifecycle = await MainActor.run { BlockingProfileLifecycle(gate: gate) }
        await runtime.setProfileLifecycle(lifecycle)

        let deletion = Task { try await runtime.deleteProfile(profile.id) }
        await gate.waitUntilStarted()
        await #expect(throws: GargantuaRuntimeError.self) {
            try await runtime.openTab(profileID: profile.id, url: URL(string: "https://example.com"))
        }
        await gate.release()
        try await deletion.value
        #expect((await runtime.snapshot()).profiles.isEmpty)
    }

    @Test("auto-resolved open rechecks the destination profile's live Core deny")
    func resolvedOpenRechecksProfileDeny() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let profile = try await runtime.createProfile(name: "Denied default")
        try await runtime.setExplicitDefaultProfile(profile.id)
        let principalID = "resolved-open-client"
        try await runtime.ensureLocalOwnerAutomationGrant(principalID: principalID)
        let deny = PermissionGrant(
            subject: .cli(clientID: principalID),
            profileID: profile.id,
            scope: .tabsControl,
            resource: .profile(profile.id),
            decision: .deny,
            grantedBy: .user("local-owner")
        )
        try await runtime.core.upsertPermission(deny)
        try await runtime.repository.savePermissionGrant(deny)
        let context = AutomationRequestContext(
            principal: .init(
                id: principalID,
                kind: .commandLine,
                displayName: "Resolved open",
                scopes: [.tabWrite],
                boundary: .init(profileIDs: [profile.id.description])
            ),
            transport: .commandLine,
            remoteAddress: "local"
        )
        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(.init(
                name: AutomationCommandName.open,
                arguments: .object(["url": .string("https://example.com")])
            ), context: context)
        }
        #expect((await runtime.snapshot()).tabs.isEmpty)
    }

    @Test("only an unbounded human-owner credential can change the global external-open default")
    func globalDefaultRequiresOwnerCredential() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let profile = try await runtime.createProfile(name: "Default")
        let principalID = "default-owner"
        try await runtime.ensureLocalOwnerAutomationGrant(principalID: principalID)
        let command = AutomationCommand(
            name: AutomationCommandName.profileSelect,
            arguments: .object(["profileID": .string(profile.id.description)])
        )
        let bounded = AutomationRequestContext(
            principal: .init(
                id: principalID,
                kind: .commandLine,
                displayName: "Bounded owner",
                scopes: [.profileWrite],
                boundary: .init(profileIDs: [profile.id.description])
            ),
            transport: .commandLine,
            remoteAddress: "local"
        )
        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(command, context: bounded)
        }

        let owner = AutomationRequestContext(
            principal: .init(
                id: principalID,
                kind: .commandLine,
                displayName: "Owner",
                scopes: [.profileWrite]
            ),
            transport: .commandLine,
            remoteAddress: "local"
        )
        _ = try await runtime.handle(command, context: owner)
        #expect((await runtime.snapshot()).externalOpenPolicy.defaultProfile == .explicitlySelected(profile.id))
    }

    @Test("profile automation updates browser-specific settings and rejects unknown nested keys")
    func profileAutomationBrowserSettings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let profile = try await runtime.createProfile(name: "Browser settings")
        try await runtime.ensureLocalOwnerAutomationGrant()
        let context = AutomationRequestContext(
            principal: .init(
                id: "local-owner",
                kind: .commandLine,
                displayName: "Owner",
                scopes: [.profileWrite],
                boundary: .init(profileIDs: [profile.id.description])
            ),
            transport: .commandLine,
            remoteAddress: "local"
        )
        let response = try await runtime.handle(.init(
            name: AutomationCommandName.profileUpdate,
            arguments: .object([
                "profileID": .string(profile.id.description),
                "browserSettings": .object([
                    "webKit": .object(["linkPreviewsEnabled": .bool(false)]),
                    "chrome": .object([
                        "imagesEnabled": .bool(false),
                        "extensionsEnabled": .bool(false),
                    ]),
                ]),
            ])
        ), context: context)
        let browserSettings = response.objectValue?["browserSettings"]?.objectValue
        #expect(browserSettings?["chrome"]?.objectValue?["imagesEnabled"] == .bool(false))
        #expect(browserSettings?["webKit"]?.objectValue?["linkPreviewsEnabled"] == .bool(false))
        let updated = try #require((await runtime.snapshot()).profiles.first)
        #expect(!updated.browserSettings.webKit.linkPreviewsEnabled)
        #expect(!updated.browserSettings.chrome.imagesEnabled)
        #expect(!updated.browserSettings.chrome.extensionsEnabled)

        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(.init(
                name: AutomationCommandName.profileUpdate,
                arguments: .object([
                    "profileID": .string(profile.id.description),
                    "browserSettings": .object([
                        "chrome": .object(["unknownSetting": .bool(true)]),
                    ]),
                ])
            ), context: context)
        }
    }

    @Test("audit events are queryable only through the scoped command path")
    func auditListing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let profile = try await runtime.createProfile(name: "Audited")
        try await runtime.ensureLocalOwnerAutomationGrant()
        try await runtime.repository.appendAuditEvent(.init(
            actor: .cli(clientID: "local-owner"),
            action: "tab.navigate",
            resource: .init(kind: "tab", identifier: "redacted-test-tab"),
            profileID: profile.id,
            outcome: .succeeded,
            metadata: ["requestID": .string("request-1")]
        ))
        let principal = AutomationPrincipal(
            id: "local-owner",
            kind: .commandLine,
            displayName: "Owner",
            scopes: [.auditRead]
        )
        let result = try await runtime.handle(
            .init(
                name: AutomationCommandName.auditList,
                arguments: .object(["profileID": .string(profile.id.description)])
            ),
            context: .init(principal: principal, transport: .commandLine, remoteAddress: "local")
        )
        #expect(result.arrayValue?.count == 1)
        #expect(result.arrayValue?.first?.objectValue?["action"]?.stringValue == "tab.navigate")
        try await runtime.core.upsertPermission(.init(
            subject: .cli(clientID: "local-owner"), profileID: profile.id, scope: .auditRead,
            resource: .profile(profile.id), decision: .deny, grantedBy: .user("local-owner")
        ))
        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(
                .init(name: AutomationCommandName.auditList,
                      arguments: .object(["profileID": .string(profile.id.description)])),
                context: .init(principal: principal, transport: .commandLine, remoteAddress: "local")
            )
        }
    }

    @Test("server stop returns a response before lifecycle owners close the transport")
    func serverStopHasResponseDrainWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        try await runtime.ensureLocalOwnerAutomationGrant()
        var events = await runtime.events().makeAsyncIterator()
        let context = AutomationRequestContext(
            principal: .init(
                id: "local-owner",
                kind: .commandLine,
                displayName: "Owner",
                scopes: [.serverControl]
            ),
            transport: .commandLine,
            remoteAddress: "local"
        )
        let clock = ContinuousClock()
        let started = clock.now

        let result = try await runtime.handle(
            .init(name: AutomationCommandName.serverStop),
            context: context
        )

        #expect(result["status"]?.stringValue == "stopping")
        if case .serverStopRequested? = await events.next() {
            // Expected after the response drain window.
        } else {
            Issue.record("Expected the delayed server-stop lifecycle event")
        }
        #expect(started.duration(to: clock.now) >= .milliseconds(400))
    }

    @Test("profiles and tabs survive a runtime restart")
    func persistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profileID: ProfileID
        let tabID: TabID
        do {
            let first = try await GargantuaRuntime.open(at: root)
            let profile = try await first.createProfile(name: "Development", preferredEngine: .chromium)
            let url = try #require(URL(string: "https://example.com/docs"))
            let tab = try await first.openTab(profileID: profile.id, url: url, engineID: .chromium)
            profileID = profile.id
            tabID = tab.id
        }

        let reopened = try await GargantuaRuntime.open(at: root)
        let snapshot = await reopened.snapshot()
        #expect(snapshot.profiles.first?.id == profileID)
        #expect(snapshot.tabs.first?.id == tabID)
        #expect(snapshot.tabs.first?.engineID == .chromium)
    }

    @Test("navigation completion persists tab and one idempotent history entry with later title updates")
    func atomicNavigationHistoryAndTitle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let tabID: TabID
        do {
            let runtime = try await GargantuaRuntime.open(at: root)
            let profile = try await runtime.createProfile(name: "History")
            let url = try #require(URL(string: "https://example.com/final"))
            let tab = try await runtime.openTab(profileID: profile.id, url: url)
            tabID = tab.id
            let navigationID = UUID()
            try await runtime.updateNavigation(
                tabID: tab.id,
                url: url,
                title: "",
                loadingState: .loading,
                navigationID: navigationID,
                replaySafety: .safeGET
            )
            try await runtime.updateNavigation(
                tabID: tab.id,
                url: url,
                title: "Initial title",
                loadingState: .complete,
                transition: .redirect,
                navigationID: navigationID,
                replaySafety: .safeGET
            )
            let firstHistory = try #require((await runtime.snapshot()).history.first)
            try await runtime.updateNavigation(
                tabID: tab.id,
                url: url,
                title: "Updated title",
                loadingState: .complete,
                transition: .redirect,
                navigationID: navigationID,
                replaySafety: .safeGET
            )
            let snapshot = await runtime.snapshot()
            #expect(snapshot.history.count == 1)
            #expect(snapshot.history.first?.id == HistoryEntryID(rawValue: navigationID))
            #expect(snapshot.history.first?.title == "Updated title")
            #expect(snapshot.history.first?.visitedAt == firstHistory.visitedAt)
            #expect(snapshot.tabs.first(where: { $0.id == tab.id })?.title == "Updated title")
            #expect(snapshot.tabs.first(where: { $0.id == tab.id })?.replaySafety == .safeGET)
        }

        let reopened = try await GargantuaRuntime.open(at: root)
        let durable = await reopened.snapshot()
        #expect(durable.history.count == 1)
        #expect(durable.history.first?.title == "Updated title")
        #expect(durable.tabs.first(where: { $0.id == tabID })?.title == "Updated title")
    }

    @Test("opening and closing a tab persists the owning window consistently")
    func atomicTabAndWindowPersistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let runtime = try await GargantuaRuntime.open(at: root)
            let profile = try await runtime.createProfile(name: "Atomic")
            let tab = try await runtime.openTab(
                profileID: profile.id,
                url: URL(string: "https://example.com")
            )
            let openedWindow = try #require(try await runtime.repository.window(id: tab.windowID))
            #expect(openedWindow.tabIDs == [tab.id])
            #expect(openedWindow.selectedTabID == tab.id)

            try await runtime.closeTab(tab.id)
            #expect(try await runtime.repository.tab(id: tab.id) == nil)
            let closedWindow = try #require(try await runtime.repository.window(id: tab.windowID))
            #expect(closedWindow.tabIDs.isEmpty)
            #expect(closedWindow.selectedTabID == nil)
        }

        let reopened = try await GargantuaRuntime.open(at: root)
        let snapshot = await reopened.snapshot()
        #expect(snapshot.tabs.isEmpty)
        #expect(snapshot.windows.first?.tabIDs.isEmpty == true)
    }

    @Test("automation resource boundary is enforced after scope authorization")
    func automationBoundary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let profile = try await runtime.createProfile(name: "Private")
        let principal = AutomationPrincipal(
            id: "limited-agent",
            kind: .mcpAgent,
            displayName: "Limited",
            scopes: [.profileRead],
            boundary: .init(profileIDs: [UUID().uuidString.lowercased()])
        )
        let context = AutomationRequestContext(
            principal: principal,
            transport: .mcp,
            remoteAddress: "stdio"
        )
        let command = AutomationCommand(
            name: AutomationCommandName.profileGet,
            arguments: .object(["profileID": .string(profile.id.description)])
        )
        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(command, context: context)
        }
    }

    @Test("tab and origin boundaries filter list results and deny direct lookup")
    func tabAndOriginBoundary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let profile = try await runtime.createProfile(name: "Bounded")
        let allowedTab = try await runtime.openTab(
            profileID: profile.id,
            url: URL(string: "https://example.com/allowed")
        )
        let deniedTab = try await runtime.openTab(
            profileID: profile.id,
            url: URL(string: "https://other.example/denied")
        )
        let principal = AutomationPrincipal(
            id: "tab-reader",
            kind: .mcpAgent,
            displayName: "Tab reader",
            scopes: [.tabRead],
            boundary: .init(
                profileIDs: [profile.id.description],
                tabIDs: [allowedTab.id.description, deniedTab.id.description],
                origins: ["HTTPS://EXAMPLE.COM/"]
            )
        )
        let context = AutomationRequestContext(principal: principal, transport: .mcp, remoteAddress: "stdio")
        let listed = try await runtime.handle(
            AutomationCommand(name: AutomationCommandName.tabList),
            context: context
        )
        let tabs = try #require(listed.arrayValue)
        #expect(tabs.count == 1)
        #expect(tabs.first?["id"]?.stringValue == allowedTab.id.description)

        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(
                AutomationCommand(
                    name: AutomationCommandName.tabGet,
                    arguments: .object(["tabID": .string(deniedTab.id.description)])
                ),
                context: context
            )
        }
    }

    @Test("origin boundaries constrain every direct navigation target")
    func originBoundaryConstrainsNavigationTargets() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let profile = try await runtime.createProfile(name: "Origin bounded")
        let principal = AutomationPrincipal(
            id: "origin-writer",
            kind: .mcpAgent,
            displayName: "Origin writer",
            scopes: [.tabWrite],
            boundary: .init(
                profileIDs: [profile.id.description],
                origins: ["HTTPS://EXAMPLE.COM:443/"]
            )
        )
        let context = AutomationRequestContext(principal: principal, transport: .mcp, remoteAddress: "stdio")

        let opened = try await runtime.handle(.init(
            name: AutomationCommandName.tabOpen,
            arguments: .object([
                "profileID": .string(profile.id.description),
                "url": .string("https://example.com/allowed"),
            ])
        ), context: context)
        let tabID = try #require(opened["id"]?.stringValue)

        for command in [
            AutomationCommand(
                name: AutomationCommandName.tabOpen,
                arguments: .object([
                    "profileID": .string(profile.id.description),
                    "url": .string("https://other.example/denied"),
                ])
            ),
            AutomationCommand(
                name: AutomationCommandName.open,
                arguments: .object([
                    "profileID": .string(profile.id.description),
                    "url": .string("https://other.example/denied"),
                ])
            ),
            AutomationCommand(
                name: AutomationCommandName.tabNavigate,
                arguments: .object([
                    "tabID": .string(tabID),
                    "url": .string("https://other.example/denied"),
                ])
            ),
        ] {
            await #expect(throws: AutomationCommandError.self) {
                try await runtime.handle(command, context: context)
            }
        }
        let uuid = try #require(UUID(uuidString: tabID))
        #expect(await runtime.core.tab(id: TabID(rawValue: uuid))?.url?.host == "example.com")

        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(.init(
                name: AutomationCommandName.tabOpen,
                arguments: .object(["profileID": .string(profile.id.description)])
            ), context: context)
        }

        let malformedBoundary = AutomationRequestContext(
            principal: .init(
                id: "malformed-origin",
                kind: .mcpAgent,
                displayName: "Malformed origin",
                scopes: [.tabWrite],
                boundary: .init(profileIDs: [profile.id.description], origins: ["https://example.com/path"])
            ),
            transport: .mcp,
            remoteAddress: "stdio"
        )
        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(.init(
                name: AutomationCommandName.tabOpen,
                arguments: .object([
                    "profileID": .string(profile.id.description),
                    "url": .string("https://example.com/allowed"),
                ])
            ), context: malformedBoundary)
        }
    }

    @Test("negative structured-data schema versions are rejected before unsigned conversion")
    func negativeSchemaVersionIsRejected() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let profile = try await runtime.createProfile(name: "Data")
        let principalID = "negative-version-client"
        try await runtime.ensureLocalOwnerAutomationGrant(principalID: principalID)
        let principal = AutomationPrincipal(
            id: principalID,
            kind: .commandLine,
            displayName: "Schema version client",
            scopes: [.dataWrite]
        )
        let context = AutomationRequestContext(
            principal: principal,
            transport: .commandLine,
            remoteAddress: "local"
        )
        let command = AutomationCommand(
            name: AutomationCommandName.dataPut,
            arguments: .object([
                "profileID": .string(profile.id.description),
                "namespace": .string("com.example.schema"),
                "key": .string("negative"),
                "schemaVersion": .integer(-1),
                "value": .object(["safe": .bool(true)]),
            ])
        )
        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(command, context: context)
        }
        let namespace = try DataNamespace(rawValue: "com.example.schema")
        let record = try await runtime.repository.arbitraryData(
            profileID: profile.id,
            namespace: namespace,
            owner: .agent(principalID),
            key: "negative"
        )
        #expect(record == nil)
    }

    @Test("namespace-specific Core denies override a broad automation grant")
    func namespaceCoreDenyOverridesBroadGrant() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let profile = try await runtime.createProfile(name: "Data deny")
        let principalID = "namespace-denied-client"
        try await runtime.ensureLocalOwnerAutomationGrant(principalID: principalID)
        let deniedNamespace = try DataNamespace(rawValue: "com.example.denied")
        let deny = PermissionGrant(
            subject: .cli(clientID: principalID),
            profileID: profile.id,
            scope: .structuredDataWrite,
            resource: .data(namespace: deniedNamespace),
            decision: .deny,
            grantedBy: .user("local-owner")
        )
        try await runtime.core.upsertPermission(deny)
        try await runtime.repository.savePermissionGrant(deny)
        let readDeny = PermissionGrant(
            subject: .cli(clientID: principalID),
            profileID: profile.id,
            scope: .structuredDataRead,
            resource: .data(namespace: deniedNamespace),
            decision: .deny,
            grantedBy: .user("local-owner")
        )
        try await runtime.core.upsertPermission(readDeny)
        try await runtime.repository.savePermissionGrant(readDeny)
        let context = AutomationRequestContext(
            principal: .init(
                id: principalID,
                kind: .commandLine,
                displayName: "Namespace denied",
                scopes: [.dataWrite],
                boundary: .init(profileIDs: [profile.id.description])
            ),
            transport: .commandLine,
            remoteAddress: "local"
        )

        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(.init(
                name: AutomationCommandName.dataPut,
                arguments: .object([
                    "profileID": .string(profile.id.description),
                    "namespace": .string(deniedNamespace.rawValue),
                    "key": .string("secret"),
                    "value": .string("must-not-write"),
                ])
            ), context: context)
        }
        #expect(try await runtime.repository.arbitraryData(
            profileID: profile.id,
            namespace: deniedNamespace,
            owner: .agent(principalID),
            key: "secret"
        ) == nil)

        _ = try await runtime.handle(.init(
            name: AutomationCommandName.dataPut,
            arguments: .object([
                "profileID": .string(profile.id.description),
                "namespace": .string("com.example.allowed"),
                "key": .string("public"),
                "value": .string("written"),
            ])
        ), context: context)

        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(.init(
                name: AutomationCommandName.dataList,
                arguments: .object(["profileID": .string(profile.id.description)])
            ), context: context)
        }
        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(.init(
                name: AutomationCommandName.dataList,
                arguments: .object([
                    "profileID": .string(profile.id.description),
                    "namespace": .string(deniedNamespace.rawValue),
                ])
            ), context: context)
        }
    }

    @Test("user-selected workspace grants survive restart and profile deletion revokes them")
    func workspaceGrantPersistence() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspaceRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: support)
            try? FileManager.default.removeItem(at: workspaceRoot)
        }
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        let profileID: ProfileID
        let grantID: WorkspaceID
        do {
            let first = try await GargantuaRuntime.open(at: support)
            let profile = try await first.createProfile(name: "Workspace")
            profileID = profile.id
            let grant = try await first.registerUserSelectedWorkspace(
                profileID: profile.id,
                root: workspaceRoot,
                permissions: [.list, .read, .search, .write],
                displayName: "Sources"
            )
            grantID = grant.id
        }

        do {
            let reopened = try await GargantuaRuntime.open(at: support)
            let restored = await reopened.workspaceGrants(profileID: profileID)
            #expect(restored.map(\.id) == [grantID])
            #expect(restored.first?.displayName == "Sources")
            try await reopened.deleteProfile(profileID)
            #expect(await reopened.workspaceGrants().isEmpty)
        }
        let final = try await GargantuaRuntime.open(at: support)
        #expect(await final.workspaceGrants().isEmpty)
    }

    @Test("profile deletion fails closed when private storage cannot be removed")
    func profileDeletionKeepsRetryAuthority() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let runtime = try await GargantuaRuntime.open(at: support)
        let profile = try await runtime.createProfile(name: "Privacy")
        let profileRoot = await runtime.profileStorageRoot(profile.id)
        let marker = profileRoot.appendingPathComponent("undeletable-private-state")
        try Data("secret".utf8).write(to: marker, options: .atomic)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: marker.path)

        var deletionFailed = false
        do {
            try await runtime.deleteProfile(profile.id)
        } catch {
            deletionFailed = true
        }
        #expect(deletionFailed)
        #expect(await runtime.core.profile(id: profile.id) != nil)
        #expect(try await runtime.repository.profile(id: profile.id) != nil)

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: marker.path)
        try await runtime.deleteProfile(profile.id)
        #expect(await runtime.core.profile(id: profile.id) == nil)
        #expect(try await runtime.repository.profile(id: profile.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: profileRoot.path))
    }

    @Test("missing workspace roots remain visible but unusable until revoked or reselected")
    func unavailableWorkspaceGrantLifecycle() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspaceRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: support)
            try? FileManager.default.removeItem(at: workspaceRoot)
        }
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        let profileID: ProfileID
        let grantID: WorkspaceID
        do {
            let first = try await GargantuaRuntime.open(at: support)
            let profile = try await first.createProfile(name: "Unavailable")
            profileID = profile.id
            let grant = try await first.registerUserSelectedWorkspace(
                profileID: profile.id,
                root: workspaceRoot,
                permissions: [.list, .read]
            )
            grantID = grant.id
            try FileManager.default.removeItem(at: workspaceRoot)
        }

        let reopened = try await GargantuaRuntime.open(at: support)
        #expect(await reopened.workspaceGrants(profileID: profileID).map(\.id) == [grantID])
        #expect(await reopened.workspaces.isAvailable(grantID) == false)
        await #expect(throws: WorkspaceError.staleSecurityScopedBookmark) {
            try await reopened.workspaces.list(grantID)
        }
        try await reopened.revokeWorkspace(grantID)
        #expect(await reopened.workspaceGrants(profileID: profileID).isEmpty)
    }

    @Test("workspace automation enforces profile, root, path, operation, and live Core grants")
    func workspaceAutomationBoundaries() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspaceRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: support)
            try? FileManager.default.removeItem(at: workspaceRoot)
        }
        try FileManager.default.createDirectory(at: workspaceRoot.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: workspaceRoot.appendingPathComponent("outside.txt"))
        let runtime = try await GargantuaRuntime.open(at: support)
        let profile = try await runtime.createProfile(name: "Scoped")
        let grant = try await runtime.registerUserSelectedWorkspace(
            profileID: profile.id,
            root: workspaceRoot,
            permissions: [.list, .read, .search, .write, .terminal]
        )
        let principalID = "workspace-owner"
        try await runtime.ensureLocalOwnerAutomationGrant(principalID: principalID)
        let principal = AutomationPrincipal(
            id: principalID,
            kind: .commandLine,
            displayName: "Workspace owner",
            scopes: [.workspaceRead, .workspaceWrite, .workspaceTerminal],
            boundary: .init(
                profileIDs: [profile.id.description],
                workspaceRootIDs: [grant.id.rawValue],
                workspacePathPrefixes: [grant.id.rawValue: ["src"]]
            )
        )
        let context = AutomationRequestContext(principal: principal, transport: .commandLine, remoteAddress: "local")

        _ = try await runtime.handle(.init(
            name: AutomationCommandName.workspaceWrite,
            arguments: .object([
                "workspaceRootID": .string(grant.id.rawValue),
                "path": .string("src/readme.txt"),
                "content": .string("hello needle"),
            ])
        ), context: context)
        let tree = try await runtime.handle(.init(
            name: AutomationCommandName.workspaceTree,
            arguments: .object([
                "workspaceRootID": .string(grant.id.rawValue),
                "path": .string("src"),
            ])
        ), context: context)
        #expect(tree.arrayValue?.contains(where: { $0["path"]?.stringValue == "src/readme.txt" }) == true)
        let matches = try await runtime.handle(.init(
            name: AutomationCommandName.workspaceSearch,
            arguments: .object([
                "workspaceRootID": .string(grant.id.rawValue),
                "path": .string("src"),
                "query": .string("needle"),
            ])
        ), context: context)
        #expect(matches.arrayValue?.count == 1)
        let diff = try await runtime.handle(.init(
            name: AutomationCommandName.workspaceDiff,
            arguments: .object([
                "workspaceRootID": .string(grant.id.rawValue),
                "path": .string("src/readme.txt"),
                "content": .string("changed"),
            ])
        ), context: context)
        #expect(diff["diff"]?.stringValue?.contains("-hello needle") == true)
        let terminal = try await runtime.handle(.init(
            name: AutomationCommandName.workspaceTerminal,
            arguments: .object([
                "workspaceRootID": .string(grant.id.rawValue),
                "path": .string("src"),
                "command": .array([.string("git"), .string("--version")]),
            ])
        ), context: context)
        #expect(terminal["exitCode"]?.integerValue == 0)
        #expect(terminal["stdout"]?.stringValue?.contains("git version") == true)

        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(.init(
                name: AutomationCommandName.workspaceRead,
                arguments: .object([
                    "workspaceRootID": .string(grant.id.rawValue),
                    "path": .string("outside.txt"),
                ])
            ), context: context)
        }
        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(.init(
                name: AutomationCommandName.workspaceTerminal,
                arguments: .object([
                    "workspaceRootID": .string(grant.id.rawValue),
                    "path": .string("../"),
                    "command": .array([.string("git"), .string("--version")]),
                ])
            ), context: context)
        }
        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(.init(
                name: AutomationCommandName.workspaceRead,
                arguments: .object([
                    "workspaceRootID": .string(grant.id.rawValue),
                    "path": .string("src/../../outside.txt"),
                ])
            ), context: context)
        }

        let roots = try await runtime.handle(.init(name: AutomationCommandName.workspaceGrantList), context: context)
        #expect(roots.arrayValue?.first?["workspaceRootID"]?.stringValue == grant.id.rawValue)
        #expect(roots.arrayValue?.first?["rootPath"] == nil)
    }

    @Test("dashboard and MCP principals cannot mint workspace roots")
    func workspaceRegistrationRequiresUserSelection() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspaceRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: support)
            try? FileManager.default.removeItem(at: workspaceRoot)
        }
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        let runtime = try await GargantuaRuntime.open(at: support)
        let profile = try await runtime.createProfile(name: "No raw page grants")
        let principal = AutomationPrincipal(
            id: UUID().uuidString,
            kind: .dashboard,
            displayName: "Dashboard",
            scopes: [.workspaceManage]
        )
        let context = AutomationRequestContext(principal: principal, transport: .internalCall, remoteAddress: "dashboard")
        await #expect(throws: AutomationCommandError.self) {
            try await runtime.handle(.init(
                name: AutomationCommandName.workspaceRegister,
                arguments: .object([
                    "profileID": .string(profile.id.description),
                    "rootPath": .string(workspaceRoot.path),
                    "userSelected": .bool(true),
                    "permissions": .array([.string("read")]),
                ])
            ), context: context)
        }
        #expect(await runtime.workspaceGrants().isEmpty)
    }

    @Test("automation editor start never exposes its loopback token or endpoint")
    func workspaceEditorAutomationIsOpaque() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspaceRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: support)
            try? FileManager.default.removeItem(at: workspaceRoot)
        }
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        let executable = workspaceRoot.appendingPathComponent("fake-openvscode")
        try Data("#!/bin/sh\nsleep 5\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let runtime = try await GargantuaRuntime.open(at: support)
        let profile = try await runtime.createProfile(name: "Editor")
        let grant = try await runtime.registerUserSelectedWorkspace(
            profileID: profile.id,
            root: workspaceRoot,
            permissions: [.editor]
        )
        try await runtime.configureWorkspaceEditor(executable: executable)
        let principalID = "editor-owner"
        try await runtime.ensureLocalOwnerAutomationGrant(principalID: principalID)
        let context = AutomationRequestContext(
            principal: .init(
                id: principalID,
                kind: .commandLine,
                displayName: "Editor owner",
                scopes: [.workspaceManage],
                boundary: .init(profileIDs: [profile.id.description], workspaceRootIDs: [grant.id.rawValue])
            ),
            transport: .commandLine,
            remoteAddress: "local"
        )
        let started = try await runtime.handle(.init(
            name: AutomationCommandName.workspaceEditorStart,
            arguments: .object(["workspaceRootID": .string(grant.id.rawValue)])
        ), context: context)
        #expect(started["sessionID"]?.stringValue != nil)
        #expect(started["endpoint"] == nil)
        #expect(started["token"] == nil)
        _ = try await runtime.handle(.init(
            name: AutomationCommandName.workspaceEditorStop,
            arguments: .object(["workspaceRootID": .string(grant.id.rawValue)])
        ), context: context)
    }
}
