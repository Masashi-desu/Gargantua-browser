import Foundation
import GargantuaBridge
import GargantuaCore
import SwiftUI

public enum LocalHome: Sendable {
    case captured(ProfileID, HomePackage?)
    case unavailable
}

/// One owner per application data root. The enabled flag is intentionally
/// local. A downloaded preference can never authorize a new destination.
@MainActor
public final class CloudSyncController: ObservableObject {
    @Published private(set) var configuration = SyncConfiguration()
    @Published private(set) var isSyncing = false
    @Published private(set) var failures: [UUID: String] = [:]
    @Published private(set) var issue: String?
    @Published public private(set) var library = SyncLibrary.empty
    public var enabled: Bool { configuration.enabled }
    public var didReceive: (@MainActor () async throws -> Void)?
    public var localHomes: (@MainActor () async throws -> [LocalHome])?
    public var installHome: (@MainActor (SharedHome, HomePackage) async throws -> Void)?

    private let connection: RustCoreConnection
    private let file: URL
    private let secrets: any CloudSecrets
    private var timer: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var debounce: Task<Void, Never>?
    private var generation = UUID()
    private var needsAnotherCycle = false
    private var receipts = CloudCycle.Receipts()
    private var suspended = false
    private var couldLoad = true
    private var refreshPending = false

    public convenience init(connection: RustCoreConnection, root: URL) {
        self.init(connection: connection, root: root, secrets: SystemCloudSecrets())
    }

    init(connection: RustCoreConnection, root: URL, secrets: any CloudSecrets) {
        self.connection = connection
        self.secrets = secrets
        self.file = root.appendingPathComponent("Sync/Settings.json")
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                configuration = try JSONDecoder().decode(SyncConfiguration.self, from: Data(contentsOf: file))
            } catch {
                couldLoad = false
                issue = SyncError.configuration.localizedDescription
            }
        }
    }

    deinit {
        timer?.cancel()
        worker?.cancel()
        debounce?.cancel()
    }

    public func resume() {
        suspended = false
        guard enabled, timer == nil else { return }
        synchronize()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(90)) } catch { return }
                self?.synchronize()
            }
        }
    }

    public func suspend() {
        suspended = true
        stopTasks()
    }

    private func stopTasks() {
        generation = UUID()
        receipts = [:]
        timer?.cancel()
        timer = nil
        worker?.cancel()
        worker = nil
        isSyncing = false
        needsAnotherCycle = false
        debounce?.cancel()
        debounce = nil
    }

    public func localChange() {
        guard enabled, !suspended else { return }
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.synchronize()
        }
    }

    @discardableResult
    private func persist(_ changes: (inout SyncConfiguration) -> Void) -> Bool {
        guard couldLoad else { return false }
        var next = configuration
        changes(&next)
        do {
            try next.write(to: file)
            configuration = next
            issue = nil
            return true
        } catch {
            issue = SyncError.configuration.localizedDescription
            return false
        }
    }

    func setEnabled(_ value: Bool) {
        if value && configuration.destinations.isEmpty { issue = SyncError.noDestination.localizedDescription; return }
        guard persist({ $0.enabled = value }) else { return }
        stopTasks()
        if value {
            resume()
        } else {
            library = .empty
            failures = [:]
        }
    }

    private func reconfigure(_ changes: (inout SyncConfiguration) -> Void) {
        guard persist(changes) else { return }
        stopTasks()
        library = .empty
        if !suspended { resume() }
    }

    func changeName(_ value: String) {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 160, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { issue = "端末名は短い 1 行で入力してください。"; return }
        reconfigure { $0.deviceName = name }
    }

    func select(_ section: SyncSection, _ enabled: Bool) {
        reconfigure {
            if enabled { $0.sections.insert(section) } else { $0.sections.remove(section) }
        }
    }

    func addICloud() {
        guard !configuration.usesICloud else { return }
        reconfigure { $0.destinations.insert(.iCloud, at: 0) }
    }

    @discardableResult
    func addFolder(_ folder: URL, replacingICloud: Bool = false) -> Bool {
        do {
            let data = try CloudFolder.bookmark(folder)
            guard !configuration.destinations.contains(where: { CloudFolder.matches($0.location, folder: folder) })
            else { issue = "この同期先は登録済みです。"; return false }
            let target = Destination(label: folder.lastPathComponent, location: .folder(data))
            reconfigure {
                if replacingICloud, let i = $0.destinations.firstIndex(where: { $0.location == .iCloud }) {
                    $0.completed.removeValue(forKey: $0.destinations[i].id)
                    $0.iCloudAccount = nil
                    $0.destinations[i] = target
                } else {
                    $0.destinations.append(target)
                }
            }
            return configuration.destinations.contains(target)
        } catch { issue = SyncError.describe(error); return false }
    }

    @discardableResult
    func addWebDAV(_ url: String, user: String, password: String) -> Bool {
        do {
            let root = try CloudWebDAV.directory(url)
            guard !user.isEmpty, !user.contains(":"), !password.isEmpty else { throw SyncError.authentication }
            let destination = Destination(label: root.host ?? "WebDAV", location: .webDAV(root, user: user))
            guard !configuration.destinations.contains(where: { $0.location == destination.location }) else {
                issue = "この同期先は登録済みです。"
                return false
            }
            try secrets.create(destination.id, value: password)
            reconfigure {
                if !CloudFolder.hasContainer { $0.destinations.removeAll { $0.location == .iCloud } }
                $0.destinations.append(destination)
            }
            if !configuration.destinations.contains(destination) {
                try secrets.remove(destination.id)
                return false
            }
            return true
        } catch { issue = SyncError.describe(error); return false }
    }

    func remove(_ destination: Destination) {
        reconfigure {
            $0.destinations.removeAll { $0.id == destination.id }
            $0.completed.removeValue(forKey: destination.id)
            if destination.location == .iCloud { $0.iCloudAccount = nil }
            if $0.destinations.isEmpty { $0.enabled = false }
        }
        guard !configuration.destinations.contains(destination) else { return }
        failures.removeValue(forKey: destination.id)
        if case .webDAV = destination.location {
            do { try secrets.remove(destination.id) } catch { issue = SyncError.describe(error) }
        }
    }

    func reveal() -> String? {
        do { return try key() } catch { issue = SyncError.describe(error); return nil }
    }

    private func key() throws -> String {
        guard let id = configuration.keyID, let key = try secrets.value(id) else { throw SyncError.missingKey }
        return key
    }

    private func saveKey(_ key: String) throws {
        let prior = configuration.keyID
        let next = UUID()
        try secrets.create(next, value: key)
        guard persist({ $0.keyID = next; $0.completed = [:] }) else {
            try? secrets.remove(next)
            throw SyncError.configuration
        }
        if let prior { try secrets.remove(prior) }
    }

    func pair(_ input: String) async -> Bool {
        guard !enabled else { return false }
        do {
            let secret = input.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try await CloudCore(connection, configuration, key: secret).identify()
            guard !enabled else { return false }
            try saveKey(secret)
            library = .empty
            return true
        } catch { issue = SyncError.describe(error); return false }
    }

    private func prepare() async throws -> String {
        if configuration.usesICloud, configuration.iCloudAccount == nil {
            if let account = await Task.detached(operation: { try? CloudFolder.currentAccount() }).value {
                try Task.checkCancellation()
                guard persist({ $0.iCloudAccount = account }) else { throw SyncError.configuration }
            } else if configuration.destinations.count == 1 {
                throw SyncError.unavailable
            }
        }
        if configuration.keyID != nil { return try key() }
        let secret: String
        if configuration.usesICloud, configuration.iCloudAccount != nil, let shared = secrets.sharedKey() {
            secret = shared
        } else {
            secret = try await connection.request("sync.key", as: CloudCore.Key.self).key
        }
        try Task.checkCancellation()
        try saveKey(secret)
        return secret
    }

    public func synchronize() {
        guard enabled, !suspended else { return }
        guard worker == nil else { needsAnotherCycle = true; return }
        isSyncing = true
        let current = generation
        worker = Task { [weak self] in
            guard let self else { return }
            do { try await self.runCycle() }
            catch where !Task.isCancelled { self.issue = SyncError.describe(error) }
            catch {}
            guard self.generation == current else { return }
            self.worker = nil
            self.isSyncing = false
            if self.needsAnotherCycle {
                self.needsAnotherCycle = false
                self.localChange()
            }
        }
    }

    private func runCycle() async throws {
        let key = try await prepare()
        try Task.checkCancellation()
        let core = CloudCore(connection, configuration, key: key)
        var homeIssue: String?
        if configuration.sections.contains(.home), let localHomes {
            do {
                for home in try await localHomes() {
                    try Task.checkCancellation()
                    guard case let .captured(profile, package) = home else {
                        homeIssue = SyncError.home.localizedDescription
                        continue
                    }
                    do { try await core.stage(profile, package: package) }
                    catch { homeIssue = SyncError.home.localizedDescription }
                }
            } catch { homeIssue = SyncError.home.localizedDescription }
        }
        let account = configuration.iCloudAccount
        let cycle = CloudCycle(core: core, destinations: configuration.destinations) { [secrets] destination in
            switch destination.location {
            case .folder, .iCloud: return CloudFolder(location: destination.location, account: account)
            case let .webDAV(url, user):
                guard let password = try secrets.value(destination.id) else { throw SyncError.credential }
                return try CloudWebDAV(root: url, user: user, password: password)
            }
        }
        let result: CloudCycle.Result
        do {
            result = try await cycle.run(previous: receipts)
            try Task.checkCancellation()
        } catch {
            // Each import commits independently. A cancellation or a later
            // failing read must not hide already committed profiles.
            refreshPending = true
            Task { [weak self] in try? await self?.refreshIfNeeded() }
            throw error
        }
        receipts = result.receipts
        failures = result.errors
        library = result.library
        if let cloud = configuration.destinations.first(where: { $0.location == .iCloud }),
           result.successes.contains(cloud.id) { secrets.offer(key) }
        if !result.successes.isEmpty {
            _ = persist { config in
                for id in result.successes { config.completed[id] = Date() }
            }
        }
        if let homeIssue { issue = homeIssue }
        if result.changed { refreshPending = true }
        try await refreshIfNeeded()
    }

    private func refreshIfNeeded() async throws {
        guard refreshPending, let didReceive else { return }
        refreshPending = false
        do { try await didReceive() }
        catch {
            refreshPending = true
            throw error
        }
    }

    public func apply(_ home: SharedHome) async {
        guard enabled, let installHome, configuration.sections.contains(.home) else { return }
        do {
            let current = generation
            let core = CloudCore(connection, configuration, key: try key())
            let package = try await core.download(home)
            guard current == generation, enabled, configuration.sections.contains(.home),
                  library.homes.contains(where: { $0.id == home.id && $0.version == home.version }) else { return }
            try await installHome(home, package)
            try await core.stage(home.id, package: package, installedVersion: home.version)
            let next = try await core.library()
            if current == generation { library = next }
        } catch { issue = SyncError.home.localizedDescription }
    }
}
