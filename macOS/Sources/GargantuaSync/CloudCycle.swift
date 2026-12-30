import CryptoKit
import Foundation

struct CloudFile: Sendable {
    static let maxSize = 20 * 1024 * 1024
    static func limit(_ name: String) -> Int { name.hasSuffix(".gfd") ? 16 * 1024 : maxSize }
    let data: Data
    let tag: String
    var signature: CloudSignature { CloudSignature(data: data, tag: tag) }

    init(data: Data, tag: String = "") throws {
        guard !data.isEmpty else { throw SyncError.invalidFile }
        guard data.count <= Self.maxSize else { throw SyncError.tooLarge }
        self.data = data
        self.tag = tag
    }

    // A server listing, bookmark or provider-supplied display name must
    // never choose a path, an origin or a different device's write target.
    static func validName(_ name: String) -> Bool {
        let bytes = name.utf8
        guard bytes.count == 83, name.hasPrefix("gargantua-"), name.hasSuffix(".gcs") || name.hasSuffix(".gfd"),
              name.dropFirst(10).prefix(32).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              name.dropFirst(42).first == "-" else { return false }
        let device = String(name.dropFirst(43).dropLast(4))
        return UUID(uuidString: device)?.uuidString.lowercased() == device
    }
}

// Keep only a digest and a validated strong ETag between foreground cycles.
// Never cache the raw key, a provider credential or a file body.
struct CloudSignature: Sendable {
    let digest: String
    let strongTag: String?

    init(data: Data, tag: String = "") {
        digest = Data(SHA256.hash(data: data)).base64EncodedString()
        strongTag = (2...256).contains(tag.utf8.count) && tag.first == "\"" && tag.last == "\""
            && tag.dropFirst().dropLast().utf8.allSatisfy({ $0 > 32 && $0 < 127 && $0 != 34 }) ? tag : nil
    }
}

protocol CloudTransport: Sendable {
    func list() async throws -> [String]
    func read(_ name: String) async throws -> CloudFile
    func read(_ name: String, ifNoneMatch tag: String?) async throws -> CloudFile?
    func write(_ file: CloudCore.Export, replacing: CloudSignature?) async throws
}

extension CloudTransport {
    func read(_ name: String, ifNoneMatch tag: String?) async throws -> CloudFile? { try await read(name) }
}

struct CloudCycle: Sendable {
    typealias Open = @Sendable (Destination) throws -> any CloudTransport
    struct Verified: Sendable {
        let signature: CloudSignature
        let version: String
    }
    typealias Receipts = [UUID: [String: Verified]]
    struct Ready {
        let id: UUID
        let transport: any CloudTransport
        let own: Verified?
        let cards: Set<String>
    }
    struct Result: Sendable {
        var successes: Set<UUID> = []
        var errors: [UUID: String] = [:]
        var changed = false
        var requestSent = false
        var deviceIssue: String?
        var receipts: Receipts = [:]
        var library: SyncLibrary = .empty
    }
    let core: CloudCore
    let destinations: [Destination]
    let open: Open

    func transfer(previous: Receipts) async throws -> Result {
        let identity = try await core.identify()
        var ready = [Ready]()
        var result = Result()
        var imported = [String: String]()
        for destination in destinations {
            try Task.checkCancellation()
            do {
                let transport = try open(destination)
                let names = try await transport.list().filter(CloudFile.validName)
                let all = names.filter { $0.hasSuffix(".gcs") }
                let cards = Set(names.filter { $0.hasPrefix(identity.prefix) && $0.hasSuffix(".gfd") })
                let files = Set(all.filter { $0.hasPrefix(identity.prefix) })
                guard files.count < 64 || (files.count == 64 && files.contains(identity.fileName))
                else { throw SyncError.tooLarge }
                var checked = [String: Verified]()
                for name in files.sorted() {
                    try Task.checkCancellation()
                    let known = previous[destination.id]?[name]
                    let tag = known?.signature.strongTag
                    guard let cloud = try await transport.read(name, ifNoneMatch: tag) else {
                        guard let known, tag != nil else { throw SyncError.invalidFile }
                        checked[name] = known
                        continue
                    }
                    try Task.checkCancellation()
                    let signature = cloud.signature
                    let digest = name + signature.digest
                    if known?.signature.digest == signature.digest { imported[digest] = known?.version }
                    if imported[digest] == nil {
                        let receipt = try await core.receive(name, cloud)
                        result.changed = result.changed || receipt.changed
                        imported[digest] = receipt.version
                    }
                    guard let version = imported[digest] else { throw SyncError.invalidFile }
                    checked[name] = Verified(signature: signature, version: version)
                }
                result.receipts[destination.id] = checked
                ready.append(Ready(id: destination.id, transport: transport, own: checked[identity.fileName], cards: cards))
            } catch {
                result.errors[destination.id] = SyncError.describe(error)
            }
        }
        try Task.checkCancellation()
        // Never replace a failed destination's data. Healthy providers still
        // converge even if another is offline or contains an unreadable file.
        if !ready.isEmpty {
            do {
                let file = try await core.export()
                guard file.fileName == identity.fileName else { throw SyncError.conflict }
                var uploaded: Verified?
                for target in ready {
                    try Task.checkCancellation()
                    do {
                        if file.version != target.own?.version {
                            try await target.transport.write(file, replacing: target.own?.signature)
                            if uploaded == nil {
                                uploaded = Verified(signature: CloudSignature(data: Data(file.payload.utf8)),
                                                    version: file.version)
                            }
                            result.receipts[target.id]?[file.fileName] = uploaded
                        }
                        result.successes.insert(target.id)
                    } catch {
                        result.errors[target.id] = SyncError.describe(error)
                    }
                }
            } catch {
                // Previously imported records were already committed. Make
                // them visible even if the combined export was too large.
                try Task.checkCancellation()
                for target in ready { result.errors[target.id] = SyncError.describe(error) }
            }
        }
        try Task.checkCancellation()
        if identity.fileExchange == true {
            // An unavailable device announcement must never block bookmark sync.
            let ownName = String(identity.fileName.dropLast(4)) + ".gfd"
            for target in ready where result.successes.contains(target.id) {
                try Task.checkCancellation()
                do { try await exchangeCards(target, ownName: ownName) }
                catch { result.deviceIssue = SyncError.describe(error) }
            }
        }
        result.library = try await core.library()
        return result
    }

    private func exchangeCards(_ target: Ready, ownName: String) async throws {
        struct Card: Encodable, Sendable { let fileName: String; let payload: String }
        struct Update: Decodable, Sendable { let fileName: String; let version: String; let payload: String? }
        guard target.cards.count < 64 || (target.cards.count == 64 && target.cards.contains(ownName))
        else { throw SyncError.tooLarge }
        var files = [Card]()
        var signature: CloudSignature?
        for name in target.cards.sorted() {
            try Task.checkCancellation()
            let file = try await target.transport.read(name)
            guard file.data.count <= CloudFile.limit(name), let payload = String(data: file.data, encoding: .utf8)
            else { throw SyncError.invalidFile }
            files.append(Card(fileName: name, payload: payload))
            if name == ownName { signature = file.signature }
        }
        var params = core.params
        params["files"] = .init(files)
        let update: Update = try await core.connection.request("sync.files.exchange", params)
        guard update.fileName == ownName else { throw SyncError.conflict }
        if let payload = update.payload {
            try Task.checkCancellation()
            try await target.transport.write(.init(fileName: ownName, version: update.version, payload: payload),
                                             replacing: signature)
        }
    }
}
