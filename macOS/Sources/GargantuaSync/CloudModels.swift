import Foundation
import GargantuaBridge
import GargantuaCore

public enum SyncSection: String, CaseIterable, Codable, Sendable {
    case history, tabs, favorites, bookmarks, settings, home

    var label: String {
        switch self {
        case .history: "閲覧履歴"
        case .tabs: "開いているタブ"
        case .favorites: "お気に入り"
        case .bookmarks: "ブックマークとフォルダ"
        case .settings: "ブラウザ設定"
        case .home: "カスタムホーム"
        }
    }
}

struct Destination: Codable, Identifiable, Sendable, Equatable {
    enum Location: Codable, Sendable, Equatable {
        case iCloud
        case folder(Data)
        case webDAV(URL, user: String)
    }
    var id = UUID()
    let label: String
    let location: Location
    static var iCloud: Self { .init(label: "iCloud Drive", location: .iCloud) }
}

struct SyncConfiguration: Codable, Sendable {
    var enabled = false
    var keyID: UUID?
    var iCloudAccount: Data?
    var deviceName: String = {
        #if os(macOS)
        let name = "Mac"
        #else
        let name = "iPhone / iPad"
        #endif
        return name + " " + UUID().uuidString.prefix(4)
    }()
    var sections = Set(SyncSection.allCases.filter { $0 != .home })
    var destinations = [Destination.iCloud]
    var completed: [UUID: Date] = [:]

    var usesICloud: Bool { destinations.contains { $0.location == .iCloud } }
    func write(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        var url = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}

public struct SharedTabGroup: Decodable, Sendable, Identifiable {
    public let profileId: ProfileID
    public let deviceId: UUID
    public let deviceName: String
    public let tabs: [SharedTab]
    public var id: String { deviceId.uuidString + profileId.description }
}

public struct SharedTab: Decodable, Sendable, Identifiable {
    public let id: UUID
    public let url: URL
    public let title: String
    public let selected: Bool
    public let pinned: Bool
    public let updatedAt: Date
}

public struct SharedHome: Decodable, Sendable, Identifiable {
    public let profileId: ProfileID
    public let name: String
    public let count: Int
    public let version: String
    public let local: Bool
    public var id: ProfileID { profileId }
}

public struct HomePackage: Codable, Sendable, Equatable {
    public let name: String
    public let files: [String: Data]

    public init(name: String, files: [String: Data]) {
        self.name = name
        self.files = files
    }
}

public struct SyncLibrary: Decodable, Sendable {
    public let groups: [SharedTabGroup]
    public let homes: [SharedHome]
    public let retiredProfiles: [ProfileID]
    static let empty = SyncLibrary(groups: [], homes: [], retiredProfiles: [])
}

enum SyncError: Error, LocalizedError {
    case accountChanged, unavailable, download, folder, credential, mismatch, invalidURL, transport, authentication, conflict
    case tooLarge, invalidFile, home, configuration, noDestination, missingKey, needsKey, disabled

    var errorDescription: String? {
        switch self {
        case .accountChanged: "iCloud のアカウントが変わったため停止しました。アカウントを確認してから同期先を追加し直してください。"
        case .unavailable: "iCloud Drive を利用できません。サインインとアプリの権限を確認するか、iCloud Drive のフォルダを選択してください。"
        case .download: "iCloud からダウンロード中です。完了後に再試行します。"
        case .folder: "同期フォルダにアクセスできません。フォルダを選び直してください。"
        case .credential: "キーチェーンにアクセスできません。端末のロックとアプリの署名を確認してください。"
        case .missingKey: "この端末に同期キーがありません。ほかの端末でキーを表示し、入力してください。"
        case .needsKey: "この同期先には別のキーのデータがあります。元の端末の同期キーを入力してください。"
        case .mismatch: "同期キーが正しくありません。先頭の G1- からすべて入力してください。"
        case .invalidURL: "認証情報やクエリを含まない HTTPS のフォルダ URL を入力してください。"
        case .authentication: "WebDAV のユーザー名、アプリパスワード、書き込み権限を確認してください。"
        case .transport: "WebDAV のフォルダに接続できません。URL、通信状況、サーバーの設定を確認してください。"
        case .conflict: "同期中にファイルが変更されました。次回再読み込みします。"
        case .invalidFile: "ファイルを検証できません。上書きせずに停止しました。"
        case .home: "ホームのファイル形式、サイズ、権限を確認してください。"
        case .configuration: "この端末の同期設定を保存または読み込みできません。"
        case .tooLarge: "同期データのサイズが上限を超えています。同期項目を減らしてください。"
        case .noDestination: "同期先を追加してください。"
        case .disabled: "同期を有効にしてください。"
        }
    }
    static func describe(_ error: Error) -> String {
        if let e = error as? SyncError { return e.localizedDescription }
        if let e = error as? CoreFault {
            switch e.kind {
            case "InvalidSyncKey": return SyncError.mismatch.localizedDescription
            case "SyncTooLarge", "FrameTooLarge": return SyncError.tooLarge.localizedDescription
            default: return SyncError.invalidFile.localizedDescription
            }
        }
        return "同期を完了できませんでした。再試行してください。"
    }
}

struct CloudCore: Sendable {
    struct Identity: Decodable, Sendable { let fileName: String; let prefix: String }
    struct Import: Decodable, Sendable { let version: String; let changed: Bool }
    struct Export: Decodable, Sendable { let fileName: String; let version: String; let payload: String }
    struct Key: Decodable, Sendable { let key: String }
    let connection: RustCoreConnection
    private let params: CoreParameters

    init(_ connection: RustCoreConnection, _ config: SyncConfiguration, key: String) {
        self.connection = connection
        self.params = ["key": .init(key), "deviceName": .init(config.deviceName), "sections": .init(config.sections)]
    }

    func identify() async throws -> Identity { try await connection.request("sync.identity", params) }
    func export() async throws -> Export { try await connection.request("sync.export", params) }
    func receive(_ name: String, _ file: CloudFile) async throws -> Import {
        guard let text = String(data: file.data, encoding: .utf8) else { throw SyncError.invalidFile }
        var p = params
        p["fileName"] = .init(name)
        p["payload"] = .init(text)
        return try await connection.request("sync.import", p)
    }
    func library() async throws -> SyncLibrary { try await connection.request("sync.library", params) }

    func stage(_ id: ProfileID, package: HomePackage?, installedVersion: String? = nil) async throws {
        var p = params
        p["profileId"] = .init(id)
        p["value"] = .init(package)
        p["installedVersion"] = .init(installedVersion)
        try await connection.perform("sync.home.stage", p)
    }
    func download(_ home: SharedHome) async throws -> HomePackage {
        var p = params
        p["profileId"] = .init(home.profileId)
        p["version"] = .init(home.version)
        return try await connection.request("sync.home", p)
    }
}
