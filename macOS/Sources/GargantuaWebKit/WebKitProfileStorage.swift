
import Foundation
import WebKit

/// Website data belongs to the system engine. A profile row must outlive its
/// storage until the network process confirms removal of the named store.
@MainActor
public enum WebKitProfileStorage {
    public static func makeStore(profileID: UUID, ephemeral: Bool) -> WKWebsiteDataStore {
        ephemeral ? .nonPersistent() : WKWebsiteDataStore(forIdentifier: profileID)
    }

    public static func removePersistentStore(profileID: UUID) async throws {
        // Releasing the final WKWebView and disconnecting the network process
        // are asynchronous. Keep the named store authoritative until removal
        // succeeds. A retry must not recreate it or affect a different store.
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        var delay = Duration.milliseconds(30)
        while true {
            try Task.checkCancellation()
            do {
                try await WKWebsiteDataStore.remove(forIdentifier: profileID)
                return
            } catch {
                let issue = error as NSError
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard issue.domain == "WKWebSiteDataStore", issue.code == 1,
                      remaining > .zero else { throw error }
                try await Task.sleep(for: min(delay, remaining))
                delay = min(delay * 2, .seconds(1))
            }
        }
    }
}

@MainActor
public enum WebKitCapturePolicy {
    public static func permitsCapture(
        origin: WKSecurityOrigin, frame: WKFrameInfo, document: URL
    ) -> Bool {
        guard frame.isMainFrame, let frameURL = frame.request.url else { return false }
        return sameOrigin(origin, document) && sameOrigin(frame.securityOrigin, document)
            && sameOrigin(origin, frameURL)
    }

    private static func sameOrigin(_ origin: WKSecurityOrigin, _ url: URL) -> Bool {
        let brackets = CharacterSet(charactersIn: "[]")
        return url.scheme?.lowercased() == "https" && origin.protocol.lowercased() == "https"
            && !origin.host.isEmpty && url.user == nil && url.password == nil
            && origin.host.lowercased().trimmingCharacters(in: brackets)
               == url.host?.lowercased().trimmingCharacters(in: brackets)
            && (origin.port == 0 ? 443 : origin.port) == (url.port ?? 443)
    }
}
