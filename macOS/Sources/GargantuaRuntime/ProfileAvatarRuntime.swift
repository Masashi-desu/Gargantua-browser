import CryptoKit
import Foundation
import GargantuaCore

/// Center in fractions of the original image, measured from the top left.
/// At 1× the crop spans the shorter side of the source.
public struct AvatarCrop: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var zoom: Double

    public init(x: Double = 0.5, y: Double = 0.5, zoom: Double = 1) {
        self.x = x
        self.y = y
        self.zoom = zoom
    }

    public var isValid: Bool {
        (0...1).contains(x) && (0...1).contains(y) && (1...4).contains(zoom)
    }

    public func clamped(to size: CGSize) -> Self {
        guard x.isFinite, y.isFinite, (1...4).contains(zoom), size.width > 0, size.height > 0 else { return Self() }
        let radius = min(size.width, size.height) / (2 * zoom)
        let dx = radius / size.width, dy = radius / size.height
        return Self(x: min(1 - dx, max(dx, x)), y: min(1 - dy, max(dy, y)), zoom: zoom)
    }

    public func pixelRect(in size: CGSize) -> CGRect {
        let crop = clamped(to: size)
        let side = max(1, (min(size.width, size.height) / crop.zoom).rounded())
        func origin(_ center: Double, _ length: Double) -> Double {
            min(length - side, max(0, (center * length - side / 2).rounded(.down)))
        }
        return CGRect(x: origin(crop.x, size.width), y: origin(crop.y, size.height), width: side, height: side)
    }
}

// Only the square PNG belongs to the portable profile. An uncropped photo can
// contain private details outside the badge, so keep it under this Mac's profile.
extension GargantuaRuntime {
    public static let avatarSourceLimit = 20 * 1_024 * 1_024

    public func updateAvatar(_ avatar: ProfileAvatarAppearance, source: Data?, for id: ProfileID,
                             crop: AvatarCrop = .init(), recropping previous: Data? = nil) async throws {
        guard let original = await core.profile(id: id), !original.isEphemeral else {
            throw GargantuaRuntimeError.boundaryViolation("A regular profile is required")
        }
        try ensureProfileIsActive(id)
        guard updatingAvatars.insert(id).inserted else {
            throw GargantuaRuntimeError.unavailable("アバターを保存中です。")
        }
        defer { updatingAvatars.remove(id) }

        let store = AvatarSourceStore(root: profileStorageRoot(id))
        switch (avatar.kind, avatar.imageData, source, previous) {
        case let (.image, square?, bytes?, nil) where !square.isEmpty && crop.isValid &&
                (1...Self.avatarSourceLimit).contains(bytes.count):
            try store.save(bytes, matching: square, crop: crop)
        case let (.image, square?, nil, prior?) where !square.isEmpty && crop.isValid &&
                original.appearance.avatar.imageData == prior:
            try store.recrop(from: prior, to: square, crop: crop)
        case (.color, nil, nil, nil):
            break
        default:
            throw GargantuaRuntimeError.unavailable("アバター画像を保存できません。")
        }

        if original.appearance.avatar != avatar {
            var profile = original
            profile.appearance.avatar = avatar
            profile.updatedAt = Date()
            do {
                try await updateProfile(profile, original: original)
            } catch {
                store.discardOthers(keeping: original.appearance.avatar)
                throw error
            }
        }
        store.discardOthers(keeping: avatar)
    }

    public func avatarSource(for id: ProfileID, matching square: Data) async -> (bytes: Data, crop: AvatarCrop)? {
        guard let profile = await core.profile(id: id), !profile.isEphemeral,
              profile.appearance.avatar.kind == .image, profile.appearance.avatar.imageData == square else { return nil }
        do { try ensureProfileIsActive(id) } catch { return nil }
        return AvatarSourceStore(root: profileStorageRoot(id)).load(matching: square)
    }

    // Recover after interrupted writes and drop local originals superseded by sync.
    func reconcileAvatarSources(_ profiles: [BrowserProfile]) {
        for profile in profiles where !profile.isEphemeral && !updatingAvatars.contains(profile.id) {
            AvatarSourceStore(root: profileStorageRoot(profile.id)).discardOthers(keeping: profile.appearance.avatar)
        }
    }
}

private struct AvatarSourceStore {
    let root: URL

    private var directory: URL { root.appendingPathComponent("Avatar", isDirectory: true) }

    private func key(_ square: Data) -> String {
        SHA256.hash(data: square).map { String(format: "%02x", $0) }.joined()
    }

    private func file(_ square: Data, _ suffix: String) -> URL {
        directory.appendingPathComponent(key(square)).appendingPathExtension(suffix)
    }

    private var isLocal: Bool {
        directory.resolvingSymlinksInPath().path == directory.standardizedFileURL.path
    }

    func save(_ source: Data, matching square: Data, crop: AvatarCrop) throws {
        guard isLocal else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let original = file(square, "original")
        let metadata = file(square, "crop")
        guard original.resolvingSymlinksInPath().path == original.standardizedFileURL.path,
              metadata.resolvingSymlinksInPath().path == metadata.standardizedFileURL.path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        // Different originals can produce the same square. Preserve its old crop if the import fails.
        let previous = read(metadata, limit: 1024)
        try JSONEncoder().encode(crop).write(to: metadata, options: .atomic)
        do {
            try source.write(to: original, options: .atomic)
        } catch {
            if let previous { try? previous.write(to: metadata, options: .atomic) }
            else { try? FileManager.default.removeItem(at: metadata) }
            throw error
        }
    }

    // Link the original under the new crop's key before changing the portable PNG.
    // Keep the old pair until the profile update succeeds, without copying a large photo.
    func recrop(from previous: Data, to square: Data, crop: AvatarCrop) throws {
        let original = file(previous, "original"), next = file(square, "original")
        let metadata = file(square, "crop")
        guard isLocal, metadata.resolvingSymlinksInPath().path == metadata.standardizedFileURL.path,
              try original.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
              original.resolvingSymlinksInPath().path == original.standardizedFileURL.path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        if next != original { try FileManager.default.linkItem(at: original, to: next) }
        do {
            try JSONEncoder().encode(crop).write(to: metadata, options: .atomic)
        } catch {
            if next != original { try? FileManager.default.removeItem(at: next) }
            throw error
        }
    }

    func load(matching square: Data) -> (bytes: Data, crop: AvatarCrop)? {
        guard isLocal, let bytes = read(file(square, "original"), limit: GargantuaRuntime.avatarSourceLimit) else { return nil }
        let crop = read(file(square, "crop"), limit: 1024).flatMap { try? JSONDecoder().decode(AvatarCrop.self, from: $0) }
        return (bytes, crop ?? AvatarCrop())
    }

    private func read(_ file: URL, limit: Int) -> Data? {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, (1...limit).contains(size),
              let bytes = try? Data(contentsOf: file), bytes.count == size else { return nil }
        return bytes
    }

    func discardOthers(keeping avatar: ProfileAvatarAppearance) {
        guard isLocal, let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return }
        let keep = avatar.kind == .image ? avatar.imageData.map(key) : nil
        for file in files where ["original", "crop"].contains(file.pathExtension) {
            let key = file.deletingPathExtension().lastPathComponent
            guard key != keep, key.count == 64, key.allSatisfy(\.isHexDigit),
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }
}
