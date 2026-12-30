import Foundation
import GargantuaBridge

/// Only public device summaries and sealed transport messages leave the
/// core. The PC never hands a device the key used for another device.
struct SyncPairing: Decodable, Sendable {
    struct Device: Decodable, Identifiable, Sendable {
        let id: String
        let replacing: String?
        let name: String
        let code: String
    }
    struct Post: Decodable, Sendable {
        let fileName: String
        let payload: String
    }
    struct Client: Decodable, Sendable {
        enum Status: String, Decodable, Sendable {
            case pending, approved, rejected, revoked, expired
        }
        let code: String
        let status: Status
        let request: Post

        var stopReason: String? {
            switch status {
            case .rejected: "PC で登録申請が拒否されました。新しい QRコードで申請し直してください。"
            case .revoked: "PC でこの端末のキーが削除されました。再登録には新しい QRコードが必要です。"
            default: nil
            }
        }
    }
    let devices: [Device]
    let pending: Device?
    let prefix: String?
    let expires: TimeInterval?
    let posts: [Post]
    let client: Client?

    var canJoin: Bool { devices.isEmpty && expires == nil && pending == nil }

    var waiting: Bool {
        if let client { return client.status == .pending }
        return expires != nil
    }
}

extension CloudCore {
    func pairing(_ action: String = "status", _ options: CoreParameters = [:]) async throws -> SyncPairing {
        try await connection.request("sync.pair." + action, params.merging(options) { original, _ in original })
    }

    func linked(to id: String) -> Self {
        var channel = self
        channel.params["link"] = .init(id)
        return channel
    }
}

extension CloudCycle {
    /// A pending client can publish only an encrypted registration request.
    /// A PC with no remaining devices publishes only revocation notices.
    func run(previous: Receipts = [:]) async throws -> Result {
        var plan = try await core.pairing()
        var result = Result()
        var targets = [Destination]()
        for destination in destinations {
            try Task.checkCancellation()
            do {
                let transport = try open(destination)
                let names = Set(try await transport.list().filter { CloudFile.validName($0) && $0.hasSuffix(".gfd") })
                if let client = plan.client {
                    if client.stopReason != nil { return result }
                    let request = client.request
                    let notice = try await existing(request, in: names, on: transport)
                    if let notice, notice.data != Data(request.payload.utf8) {
                        guard let payload = String(data: notice.data, encoding: .utf8) else { throw SyncError.invalidFile }
                        plan = try await core.pairing("check", ["fileName": .init(request.fileName), "payload": .init(payload)])
                        if plan.client?.stopReason != nil { return result }
                    } else if notice == nil, client.status == .pending {
                        try await publish(request, replacing: nil, on: transport)
                    }
                    if plan.client?.status != .approved {
                        result.requestSent = client.status == .pending
                        continue
                    }
                } else {
                    if let prefix = plan.prefix {
                        for name in names.filter({ $0.hasPrefix(prefix) }).sorted().prefix(64) {
                            try Task.checkCancellation()
                            guard let file = try? await transport.read(name), file.data.count <= CloudFile.limit(name),
                                  let payload = String(data: file.data, encoding: .utf8), payload.hasPrefix("GPR2."),
                                  let updated = try? await core.pairing("receive", ["fileName": .init(name), "payload": .init(payload)])
                            else { continue }
                            plan = updated
                            break
                        }
                    }
                    for post in plan.posts {
                        try Task.checkCancellation()
                        do {
                            let old = try await existing(post, in: names, on: transport)
                            if old?.data != Data(post.payload.utf8) {
                                try await publish(post, replacing: old?.signature, on: transport)
                            }
                        } catch {
                            // A damaged notice for one device must not block other devices.
                            result.errors[destination.id] = SyncError.describe(error)
                        }
                    }
                }
                targets.append(destination)
            } catch {
                result.errors[destination.id] = SyncError.describe(error)
            }
        }
        try Task.checkCancellation()
        if !targets.isEmpty {
            let channels = plan.client == nil ? plan.devices.map { core.linked(to: $0.id) } : [core]
            for channel in channels {
                try Task.checkCancellation()
                let cycle = CloudCycle(core: channel, destinations: targets, open: open)
                let partial = try await cycle.transfer(previous: previous)
                result.successes.formUnion(partial.successes)
                result.errors.merge(partial.errors) { first, _ in first }
                result.changed = result.changed || partial.changed
                result.deviceIssue = result.deviceIssue ?? partial.deviceIssue
                for (id, checked) in partial.receipts {
                    result.receipts[id, default: [:]].merge(checked) { _, latest in latest }
                }
            }
            if channels.isEmpty { result.successes = Set(targets.map(\.id)) }
        }
        result.successes.subtract(result.errors.keys)
        result.library = try await core.library()
        return result
    }

    private func existing(_ post: SyncPairing.Post, in names: Set<String>,
                          on transport: any CloudTransport) async throws -> CloudFile? {
        guard CloudFile.validName(post.fileName), post.fileName.hasSuffix(".gfd") else { throw SyncError.invalidFile }
        guard names.contains(post.fileName) else { return nil }
        let file = try await transport.read(post.fileName)
        guard file.data.count <= CloudFile.limit(post.fileName) else { throw SyncError.tooLarge }
        return file
    }

    private func publish(_ post: SyncPairing.Post, replacing prior: CloudSignature?,
                         on transport: any CloudTransport) async throws {
        try Task.checkCancellation()
        try await transport.write(.init(fileName: post.fileName, version: "", payload: post.payload), replacing: prior)
    }
}
