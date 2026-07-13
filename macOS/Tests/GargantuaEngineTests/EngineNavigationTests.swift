import Foundation
import Testing
import WebKit
import GargantuaCore
@testable import GargantuaEngine

@Suite("Engine navigation classification")
struct EngineNavigationTests {
    @Test("dashboard transport stays adapter-private and round-trips path, query, and fragment")
    func dashboardTransportMapping() throws {
        let profileID = ProfileID()
        let dashboardID = DashboardID()
        let token = String(repeating: "ab", count: 32)
        let logicalBase = try #require(URL(
            string: "gargantua-dashboard://\(profileID.description)/"
        ))
        let transportBase = try #require(URL(
            string: "http://127.0.0.1:48123/_gargantua/dashboard/\(token)/"
        ))
        let configuration = try #require(EngineDashboardConfiguration(
            dashboardID: dashboardID,
            profileID: profileID,
            assetRevision: "revision-1",
            logicalBaseURL: logicalBase,
            transportBaseURL: transportBase
        ))
        let logical = try #require(URL(
            string: "gargantua-dashboard://\(profileID.description)/pages/index.html?theme=dark#main"
        ))
        let transport = try #require(configuration.transportURL(for: logical))
        #expect(transport.absoluteString ==
            "http://127.0.0.1:48123/_gargantua/dashboard/\(token)/pages/index.html?theme=dark#main")
        #expect(configuration.logicalURL(for: transport) == logical)
        #expect(configuration.isTransportURL(transport))
        let rootWithoutSlash = try #require(URL(
            string: String(transportBase.absoluteString.dropLast())
        ))
        #expect(configuration.logicalURL(for: rootWithoutSlash) == logicalBase)

        let otherPort = try #require(URL(
            string: "http://127.0.0.1:48124/_gargantua/dashboard/\(token)/pages/index.html"
        ))
        let siblingPrefix = try #require(URL(
            string: "http://127.0.0.1:48123/_gargantua/dashboard/\(token)x/pages/index.html"
        ))
        #expect(configuration.logicalURL(for: otherPort) == nil)
        #expect(configuration.logicalURL(for: siblingPrefix) == nil)
        let localhostAlias = try #require(URL(
            string: "http://localhost:48123/_gargantua/dashboard/\(token)/pages/index.html"
        ))
        let ipv6Alias = try #require(URL(
            string: "http://[::1]:48123/_gargantua/dashboard/\(token)/pages/index.html"
        ))
        #expect(configuration.logicalURL(for: localhostAlias) == nil)
        #expect(configuration.logicalURL(for: ipv6Alias) == nil)
        #expect(configuration.isTransportOrigin(localhostAlias))
        #expect(configuration.isTransportOrigin(ipv6Alias))
        #expect(configuration.transportURL(for: URL(string: "https://example.com")!) == nil)
        #expect(configuration.transportURL(for: URL(
            string: "gargantua-dashboard://\(profileID.description)/%2e%2e/secret"
        )!) == nil)
        #expect(configuration.logicalURL(for: URL(
            string: "http://127.0.0.1:48123/_gargantua/dashboard/\(token)/nested%2fsecret"
        )!) == nil)
    }

    @Test("request identity, transition, history policy, and replay safety survive conversion")
    func requestMetadata() throws {
        let id = UUID()
        let url = try #require(URL(string: "https://example.com/form"))
        let request = EngineNavigationRequest(
            id: id,
            url: url,
            transition: .formSubmit,
            historyPolicy: .suppress,
            replaySafety: .prohibited
        )
        let navigation = EngineNavigation(request: request)
        #expect(navigation.id == id)
        #expect(navigation.url == url)
        #expect(navigation.transition == .formSubmit)
        #expect(navigation.historyPolicy == .suppress)
        #expect(navigation.replaySafety == .prohibited)
    }

    @MainActor
    @Test("WebKit native navigation types and HTTP methods map fail-closed")
    func webKitClassification() {
        #expect(WebKitEngineSession.transition(for: .linkActivated) == .link)
        #expect(WebKitEngineSession.transition(for: .formSubmitted) == .formSubmit)
        #expect(WebKitEngineSession.transition(for: .backForward) == .historyNavigation)
        #expect(WebKitEngineSession.transition(for: .reload) == .reload)
        #expect(WebKitEngineSession.replaySafety(method: "GET", hasBody: false) == .safeGET)
        #expect(WebKitEngineSession.replaySafety(method: "POST", hasBody: true) == .prohibited)
        #expect(WebKitEngineSession.replaySafety(method: nil, hasBody: false) == .requiresUserConfirmation)
    }

}
