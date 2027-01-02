import Foundation
import GargantuaCore
import GargantuaRuntime
import Testing

@Suite("Profile avatar originals")
struct ProfileAvatarRuntimeTests {
    @Test("The first confirmed crop is persisted with the selected original")
    func importCrop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id: ProfileID
        let square = Data("confirmed".utf8)
        let original = Data("selected".utf8)
        let crop = AvatarCrop(x: 0.125, y: 0.25, zoom: 2)
        let avatar = ProfileAvatarAppearance(kind: .image, imageData: square)
        do {
            let runtime = try await GargantuaRuntime.open(at: root)
            id = try await runtime.createProfile(name: "Selection").id
            try await runtime.updateAvatar(avatar, source: original, for: id, crop: crop)
        }
        let runtime = try await GargantuaRuntime.open(at: root)
        let saved = await runtime.avatarSource(for: id, matching: square)
        #expect(saved?.bytes == original)
        #expect(saved?.crop == crop)
        await #expect(throws: GargantuaRuntimeError.self) {
            try await runtime.updateAvatar(avatar, source: Data("invalid".utf8), for: id, crop: .init(zoom: 5))
        }
        #expect(await runtime.avatarSource(for: id, matching: square)?.bytes == original)
        try await runtime.updateAvatar(avatar, source: Data("replacement".utf8), for: id)
        #expect(await runtime.avatarSource(for: id, matching: square)?.crop == AvatarCrop())
    }

    @Test("Crop bounds use the original aspect ratio and never extend beyond the image")
    func bounds() {
        let landscape = CGSize(width: 120, height: 60)
        #expect(AvatarCrop().pixelRect(in: landscape) == CGRect(x: 30, y: 0, width: 60, height: 60))
        let corner = AvatarCrop(x: 0, y: 1, zoom: 2)
        #expect(corner.pixelRect(in: landscape) == CGRect(x: 0, y: 30, width: 30, height: 30))
        #expect(corner.pixelRect(in: CGSize(width: 60, height: 120)) == CGRect(x: 0, y: 90, width: 30, height: 30))
        #expect(!AvatarCrop(x: .nan).isValid)
        #expect(!AvatarCrop(zoom: 0).isValid)
        #expect(!AvatarCrop(zoom: 4.01).isValid)
    }

    @Test("The source and crop survive restart, including edits producing the same square")
    func recrop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id: ProfileID
        let bytes = Data("uncropped".utf8)
        let first = Data("first".utf8)
        let second = Data("second".utf8)
        let avatar = ProfileAvatarAppearance(kind: .image, imageData: second)
        let crop = AvatarCrop(x: 0.25, y: 0.7, zoom: 3)
        do {
            let runtime = try await GargantuaRuntime.open(at: root)
            id = try await runtime.createProfile(name: "Crop").id
            try await runtime.updateAvatar(.init(kind: .image, imageData: first), source: bytes, for: id)
            #expect(await runtime.avatarSource(for: id, matching: first)?.crop == AvatarCrop())
            try await runtime.updateAvatar(avatar, source: nil, for: id, crop: .init(zoom: 2), recropping: first)
            try await runtime.updateAvatar(avatar, source: nil, for: id, crop: crop, recropping: second)
            await #expect(throws: GargantuaRuntimeError.self) {
                try await runtime.updateAvatar(avatar, source: nil, for: id, crop: .init(), recropping: first)
            }
        }
        let reopened = try await GargantuaRuntime.open(at: root)
        let restored = await reopened.avatarSource(for: id, matching: second)
        #expect(restored?.bytes == bytes)
        #expect(restored?.crop == crop)
        try await reopened.updateAvatar(.init(kind: .image, imageData: first), source: nil, for: id, recropping: second)
        #expect(await reopened.avatarSource(for: id, matching: first)?.crop == AvatarCrop())
        try await reopened.updateAvatar(.init(), source: nil, for: id)
        let directory = await reopened.profileStorageRoot(id).appendingPathComponent("Avatar")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test("Originals survive reopening, stay separate for identical crops and follow profile deletion")
    func reopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first: ProfileID
        let second: ProfileID
        let square = Data("shared square".utf8)
        let avatar = ProfileAvatarAppearance(kind: .image, imageData: square)
        let horizontal = Data("horizontal source".utf8)
        let vertical = Data("vertical source".utf8)
        do {
            let runtime = try await GargantuaRuntime.open(at: root)
            first = try await runtime.createProfile(name: "First").id
            second = try await runtime.createProfile(name: "Second").id
            try await runtime.updateAvatar(avatar, source: horizontal, for: first)
            try await runtime.updateAvatar(avatar, source: vertical, for: second)
        }

        let runtime = try await GargantuaRuntime.open(at: root)
        let restored = try #require(await runtime.core.profile(id: first))
        #expect(restored.appearance.avatar == avatar)
        #expect(await runtime.avatarSource(for: first, matching: square)?.bytes == horizontal)
        #expect(await runtime.avatarSource(for: second, matching: square)?.bytes == vertical)
        #expect(await runtime.avatarSource(for: first, matching: Data("unrelated".utf8)) == nil)
        try await runtime.updateAvatar(avatar, source: vertical, for: first)
        #expect(await runtime.avatarSource(for: first, matching: square)?.bytes == vertical)
        try await runtime.updateAvatar(.init(colorHex: "#195384"), source: nil, for: first)
        let directory = await runtime.profileStorageRoot(first).appendingPathComponent("Avatar")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        let other = await runtime.profileStorageRoot(second)
        try await runtime.deleteProfile(second)
        #expect(!FileManager.default.fileExists(atPath: other.path))
    }

    @Test("Missing originals fall back to the saved icon and a failed import preserves it")
    func fallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        var profile = try await runtime.createProfile(name: "Older icon")
        let square = Data("square".utf8)
        profile.appearance.avatar = .init(kind: .image, imageData: square)
        try await runtime.updateProfile(profile)
        let id = profile.id
        #expect(await runtime.avatarSource(for: id, matching: square)?.bytes == nil)
        let directory = await runtime.profileStorageRoot(id).appendingPathComponent("Avatar")
        try Data("unwritable destination".utf8).write(to: directory)
        let avatar = ProfileAvatarAppearance(kind: .image, imageData: Data("new crop".utf8))
        await #expect(throws: CocoaError.self) {
            try await runtime.updateAvatar(avatar, source: Data("new image".utf8), for: id)
        }
        #expect(await runtime.core.profile(id: id)?.appearance.avatar.imageData == square)

        let ephemeral = try await runtime.createProfile(name: "Private", isEphemeral: true)
        await #expect(throws: GargantuaRuntimeError.self) {
            try await runtime.updateAvatar(avatar, source: square, for: ephemeral.id)
        }
        let ephemeralRoot = await runtime.profileStorageRoot(ephemeral.id)
        #expect(!FileManager.default.fileExists(atPath: ephemeralRoot.path))
    }

    @Test("A synced replacement cannot display the previous local source")
    func receivedAvatar() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        var profile = try await runtime.createProfile(name: "Synced")
        let old = Data("local".utf8)
        let new = Data("synced".utf8)
        try await runtime.updateAvatar(.init(kind: .image, imageData: old), source: Data("full".utf8), for: profile.id)
        profile.appearance.avatar = .init(kind: .image, imageData: new)
        try await runtime.core.updateProfile(profile)
        _ = try await runtime.refreshSynchronizedProfiles()
        #expect(await runtime.avatarSource(for: profile.id, matching: new) == nil)
        let directory = await runtime.profileStorageRoot(profile.id).appendingPathComponent("Avatar")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
}
