import Foundation
import XCTest
@testable import GargantuaCore

final class BrowserSessionBridgeTests: XCTestCase {
    private func setup() async throws -> (EngineIndependentBrowserState, BrowserTab, BrowserSessionBridge, URL) {
        let state = EngineIndependentBrowserState()
        let engines: [EngineDescriptor] = [RenderingEngineID.webkit, .chromium].map {
            EngineDescriptor(id: $0, displayName: $0.rawValue, version: "test",
                             capabilities: [.nativeSurface, .persistentProfileStorage, .ephemeralProfileStorage])
        }
        try await state.registerEngines(engines)
        let profile = BrowserProfile(name: "Isolated", preferredEngine: .webkit)
        try await state.addProfile(profile)
        let url = try XCTUnwrap(URL(string: "https://engine.test/start"))
        let tab = try await state.openTab(profileID: profile.id, url: url, engineID: .webkit)
        return (state, tab, try await state.bindSession(for: tab), url)
    }

    func testLiveSwitchRollsBackAndOnlyTheNewSessionCanNavigate() async throws {
        let (state, tab, source, url) = try await setup()
        let first = UUID()
        try await source.begin(first, replaySafety: .safeGET)
        try await source.publish(document: first, url: url, title: "WebKit", state: .complete,
                                 transition: .typed, replaySafety: .safeGET)
        let plan = try await state.prepareEngineSwitch(tabID: tab.id, to: .chromium)
        do {
            _ = try await state.commitLiveSwitch(
                plan, expectedDashboard: nil, document: UUID(),
                url: url.appendingPathComponent("redirect"), title: "Rejected", replaySafety: .safeGET
            )
            XCTFail("A different final URL must abort the switch")
        } catch {}
        var snapshot = try await state.checkedSnapshot()
        XCTAssertEqual(snapshot.tabs.first?.engineID, .webkit)
        XCTAssertEqual(snapshot.history.count, 1)
        try await source.publish(document: first, url: url, title: "Still here", state: .complete,
                                 transition: .typed, replaySafety: .safeGET)
        let retry = try await state.prepareEngineSwitch(tabID: tab.id, to: .chromium)
        let target = try await state.commitLiveSwitch(
            retry, expectedDashboard: nil, document: UUID(),
            url: url, title: "Chromium", replaySafety: .safeGET
        )
        do {
            try await source.publish(document: first, url: url, title: "Late source", state: .complete,
                                     transition: .typed, replaySafety: .safeGET)
            XCTFail("The former session must be revoked")
        } catch {}
        let second = UUID()
        try await target.begin(second, replaySafety: .safeGET)
        try await target.publish(document: second, url: url.appendingPathComponent("next"), title: "Next",
                                 state: .complete, transition: .link, replaySafety: .safeGET)
        snapshot = try await state.checkedSnapshot()
        XCTAssertEqual(snapshot.tabs.first?.engineID, .chromium)
        XCTAssertEqual(snapshot.tabs.first?.title, "Next")
        XCTAssertEqual(snapshot.history.count, 2)
        XCTAssertFalse(snapshot.history.contains { $0.title == "Late source" })
    }

    func testUnrecordedRestoreAndMediaRevocation() async throws {
        let (state, _, source, url) = try await setup()
        let document = UUID()
        try await source.begin(document, replaySafety: .safeGET)
        try await source.publish(document: document, url: url, title: "Restored", state: .complete,
                                 transition: nil, replaySafety: .safeGET)
        let snapshot = try await state.checkedSnapshot()
        XCTAssertTrue(snapshot.history.isEmpty)
        let pending = try await source.requestMedia(origin: "https://engine.test", scopes: [.cameraCapture])
        let prompt = try XCTUnwrap(pending)
        try await source.surfaceChanged(attached: false)
        try await source.surfaceChanged(attached: true)
        let late = try? await source.answerMedia(prompt, approved: true)
        XCTAssertNotEqual(late, true)
        let fresh = try await source.requestMedia(origin: "https://engine.test", scopes: [.microphoneCapture])
        let freshPrompt = try XCTUnwrap(fresh)
        let allowed = try await source.answerMedia(freshPrompt, approved: true)
        XCTAssertTrue(allowed)
        let replay = try? await source.answerMedia(freshPrompt, approved: true)
        XCTAssertNotEqual(replay, true)
        await source.close()
    }
}
