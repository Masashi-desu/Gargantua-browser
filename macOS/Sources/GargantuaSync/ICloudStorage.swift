import CryptoKit
import Foundation

/// Pin both the account and the logical location. A different build or a
/// temporarily unavailable provider must not fork an existing replica.
struct ICloudStorage: Sendable {
    enum Area: String, Codable, Sendable {
        case appData, drive

        var title: String {
            switch self {
            case .appData: "iCloud（アプリデータ）"
            case .drive: "iCloud Drive / Gargantua Sync"
            }
        }

        var detail: String {
            switch self {
            case .appData: "同じ Apple Account の Mac・iPhone・iPad で、Gargantua の専用領域を自動で使います。"
            case .drive: "この Mac では自動で用意します。iPhone・iPad では初回に同じフォルダを選び、Mac の QRコードを読み取ります。"
            }
        }
    }

    struct Session: Sendable {
        let area: Area
        let url: URL
        let account: Data
        fileprivate let storage: ICloudStorage

        func validate() throws {
            try storage.checkAccount(account)
            if area == .drive { try storage.checkDrive(url) }
        }
    }

    static let identifier = "iCloud.org.gargantua.browser"
    static var hasContainer: Bool {
        Bundle.main.object(forInfoDictionaryKey: "GargantuaICloudContainer") as? String == identifier
    }
    static var system: Self {
        var result = Self()
        if hasContainer {
            result.container = { FileManager.default.url(forUbiquityContainerIdentifier: identifier) }
        }
        #if os(macOS)
        // The unsandboxed Mac preview has no ubiquity entitlement. This is
        // only a candidate for the user's regular Drive, never a container.
        // Never create the provider root or assume its presence means iCloud.
        result.drive = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        #endif
        return result
    }

    var container: (@Sendable () -> URL?)?
    var drive: URL?
    var identity: @Sendable () -> (any NSCoding & NSCopying & NSObjectProtocol)? = {
        FileManager.default.ubiquityIdentityToken
    }
    var isPersonalDrive: @Sendable (URL) throws -> Bool = { url in
        let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsSharedKey])
        return values.isUbiquitousItem == true && values.ubiquitousItemIsShared == false
    }

    var preferred: Area? {
        if container != nil { return .appData }
        return drive == nil ? nil : .drive
    }

    private func currentAccount() throws -> Data {
        guard let token = identity() else { throw SyncError.unavailable }
        if token is any NSSecureCoding {
            return try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
        }
        // Foundation guarantees NSCoding, not NSSecureCoding. Never decode
        // an insecure archive. If its representation changes, require re-linking.
        let archived = try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false)
        return Data(SHA256.hash(data: archived))
    }

    private func checkAccount(_ account: Data) throws {
        guard let token = identity() else { throw SyncError.unavailable }
        if !(token is any NSSecureCoding) {
            guard try currentAccount() == account else { throw SyncError.accountChanged }
            return
        }
        let typeOfToken: AnyClass = type(of: token as AnyObject)
        guard let saved = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [typeOfToken, NSData.self, NSString.self],
                                                                   from: account),
              token.isEqual(saved) else { throw SyncError.accountChanged }
    }

    private func checkDrive(_ url: URL) throws {
        // Re-read the provider's flags. URL may have cached values from an
        // earlier access before a move or a change in sharing permissions.
        var current = url
        current.removeAllCachedResourceValues()
        guard current.isFileURL, current.resolvingSymlinksInPath().path == current.standardizedFileURL.path,
              try isPersonalDrive(current) else { throw SyncError.unavailable }
        let values = try current.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isWritableKey])
        guard values.isDirectory == true, values.isSymbolicLink == false, values.isWritable == true
        else { throw SyncError.unavailable }
    }

    /// Only called after opt-in. Resolving the container can block and must
    /// run off the main actor. Persist no absolute path or cloud credential.
    func open(area savedArea: Area?, account savedAccount: Data?) async throws -> Session {
        try Task.checkCancellation()
        guard let area = savedArea ?? preferred else { throw SyncError.unavailable }
        let account = try savedAccount ?? currentAccount()
        try checkAccount(account)
        let manager = FileManager.default
        let url: URL
        if area == .drive {
            guard let drive else { throw SyncError.unavailable }
            try checkDrive(drive)
            url = drive.appendingPathComponent("Gargantua Sync", isDirectory: true)
        } else {
            guard let container else { throw SyncError.requiresContainer }
            guard let root = container() else { throw SyncError.unavailable }
            url = root.appendingPathComponent("Sync", isDirectory: true)
        }
        try Task.checkCancellation()
        try checkAccount(account)
        if !manager.fileExists(atPath: url.path) {
            do { try manager.createDirectory(at: url, withIntermediateDirectories: false) }
            catch let error as CocoaError where error.code == .fileWriteFileExists {
                // The provider or another instance created it. Validate it below.
            }
        }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else { throw SyncError.unavailable }
        let session = Session(area: area, url: url, account: account, storage: self)
        try session.validate()
        return session
    }
}
