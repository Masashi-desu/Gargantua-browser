import Foundation
import XCTest
@testable import GargantuaCore

final class BrowserCoreTests: XCTestCase {
    func testLocalPathsAreOnlyAvailableToTheNativeAddressField() async throws {
        let state = EngineIndependentBrowserState()
        let path = "/tmp/資料 A #1 %20.txt"
        for input in [path, "\"\(path)\"", URL(fileURLWithPath: path).absoluteString] {
            let destination = try await state.resolveNativeAddress(input)
            XCTAssertEqual(destination, .localPath(path))
            let webOnly = try? await state.parseAddress(input)
            XCTAssertNil(webOnly)
        }
        for input in ["file://remote/share", "file:relative", "file:///tmp/%00", "//server/share"] {
            let destination = try? await state.resolveNativeAddress(input)
            XCTAssertNil(destination)
        }
        for input in ["localhost:8080/path", "example.com", "a regular search"] {
            let destination = try await state.resolveNativeAddress(input)
            let expected = try await state.parseAddress(input)
            XCTAssertEqual(destination, .url(expected))
        }
    }

    func testGargantuaInternalURLsRoundTripToStableRoutes() throws {
        XCTAssertEqual(GargantuaInternalURL.destination(for: GargantuaInternalURL.agents), .agents)
        XCTAssertEqual(GargantuaInternalURL.url(for: .agents).absoluteString, "gargantua://agents")
        for variant in ["?prompt=x", "#send", "/send", ":42"] {
            XCTAssertNil(GargantuaInternalURL.destination(for: try XCTUnwrap(URL(string: "gargantua://agents" + variant))))
        }
        XCTAssertEqual(
            GargantuaInternalURL.destination(for: GargantuaInternalURL.dashboard),
            .dashboard
        )
        XCTAssertEqual(
            GargantuaInternalURL.destination(for: GargantuaInternalURL.settings()),
            .settings(.profile)
        )
        XCTAssertEqual(
            GargantuaInternalURL.settings().absoluteString,
            "gargantua://settings/profile"
        )
        XCTAssertEqual(GargantuaInternalURL.url(for: .settingsHome).absoluteString, "gargantua://settings")
        for root in ["gargantua://settings", "gargantua://settings/"] {
            XCTAssertEqual(GargantuaInternalURL.destination(for: try XCTUnwrap(URL(string: root))), .settingsHome)
        }
        XCTAssertEqual(
            GargantuaInternalURL.settings(.routing).absoluteString,
            "gargantua://settings/routing"
        )

        for page in InternalSettingsPage.allCases {
            let url = GargantuaInternalURL.settings(page)
            XCTAssertEqual(GargantuaInternalURL.destination(for: url), .settings(page))
            XCTAssertEqual(
                GargantuaInternalURL.url(for: .settings(page)),
                url
            )
        }
    }

    func testGargantuaInternalURLsRejectUnknownOrAmbiguousRoutes() throws {
        let invalidValues = [
            "gargantua://unknown",
            "gargantua://dashboard/nested",
            "gargantua://settings/unknown",
            "gargantua://settings/profile/extra",
            "gargantua://settings?section=profile",
            "gargantua://user@settings",
            "https://settings",
        ]

        for value in invalidValues {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertNil(GargantuaInternalURL.destination(for: url), value)
        }
    }

    func testLegacyBookmarkPayloadDefaultsToBookmarkBar() throws {
        let bookmark = Bookmark(
            profileID: ProfileID(),
            root: .other,
            title: "Legacy",
            url: try XCTUnwrap(URL(string: "https://example.com"))
        )
        let encoded = try JSONEncoder().encode(bookmark)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        payload.removeValue(forKey: "root")

        let decoded = try JSONDecoder().decode(
            Bookmark.self,
            from: JSONSerialization.data(withJSONObject: payload)
        )

        XCTAssertEqual(decoded.root, .bar)
    }

    func testBookmarkFoldersCannotContainCycles() async throws {
        let state = EngineIndependentBrowserState()
        let profile = BrowserProfile(name: "Bookmarks")
        try await state.addProfile(profile)
        var parent = Bookmark(profileID: profile.id, title: "Parent")
        let child = Bookmark(profileID: profile.id, parentID: parent.id, title: "Child")
        try await state.upsertBookmark(parent)
        try await state.upsertBookmark(child)

        parent.parentID = child.id
        do {
            try await state.upsertBookmark(parent)
            XCTFail("A bookmark folder cycle must be rejected")
        } catch let error as BrowserCoreError {
            guard case .invalidReference = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testAddressNavigationKeepsCurrentEngineWithinProfileAndUsesExplicitRoutingChoices() async throws {
        let state = EngineIndependentBrowserState()
        let currentProfileID = ProfileID()
        let otherProfileID = ProfileID()

        let choice1 = try await state.resolveEngine(
            ruledEngineID: nil,
            currentProfileID: currentProfileID,
            currentEngineID: .chromium,
            targetProfileID: currentProfileID,
            targetPreferredEngineID: .webkit
        )
        XCTAssertEqual(
            choice1,
            .chromium,
            "A dashboard search must remain on the engine selected for its current tab"
        )
        let choice2 = try await state.resolveEngine(
            ruledEngineID: nil,
            currentProfileID: currentProfileID,
            currentEngineID: .chromium,
            targetProfileID: otherProfileID,
            targetPreferredEngineID: .webkit
        )
        XCTAssertEqual(
            choice2,
            .webkit
        )
        let choice3 = try await state.resolveEngine(
            ruledEngineID: .chromium,
            currentProfileID: currentProfileID,
            currentEngineID: .webkit,
            targetProfileID: otherProfileID,
            targetPreferredEngineID: .webkit
        )
        XCTAssertEqual(
            choice3,
            .chromium
        )
    }

    func testExternalOpenRequiresSelectionWithoutExplicitConfiguration() async throws {
        let state = EngineIndependentBrowserState()
        let first = BrowserProfile(name: "Personal", createdAt: Date(timeIntervalSince1970: 1))
        let second = BrowserProfile(name: "Work", createdAt: Date(timeIntervalSince1970: 2))
        try await state.addProfile(first)
        try await state.addProfile(second)

        let request = ExternalOpenRequest(
            url: try XCTUnwrap(URL(string: "https://example.com")),
            source: .airDrop
        )
        let decision = await state.resolveExternalOpen(request)

        guard case .requiresUserSelection(let ids, let engine, let rule) = decision else {
            return XCTFail("An unconfigured external open must require user selection")
        }
        XCTAssertEqual(ids, [first.id, second.id])
        XCTAssertNil(engine)
        XCTAssertNil(rule)
    }

    func testOnlyExplicitlyApprovedURLRuleIsApplied() async throws {
        let profile = BrowserProfile(name: "Compatibility")
        let state = EngineIndependentBrowserState(
            externalOpenPolicy: ExternalOpenPolicy(urlRuleHandling: .explicitlyEnabled)
        )
        try await state.addProfile(profile)
        let unapproved = URLRoutingRule(
            pattern: .host("legacy.example", includeSubdomains: true),
            profileID: profile.id,
            engineID: .chromium,
            priority: 100,
            wasExplicitlyApproved: false
        )
        try await state.upsertURLRule(unapproved)
        let request = ExternalOpenRequest(
            url: try XCTUnwrap(URL(string: "https://app.legacy.example/path")),
            source: .externalApplication(bundleIdentifier: "com.example.sender")
        )

        guard case .requiresUserSelection = await state.resolveExternalOpen(request) else {
            return XCTFail("Unapproved rules must not route external URLs")
        }

        var approved = unapproved
        approved.wasExplicitlyApproved = true
        try await state.upsertURLRule(approved)
        let resolved = await state.resolveExternalOpen(request)
        guard case .resolved(let profileID, let engineID, let ruleID, let reason) = resolved else {
            return XCTFail("Approved rule should resolve")
        }
        XCTAssertEqual(profileID, profile.id)
        XCTAssertEqual(engineID, .chromium)
        XCTAssertEqual(ruleID, approved.id)
        XCTAssertEqual(reason, .explicitURLRule)
    }

    func testConflictingRulesAtTheSamePriorityRequireSelection() async throws {
        let state = EngineIndependentBrowserState()
        let first = BrowserProfile(name: "First")
        let second = BrowserProfile(name: "Second")
        try await state.addProfile(first)
        try await state.addProfile(second)
        try await state.upsertURLRule(.init(
            pattern: .host("example.com", includeSubdomains: true),
            profileID: first.id,
            priority: 50,
            wasExplicitlyApproved: true
        ))
        try await state.upsertURLRule(.init(
            pattern: .host("example.com", includeSubdomains: true),
            profileID: second.id,
            priority: 50,
            wasExplicitlyApproved: true
        ))
        try await state.setExternalOpenPolicy(.init(urlRuleHandling: .explicitlyEnabled))

        let decision = await state.resolveExternalOpen(.init(
            url: URL(string: "https://example.com")!,
            source: .airDrop
        ))
        guard case let .requiresUserSelection(ids, _, matchedRule) = decision else {
            return XCTFail("Conflicting rules must not choose a profile")
        }
        XCTAssertEqual(Set(ids), [first.id, second.id])
        XCTAssertNil(matchedRule)
    }

    func testEngineSwitchCarriesURLAndSharedResourcesUntilCommit() async throws {
        let t0 = Date(timeIntervalSince1970: 100)
        let t1 = Date(timeIntervalSince1970: 101)
        let t2 = Date(timeIntervalSince1970: 102)
        let state = EngineIndependentBrowserState()
        let profile = BrowserProfile(name: "Test", preferredEngine: .webkit, createdAt: t0, updatedAt: t0)
        try await state.addProfile(profile)
        let window = try await state.createWindow(profileID: profile.id, at: t0)
        let tab = try await state.openTab(
            in: window.id,
            url: try XCTUnwrap(URL(string: "https://example.com")),
            at: t0
        )
        let resource = SharedResourceReference(
            cacheKey: "sha256:abc",
            url: try XCTUnwrap(URL(string: "https://example.com/app.js")),
            contentHash: "abc",
            validationTag: "etag"
        )
        try await state.updateNavigation(
            tabID: tab.id,
            url: try XCTUnwrap(URL(string: "https://example.com/page")),
            title: "Example",
            loadingState: .complete,
            sharedResources: [resource],
            at: t1
        )

        let plan = try await state.prepareEngineSwitch(tabID: tab.id, to: .chromium, at: t2)
        XCTAssertEqual(plan.sourceEngineID, .webkit)
        XCTAssertEqual(plan.targetEngineID, .chromium)
        XCTAssertEqual(plan.url.absoluteString, "https://example.com/page")
        XCTAssertEqual(plan.sharedResources, [resource])
        let beforeCommit = await state.tab(id: tab.id)
        XCTAssertEqual(beforeCommit?.engineID, .webkit)

        try await state.commitEngineSwitch(plan, at: t2)
        let afterCommit = await state.tab(id: tab.id)
        XCTAssertEqual(afterCommit?.engineID, .chromium)
    }

    func testCacheReferencesCannotOverwriteNavigationBetweenSelectionAndPreparation() async throws {
        let state = EngineIndependentBrowserState()
        let profile = BrowserProfile(name: "Test", preferredEngine: .webkit)
        try await state.addProfile(profile)
        let window = try await state.createWindow(profileID: profile.id)
        let original = try await state.openTab(
            in: window.id, url: try XCTUnwrap(URL(string: "https://example.test/start"))
        )
        let next = try XCTUnwrap(URL(string: "https://example.test/next"))
        let resource = SharedResourceReference(cacheKey: "asset", url: next.appending(path: "app.js"))
        try await state.updateNavigation(
            tabID: original.id, url: next, title: "Latest", loadingState: .complete, sharedResources: []
        )
        for references in [[], [resource]] {
            do {
                _ = try await state.prepareEngineSwitch(
                    tabID: original.id, to: .chromium, expectedRevision: original.revision,
                    sharedResources: references
                )
                XCTFail("A stale tab revision must not authorize a switch")
            } catch {
                XCTAssertEqual(error as? BrowserCoreError, .revisionConflict(current: original.revision + 1))
            }
        }
        let stored = await state.tab(id: original.id)
        let live = try XCTUnwrap(stored)
        XCTAssertEqual(live.url, next)
        XCTAssertEqual(live.title, "Latest")
        XCTAssertEqual(live.sharedResources, [])
        XCTAssertEqual(live.revision, original.revision + 1)
        let plan = try await state.prepareEngineSwitch(
            tabID: live.id, to: .chromium, expectedRevision: live.revision, sharedResources: [resource]
        )
        XCTAssertEqual(plan.expectedRevision, live.revision + 1)
        XCTAssertEqual(plan.sharedResources, [resource])
        try await state.commitEngineSwitch(plan)
        let switched = await state.tab(id: original.id)
        XCTAssertEqual(switched?.engineID, .chromium)
        XCTAssertEqual(switched?.url, next)
    }

    func testDashboardEngineSwitchKeepsItsLogicalURLAndDoesNotCreateHistory() async throws {
        let state = EngineIndependentBrowserState()
        let profile = BrowserProfile(name: "Dashboard", preferredEngine: .webkit)
        try await state.addProfile(profile)
        let window = try await state.createWindow(profileID: profile.id)
        let dashboardURL = try XCTUnwrap(URL(
            string: "gargantua-dashboard://\(profile.id.description)/index.html"
        ))
        let tab = try await state.openTab(
            in: window.id,
            url: dashboardURL,
            engineID: .webkit
        )

        let plan = try await state.prepareEngineSwitch(tabID: tab.id, to: .chromium)
        XCTAssertEqual(plan.url, dashboardURL)
        try await state.commitEngineSwitch(plan)

        let snapshot = await state.snapshot()
        XCTAssertEqual(snapshot.tabs.first(where: { $0.id == tab.id })?.url, dashboardURL)
        XCTAssertEqual(snapshot.tabs.first(where: { $0.id == tab.id })?.engineID, .chromium)
        XCTAssertTrue(snapshot.history.isEmpty)
    }

    func testDashboardEngineSwitchRejectsAReplacedAssetRevisionAtomically() async throws {
        let state = EngineIndependentBrowserState()
        let profile = BrowserProfile(name: "Dashboard", preferredEngine: .webkit)
        try await state.addProfile(profile)
        let original = DashboardDefinition(
            profileID: profile.id,
            name: "Home",
            assetRevision: "revision-a"
        )
        try await state.upsertDashboard(original)
        let window = try await state.createWindow(profileID: profile.id)
        let dashboardURL = try XCTUnwrap(URL(
            string: "gargantua-dashboard://\(profile.id.description)/index.html"
        ))
        let tab = try await state.openTab(in: window.id, url: dashboardURL, engineID: .webkit)
        let plan = try await state.prepareEngineSwitch(tabID: tab.id, to: .chromium)

        var replacement = original
        replacement.assetRevision = "revision-b"
        try await state.upsertDashboard(replacement)
        let expectation = DashboardRevisionExpectation(
            profileID: profile.id,
            dashboardID: original.id,
            assetRevision: "revision-a"
        )

        do {
            try await state.commitEngineSwitch(plan, expectedDashboard: expectation)
            XCTFail("A target built from stale dashboard code must not commit")
        } catch let error as BrowserCoreError {
            XCTAssertEqual(error, .staleEngineSwitch(plan.id))
        }
        let currentTab = await state.tab(id: tab.id)
        XCTAssertEqual(currentTab?.engineID, .webkit)
    }

    func testNavigationInvalidatesPendingEngineSwitch() async throws {
        let state = EngineIndependentBrowserState()
        let profile = BrowserProfile(name: "Test")
        try await state.addProfile(profile)
        let window = try await state.createWindow(profileID: profile.id)
        let tab = try await state.openTab(
            in: window.id,
            url: try XCTUnwrap(URL(string: "https://example.com"))
        )
        let plan = try await state.prepareEngineSwitch(tabID: tab.id, to: .chromium)
        try await state.updateNavigation(
            tabID: tab.id,
            url: try XCTUnwrap(URL(string: "https://example.com/new")),
            title: "New",
            loadingState: .complete,
            sharedResources: []
        )

        do {
            try await state.commitEngineSwitch(plan)
            XCTFail("Stale switch should fail")
        } catch let error as BrowserCoreError {
            XCTAssertEqual(error, .staleEngineSwitch(plan.id))
        }
    }

    func testExplicitDenyOverridesAllow() async throws {
        let state = EngineIndependentBrowserState()
        let profileID = ProfileID()
        let actor = ActorIdentity.mcp(agentID: "test-agent")
        let allow = PermissionGrant(
            subject: actor,
            profileID: profileID,
            scope: .pageControl,
            resource: .profile(profileID),
            decision: .allow,
            grantedBy: .user("owner")
        )
        let deny = PermissionGrant(
            subject: actor,
            profileID: profileID,
            scope: .pageControl,
            resource: .profile(profileID),
            decision: .deny,
            grantedBy: .user("owner")
        )

        try await state.addProfile(BrowserProfile(id: profileID, name: "Test"))
        try await state.upsertPermissions([allow, deny])
        let result = try await state.authorize(
            subject: actor,
            profileID: profileID,
            scope: .pageControl,
            resource: .tab(TabID())
        )
        XCTAssertEqual(result, .denied(.explicitlyDenied(deny.id)))
    }

    func testJSONValueAndNamespaceRoundTrip() throws {
        let namespace = try DataNamespace(rawValue: "com.example.dashboard")
        let value = JSONValue.object([
            "enabled": .bool(true),
            "items": .array([.number(1), .string("two")])
        ])
        let encoder = JSONEncoder()
        let data = try encoder.encode([namespace.rawValue: value])
        let decoded = try JSONDecoder().decode([String: JSONValue].self, from: data)
        XCTAssertEqual(decoded[namespace.rawValue], value)
        XCTAssertThrowsError(try DataNamespace(rawValue: "invalid namespace"))
        XCTAssertThrowsError(try DataNamespace(rawValue: "com.example.設定"))
    }

    func testUnsafeNavigationReplayBlocksEngineSwitchUntilASafeGETCompletes() async throws {
        let state = EngineIndependentBrowserState()
        let profile = BrowserProfile(name: "Replay safety")
        try await state.addProfile(profile)
        let window = try await state.createWindow(profileID: profile.id)
        let url = try XCTUnwrap(URL(string: "https://example.com/form-result"))
        let tab = try await state.openTab(in: window.id, url: url, engineID: .webkit)
        try await state.updateNavigation(
            tabID: tab.id,
            url: url,
            title: "Submitted",
            loadingState: .complete,
            sharedResources: [],
            replaySafety: .prohibited
        )
        do {
            _ = try await state.prepareEngineSwitch(tabID: tab.id, to: .chromium)
            XCTFail("POST/form state must not be replayed as GET in another engine")
        } catch let error as BrowserCoreError {
            XCTAssertEqual(error, .unsafeNavigationReplay(tab.id, .prohibited))
        }

        try await state.updateNavigation(
            tabID: tab.id,
            url: url,
            title: "Safe",
            loadingState: .complete,
            sharedResources: [],
            replaySafety: .safeGET
        )
        let plan = try await state.prepareEngineSwitch(tabID: tab.id, to: .chromium)
        XCTAssertEqual(plan.replaySafety, .safeGET)
    }

    func testAddressNavigationAppliesOnlyUniqueExplicitURLRulesAndNeverExternalDefault() async throws {
        let current = BrowserProfile(name: "Current", createdAt: Date(timeIntervalSince1970: 1))
        let work = BrowserProfile(name: "Work", createdAt: Date(timeIntervalSince1970: 2))
        let unmatched = try XCTUnwrap(URL(string: "https://unmatched.example"))
        let matched = try XCTUnwrap(URL(string: "https://docs.example/page"))
        let unique = URLRoutingRule(
            pattern: .host("docs.example", includeSubdomains: false),
            profileID: nil,
            engineID: .chromium,
            priority: 10,
            wasExplicitlyApproved: true,
            createdAt: Date(timeIntervalSince1970: 1)
        )
        let state = EngineIndependentBrowserState()
        try await state.addProfile(current)
        try await state.addProfile(work)
        try await state.setExternalOpenPolicy(.init(
            defaultProfile: .explicitlySelected(work.id), urlRuleHandling: .explicitlyEnabled
        ))
        try await state.upsertURLRule(unique)
        let noRule = await state.resolveAddressNavigation(url: unmatched, currentProfileID: current.id)
        XCTAssertEqual(noRule, .resolved(profileID: current.id, engineID: nil, matchedRuleID: nil))
        let applied = await state.resolveAddressNavigation(url: matched, currentProfileID: current.id)
        XCTAssertEqual(applied, .resolved(profileID: current.id, engineID: .chromium, matchedRuleID: unique.id))

        let conflicting = URLRoutingRule(
            pattern: .host("docs.example", includeSubdomains: false),
            profileID: work.id,
            engineID: .webkit,
            priority: 10,
            wasExplicitlyApproved: true,
            createdAt: Date(timeIntervalSince1970: 2)
        )
        try await state.upsertURLRule(conflicting)
        let conflict = await state.resolveAddressNavigation(url: matched, currentProfileID: current.id)
        guard case let .conflictingRules(profileIDs, suggestedEngine) = conflict else {
            XCTFail("Expected conflicting top-priority URL rules")
            return
        }
        XCTAssertEqual(profileIDs, [current.id, work.id])
        XCTAssertNil(suggestedEngine)
    }
}
