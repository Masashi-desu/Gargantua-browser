import Foundation

/// A stable, user-facing route inside Gargantua. Renderer-specific URLs remain private to the
/// engine session and are translated to one of these destinations by the app shell.
public enum GargantuaInternalDestination: Hashable, Sendable {
    case dashboard
    case agents
    case settingsHome
    case settings(InternalSettingsPage)
}

public enum InternalSettingsPage: String, CaseIterable, Codable, Hashable, Sendable {
    case profile
    case design
    case browser
    case permissions
    case launcher
    case bookmarks
    case activity
    case database
    case workspace
    case extensions
    case profiles
    case packages
    case editor
    case files
    case routing
    case automation
    case sync
    case providers
}

public enum GargantuaInternalURL {
    public static let scheme = "gargantua"

    public static let agents = URL(string: "gargantua://agents")!
    public static let dashboard = URL(string: "gargantua://dashboard")!
    public static let settingsHome = URL(string: "gargantua://settings")!

    public static func settings(_ page: InternalSettingsPage = .profile) -> URL {
        URL(string: "gargantua://settings/\(page.rawValue)")!
    }

    public static func destination(for url: URL) -> GargantuaInternalDestination? {
        guard url.scheme?.lowercased() == scheme,
              url.user == nil,
              url.password == nil,
              url.port == nil,
              url.query == nil,
              url.fragment == nil,
              let host = url.host?.lowercased() else {
            return nil
        }

        let pathComponents = url.path.split(separator: "/", omittingEmptySubsequences: true)
        switch host {
        case "agents" where pathComponents.isEmpty:
            return .agents
        case "dashboard" where pathComponents.isEmpty:
            return .dashboard
        case "settings" where pathComponents.isEmpty:
            return .settingsHome
        case "settings" where pathComponents.count == 1:
            guard let component = pathComponents.first,
                  let page = InternalSettingsPage(rawValue: component.lowercased()) else {
                return nil
            }
            return .settings(page)
        default:
            return nil
        }
    }

    public static func url(for destination: GargantuaInternalDestination) -> URL {
        switch destination {
        case .dashboard:
            dashboard
        case .agents:
            agents
        case .settingsHome:
            settingsHome
        case let .settings(page):
            settings(page)
        }
    }
}
