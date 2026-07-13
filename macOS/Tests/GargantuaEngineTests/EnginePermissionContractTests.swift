import Foundation
import GargantuaCore
@testable import GargantuaEngine
import Testing

@Suite("Engine permission contracts")
struct EnginePermissionContractTests {
    @Test("web origins normalize scheme, host, default port and discard URL paths")
    func canonicalWebOrigin() throws {
        let url = try #require(URL(string: "HTTPS://EXAMPLE.COM:443/camera?mode=wide#preview"))
        let origin = try #require(EngineWebOrigin(url: url))

        #expect(origin.scheme == "https")
        #expect(origin.host == "example.com")
        #expect(origin.port == nil)
        #expect(origin.serialized == "https://example.com")

        let nonDefault = try #require(EngineWebOrigin(scheme: "HTTP", host: "LOCALHOST", port: 8_080))
        #expect(nonDefault.serialized == "http://localhost:8080")

        let ipv6 = try #require(EngineWebOrigin(scheme: "https", host: "[2001:db8::1]", port: 8_443))
        #expect(ipv6.host == "2001:db8::1")
        #expect(ipv6.serialized == "https://[2001:db8::1]:8443")
    }

    @Test("non-web, credential-bearing and invalid-port origins fail closed")
    func invalidWebOrigins() throws {
        let fileURL = try #require(URL(string: "file:///tmp/index.html"))
        let credentialURL = try #require(URL(string: "https://user:secret@example.com"))

        #expect(EngineWebOrigin(url: fileURL) == nil)
        #expect(EngineWebOrigin(url: credentialURL) == nil)
        #expect(EngineWebOrigin(scheme: "https", host: "example.com", port: 0) == nil)
        #expect(EngineWebOrigin(scheme: "ftp", host: "example.com") == nil)

        let invalidEncodedOrigin = Data(#"{"scheme":"file","host":"","port":0}"#.utf8)
        do {
            _ = try JSONDecoder().decode(EngineWebOrigin.self, from: invalidEncodedOrigin)
            Issue.record("Decoding must not bypass canonical origin validation")
        } catch {
            // Expected.
        }
    }

    @Test("permission requests preserve the session and navigation binding")
    func permissionRequestRoundTrip() throws {
        let origin = try #require(EngineWebOrigin(scheme: "https", host: "example.com"))
        let request = EngineMediaPermissionRequest(
            sessionID: UUID(),
            tabID: TabID(),
            profileID: ProfileID(),
            engineID: .webkit,
            topLevelOrigin: origin,
            requestingOrigin: origin,
            isMainFrame: true,
            navigationGeneration: 42,
            userGesture: nil,
            kinds: [.camera, .microphone]
        )

        let decoded = try JSONDecoder().decode(
            EngineMediaPermissionRequest.self,
            from: JSONEncoder().encode(request)
        )
        #expect(decoded == request)
        #expect(decoded.origin == "https://example.com")
        #expect(decoded.navigationGeneration == 42)
        #expect(decoded.isTopLevelSameOriginRequest)

        let otherOrigin = try #require(EngineWebOrigin(scheme: "https", host: "other.example"))
        let crossOriginSubframe = EngineMediaPermissionRequest(
            sessionID: request.sessionID,
            tabID: request.tabID,
            profileID: request.profileID,
            engineID: request.engineID,
            topLevelOrigin: origin,
            requestingOrigin: otherOrigin,
            isMainFrame: false,
            navigationGeneration: request.navigationGeneration,
            kinds: [.camera]
        )
        #expect(!crossOriginSubframe.isTopLevelSameOriginRequest)
    }
}
