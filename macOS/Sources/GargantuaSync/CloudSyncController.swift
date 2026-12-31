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
    @Published private(set) var pairing: SyncPairing?
    @Published private(set) var changingPairing = false
    @Published private(set) var configuration = SyncConfiguration()
    @Published public private(set) var isSyncing = false
    @Published private(set) var failures: [UUID: String] = [:]
    @Published private(set) var issue: String?
    @Published public private(set) var devices = DeviceFiles.off
    @Published private(set) var deviceIssue: String?
    @Published private(set) var editingDevices = false
    @Published private(set) var preparingFileSharing = false
    @Published public private(set) var library = SyncLibrary.empty
    public var enabled: Bool { configuration.enabled }
    // Only the managing PC hosts folders. A second PC can join for browser
    // sync, but it has no mobile file browser or authority to issue grants.
    var isSecondaryPC: Bool {
        #if os(macOS)
        pairing?.client != nil
        #else
        false
        #endif
    }
    var needsRegistration: Bool {
        if configuration.keyID == nil { return true }
        if let client = pairing?.client { return client.stopReason != nil || client.status == .expired }
        #if os(iOS)
        return pairing != nil
        #else
        return false
        #endif
    }
    var iCloudArea: ICloudStorage.Area? { configuration.iCloudArea ?? storage.preferred }
    var needsDestination: Bool {
        configuration.destinations.isEmpty || (configuration.isDefaultDestination && iCloudArea == nil)
    }
    public var didReceive: (@MainActor () async throws -> Void)?
    public var localHomes: (@MainActor () async throws -> [LocalHome])?
    public var installHome: (@MainActor (SharedHome, HomePackage) async throws -> Void)?

    let connection: RustCoreConnection
    #if os(macOS)
    lazy var providerManager = ProviderManager(connection: connection)
    #endif
    private let file: URL
    private let secrets: any CloudSecrets
    private let storage: ICloudStorage
    private var timer: Task<Void, Never>?
    private var worker: Task<Bool, Never>?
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

    init(connection: RustCoreConnection, root: URL, secrets: any CloudSecrets, storage: ICloudStorage = .system) {
        self.connection = connection
        self.secrets = secrets
        self.storage = storage
        self.file = root.appendingPathComponent("Sync/Settings.json")
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                configuration = try JSONDecoder().decode(SyncConfiguration.self, from: Data(contentsOf: file))
                if configuration.keyID == nil {
                    configuration.enabled = false
                    configuration.completed = [:]
                }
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
        Task { [weak self] in await self?.refreshDevices() }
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
        resetDevices(preserveTrust: true)
    }

    private func stopTasks() {
        generation = UUID()
        receipts = [:]
        timer?.cancel()
        timer = nil
        worker?.cancel()
        worker = nil
        isSyncing = false
        preparingFileSharing = false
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
        if value, let reason = pairing?.client?.stopReason {
            issue = reason
            return
        }
        #if os(iOS)
        if value {
            do {
                guard configuration.keyID != nil, try key().hasPrefix("M2-"), !needsRegistration else {
                    issue = "先に PC の QRコードを読み取って、この端末を登録してください。"
                    return
                }
            } catch {
                issue = SyncError.describe(error)
                return
            }
        }
        #endif
        if value && needsDestination { issue = SyncError.noDestination.localizedDescription; return }
        guard persist({ $0.enabled = value }) else { return }
        stopTasks()
        if value {
            resume()
        } else {
            resetDevices()
            library = .empty
            failures = [:]
        }
    }

    private func reconfigure(_ changes: (inout SyncConfiguration) -> Void) {
        guard persist(changes) else { return }
        stopTasks()
        library = .empty
        if !enabled { resetDevices() }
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
                if replacingICloud || $0.isDefaultDestination { $0.removeICloud() }
                $0.destinations.append(target)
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
                if $0.isDefaultDestination { $0.removeICloud() }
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
            if destination.location == .iCloud { $0.removeICloud() }
            if $0.destinations.isEmpty { $0.enabled = false }
        }
        guard !configuration.destinations.contains(destination) else { return }
        failures.removeValue(forKey: destination.id)
        if case .webDAV = destination.location {
            do { try secrets.remove(destination.id) } catch { issue = SyncError.describe(error) }
        }
    }

    #if os(macOS)
    #if DEBUG
    func reveal() -> String? {
        do { return try key() } catch { issue = SyncError.describe(error); return nil }
    }
    #endif

    func keyQR() async throws -> SyncKeyQR {
        let id = configuration.keyID
        let result: SyncKeyQR = try await connection.request("sync.key.qr", ["key": .init(try key())])
        guard id == configuration.keyID else { throw SyncError.missingKey }
        await refreshPairing()
        return result
    }

    func managePairing(_ action: String, device: SyncPairing.Device? = nil) async {
        guard !changingPairing, let pairing, pairing.client == nil else { return }
        changingPairing = true
        // Cancel outstanding transfers before changing local authority. No
        // network call is needed to remove a key, even with sync turned off.
        stopTasks()
        defer {
            changingPairing = false
            if enabled && !suspended { resume() }
        }
        var params: CoreParameters = [:]
        if let device {
            params["device"] = .init(device.id)
            if let prior = device.replacing { params["replacing"] = .init(prior) }
            params["code"] = .init(device.code)
        } else if let prefix = pairing.prefix {
            params["prefix"] = .init(prefix)
        }
        do {
            let core = CloudCore(connection, configuration, key: try key())
            self.pairing = try await core.pairing(action, params)
            issue = nil
            await refreshDevices()
        } catch {
            issue = SyncError.describe(error)
            await refreshPairing()
        }
    }
    #endif

    func refreshPairing() async {
        guard let id = configuration.keyID else { pairing = nil; return }
        let current = generation
        do {
            let plan = try await CloudCore(connection, configuration, key: try key()).pairing()
            guard id == configuration.keyID, current == generation, !Task.isCancelled else { return }
            pairing = plan
            if plan.client?.stopReason != nil && enabled { setEnabled(false) }
        } catch {
            if current == generation && !Task.isCancelled { issue = SyncError.describe(error) }
        }
    }

    // Validation is read-only. Only an explicit registration may replace a key.
    func validateScannedKey(_ value: String) async throws {
        guard !enabled, value.utf8.count == 57, value.hasPrefix("G2-") else { throw SyncError.mismatch }
        try await connection.perform("sync.key.validate", ["code": .init(value)])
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
        guard !enabled, !changingPairing else { return false }
        changingPairing = true
        defer { changingPairing = false }
        let previousID = configuration.keyID
        do {
            #if os(macOS)
            if previousID != nil {
                let current = try await CloudCore(connection, configuration, key: try key()).pairing()
                guard current.canJoin else { throw SyncError.conflict }
            }
            #endif
            let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
            let params: CoreParameters = ["code": .init(value), "deviceName": .init(configuration.deviceName)]
            let secret = try await connection.request("sync.key.join", params, as: CloudCore.Key.self).key
            let core = CloudCore(connection, configuration, key: secret)
            _ = try await core.identify()
            let plan = try await core.pairing()
            guard !enabled, configuration.keyID == previousID else { return false }
            try saveKey(secret)
            pairing = plan
            library = .empty
            return true
        } catch { issue = SyncError.describe(error); return false }
    }

    private func openICloud() async throws -> Result<ICloudStorage.Session, SyncError> {
        guard configuration.usesICloud else { return .failure(.unavailable) }
        let session: ICloudStorage.Session
        do {
            session = try await storage.open(area: configuration.iCloudArea, account: configuration.iCloudAccount)
        } catch {
            try Task.checkCancellation()
            let failure = error as? SyncError ?? .unavailable
            // An unavailable default should never silently become a local folder
            // or prevent already-configured alternatives from syncing.
            if configuration.destinations.count == 1 {
                if configuration.isDefaultDestination { stopInitialSync() }
                throw failure
            }
            return .failure(failure)
        }
        try Task.checkCancellation()
        if configuration.iCloudAccount == nil || configuration.iCloudArea == nil {
            guard persist({
                $0.iCloudAccount = session.account
                $0.iCloudArea = session.area
            }) else { throw SyncError.configuration }
        }
        return .success(session)
    }

    private func stopInitialSync() {
        if persist({ $0.enabled = false }) {
            timer?.cancel()
            timer = nil
        }
    }

    #if os(iOS)
    private func registeredKey() throws -> String {
        if let id = configuration.keyID, let secret = try secrets.value(id), secret.hasPrefix("M2-") { return secret }
        stopInitialSync()
        resetDevices()
        throw SyncError.missingKey
    }
    #else
    private func prepareKey() async throws -> String {
        if configuration.keyID != nil { return try key() }
        let secret = try await connection.request("sync.key", as: CloudCore.Key.self).key
        try Task.checkCancellation()
        try saveKey(secret)
        return secret
    }
    #endif

    public func synchronize() {
        guard enabled, !suspended else { return }
        guard worker == nil else { needsAnotherCycle = true; return }
        isSyncing = true
        let current = generation
        worker = Task { [weak self] in
            guard let self else { return false }
            var synced = false
            do { synced = try await self.runCycle() }
            catch where !Task.isCancelled { self.issue = SyncError.describe(error) }
            catch {}
            guard self.generation == current else { return false }
            self.worker = nil
            self.isSyncing = false
            if self.needsAnotherCycle {
                self.needsAnotherCycle = false
                self.localChange()
            }
            return synced
        }
    }

    private func runCycle() async throws -> Bool {
        #if os(iOS)
        // Check local authorization before opening any provider.
        let key = try registeredKey()
        #endif
        let cloud = try await openICloud()
        try Task.checkCancellation()
        #if os(macOS)
        let key = try await prepareKey()
        try Task.checkCancellation()
        #endif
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
        let cycle = CloudCycle(core: core, destinations: configuration.destinations) { [secrets] destination in
            switch destination.location {
            case .folder: return CloudFolder(location: destination.location)
            case .iCloud: return CloudFolder(location: .iCloud, cloud: try cloud.get())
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
        await refreshPairing()
        try Task.checkCancellation()
        deviceIssue = result.deviceIssue
        await refreshDevices()
        try Task.checkCancellation()
        receipts = result.receipts
        failures = result.errors
        library = result.library
        if !result.successes.isEmpty {
            _ = persist { config in
                for id in result.successes { config.completed[id] = Date() }
            }
        }
        if let homeIssue { issue = homeIssue }
        if result.changed { refreshPending = true }
        try await refreshIfNeeded()
        return !result.successes.isEmpty || result.requestSent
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

extension CloudSyncController {
    /// The setup sheet is the only route that may opt into browser sync.
    /// Join an in-flight first sync instead of preparing a second key. A
    /// stopped or reconfigured cycle must never enable sharing afterwards.
    func startFileSharing(enableSync: Bool = false) async {
        guard !editingDevices, !preparingFileSharing, !suspended, !devices.enabled else { return }
        let first = !enabled
        if first {
            guard enableSync else { return }
            setEnabled(true)
        }
        guard enabled else { return }
        let current = generation
        preparingFileSharing = true
        deviceIssue = nil
        defer { if generation == current { preparingFileSharing = false } }
        if first || configuration.keyID == nil || !configuration.destinations.contains(where: {
            configuration.completed[$0.id] != nil && failures[$0.id] == nil
        }) {
            if worker == nil { synchronize() }
            let synced = await worker?.value
            guard generation == current, !Task.isCancelled else { return }
            guard synced == true, configuration.keyID != nil else {
                deviceIssue = issue ?? configuration.destinations.compactMap { failures[$0.id] }.first
                    ?? "同期先と端末の登録状況を確認して、もう一度外部操作をオンにしてください。"
                return
            }
        }
        guard !devices.enabled, !Task.isCancelled else { return }
        await changeDevices("configure", options: ["enabled": .init(true)])
    }

    private func resetDevices(preserveTrust: Bool = false) {
        devices = .off
        deviceIssue = nil
        let method = preserveTrust ? "sync.files.pause" : "sync.files.reset"
        Task { [connection] in try? await connection.perform(method) }
    }

    #if os(macOS)
    func revokeAllDeviceGrants() async {
        do {
            try await connection.perform("sync.files.reset")
            devices = DeviceFiles(enabled: devices.enabled, code: devices.code, peers: devices.peers,
                                  grants: [], routes: [])
            deviceIssue = nil
            synchronize()
        } catch {
            deviceIssue = "共有の停止を確認できません。Gargantua を終了してください。"
        }
    }
    #endif

    public func refreshDevices() async {
        guard enabled, !suspended, configuration.keyID != nil else { return }
        let current = generation
        do {
            let p = CloudCore(connection, configuration, key: try key()).params
            let state: DeviceFiles = try await connection.request("sync.files.state", p)
            if current == generation && !Task.isCancelled { devices = state }
        } catch {
            if current == generation && !Task.isCancelled { deviceIssue = DeviceIssue(error).message }
        }
    }

    func changeDevices(_ method: String, options: CoreParameters) async {
        guard enabled, !suspended, !editingDevices else { return }
        let current = generation
        editingDevices = true
        defer { editingDevices = false }
        do {
            let core = CloudCore(connection, configuration, key: try key())
            // The announcement and the regular replica share a device ID.
            if method == "configure" { _ = try await core.identify() }
            guard current == generation else { return }
            let p = core.params.merging(options) { first, _ in first }
            let state: DeviceFiles = try await connection.request("sync.files." + method, p)
            guard current == generation else { return }
            devices = state
            deviceIssue = nil
            synchronize()
        } catch {
            if current == generation { deviceIssue = DeviceIssue(error).message }
        }
    }

    public func fetchDevice(_ peer: String, share: UUID? = nil, parts: [String] = [],
                            progress: DeviceFiles.Progress? = nil) async throws -> DeviceFiles.Response {
        try await withDevice { core in
            try await core.fetch(peer: peer, share: share, parts: parts, progress: progress)
        }
    }

    public func sendDevice(_ peer: String, share: UUID, parts: [String], source: DeviceFiles.Source,
                           version: String? = nil, progress: DeviceFiles.Progress? = nil) async throws {
        try await withDevice { core in
            try await core.send(peer: peer, share: share, parts: parts, source: source, version: version, progress: progress)
        }
    }

    public func changeDevice(_ peer: String, share: UUID, parts: [String], version: String,
                             action: DeviceFiles.Change) async throws {
        try await withDevice { core in
            try await core.change(peer: peer, share: share, parts: parts, version: version, action: action)
        }
    }

    public func exportDevice(_ peer: String, share: UUID, parts: [String], version: String?, directory: Bool,
                             progress: DeviceFiles.Progress? = nil) async throws -> DeviceFiles.Download {
        try await withDevice { core in
            try await DevicePage.export(parts: parts, version: version, directory: directory) { path, stamp in
                try await core.fetch(peer: peer, share: share, parts: path, expected: stamp, progress: progress)
            }
        }
    }

    func withDevice<T: Sendable>(_ action: (CloudCore) async throws -> T) async throws -> T {
        guard enabled, !suspended, devices.enabled else { throw DeviceIssue("設定の「クラウド同期」で外部操作（ファイル・エージェント）をオンにしてください。") }
        let current = generation
        do {
            let core = CloudCore(connection, configuration, key: try key())
            let response = try await action(core)
            guard current == generation, devices.enabled else { throw CancellationError() }
            return response
        } catch let error as DeviceIssue { throw error }
        catch is CancellationError { throw CancellationError() }
        catch let error as CocoaError { throw DeviceIssue(error.localizedDescription) }
        catch { throw DeviceIssue(error) }
    }
}
