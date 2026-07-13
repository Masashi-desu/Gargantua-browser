import Foundation
import GargantuaCore

public enum SitePermissionDisposition: String, Equatable, Sendable {
    case allow
    case deny
    case prompt
}

extension GargantuaRuntime {
    public func sitePermissionDecision(
        profileID: ProfileID,
        origin: String,
        scope: PermissionScope
    ) async throws -> SitePermissionDisposition {
        try await sitePermissionDecisions(
            profileID: profileID,
            origin: origin,
            scopes: [scope]
        )[scope] ?? .prompt
    }

    public func sitePermissionDecisions(
        profileID: ProfileID,
        origin: String,
        scopes: Set<PermissionScope>
    ) async throws -> [PermissionScope: SitePermissionDisposition] {
        guard await core.profile(id: profileID) != nil else { throw BrowserCoreError.missingProfile(profileID) }
        try Self.validateMediaScopes(scopes)
        let canonical = try Self.canonicalWebOrigin(origin)
        let subject = ActorIdentity.user("local-owner")
        let grants = try await repository.permissionGrants(subject: subject, profileID: profileID)
        return Dictionary(uniqueKeysWithValues: scopes.map { scope in
            let result = PermissionEvaluator.evaluate(
                subject: subject,
                profileID: profileID,
                scope: scope,
                resource: .host(canonical),
                grants: grants
            )
            let disposition: SitePermissionDisposition = switch result {
            case .allowed: .allow
            case .denied(.explicitlyDenied): .deny
            case .denied(.noMatchingGrant): .prompt
            }
            return (scope, disposition)
        })
    }

    public func setSitePermission(
        profileID: ProfileID,
        origin: String,
        scope: PermissionScope,
        decision: PermissionDecision
    ) async throws {
        try await setSitePermissions(
            profileID: profileID,
            origin: origin,
            scopes: [scope],
            decision: decision
        )
    }

    /// Persists a combined camera/microphone choice in one SQLite transaction.
    public func setSitePermissions(
        profileID: ProfileID,
        origin: String,
        scopes: Set<PermissionScope>,
        decision: PermissionDecision
    ) async throws {
        try ensureProfileIsActive(profileID)
        try Self.validateMediaScopes(scopes)
        guard await core.profile(id: profileID) != nil else { throw BrowserCoreError.missingProfile(profileID) }
        let canonical = try Self.canonicalWebOrigin(origin)
        let subject = ActorIdentity.user("local-owner")
        let existing = try await repository.permissionGrants(subject: subject, profileID: profileID)
        let grants = scopes.sorted { $0.rawValue < $1.rawValue }.map { scope in
            let current = existing.first {
                $0.scope == scope && $0.resource == .host(canonical)
            }
            return PermissionGrant(
                id: current?.id ?? PermissionGrantID(),
                subject: subject,
                profileID: profileID,
                scope: scope,
                resource: .host(canonical),
                decision: decision,
                grantedBy: .user("local-owner"),
                createdAt: current?.createdAt ?? Date()
            )
        }
        try await repository.savePermissionGrants(grants)
        try await core.upsertPermissions(grants)
        emit(.stateChanged(await core.snapshot()))
    }

    private static func validateMediaScopes(_ scopes: Set<PermissionScope>) throws {
        guard !scopes.isEmpty else {
            throw GargantuaRuntimeError.unavailable("At least one site permission is required")
        }
        let supported: Set<PermissionScope> = [.cameraCapture, .microphoneCapture]
        guard scopes.isSubset(of: supported) else {
            let unsupported = scopes.subtracting(supported).map(\.rawValue).sorted().joined(separator: ", ")
            throw GargantuaRuntimeError.unavailable("Unsupported site permission: \(unsupported)")
        }
    }

    private static func canonicalWebOrigin(_ value: String) throws -> String {
        guard let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = components.host?.lowercased(),
              components.user == nil,
              components.password == nil else {
            throw GargantuaRuntimeError.unavailable("Invalid web origin")
        }
        let defaultPort = scheme == "https" ? 443 : 80
        let port = components.port.flatMap { $0 == defaultPort ? nil : ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)"
    }
}
