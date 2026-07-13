import Foundation
import GargantuaCore

/// Imports format-native package manifests into Gargantua's common metadata. Mapped permissions
/// are requests only; install and enable never turn them into grants.
public enum ExtensionPackageManifestLoader {
    private static let maximumManifestBytes = 1 * 1_024 * 1_024

    public static func load(
        format: GargantuaCore.ExtensionFormat,
        id: ExtensionID,
        packageRoot: URL
    ) throws -> GargantuaExtensionManifest {
        switch format {
        case .chromium, .webKit:
            try loadWebExtension(format: format, id: id, packageRoot: packageRoot)
        case .gargantua:
            try loadGargantua(id: id, packageRoot: packageRoot)
        }
    }

    private static func loadWebExtension(
        format: GargantuaCore.ExtensionFormat,
        id: ExtensionID,
        packageRoot: URL
    ) throws -> GargantuaExtensionManifest {
        let manifestURL = packageRoot.appendingPathComponent("manifest.json")
        let (object, nativeManifest) = try readObject(at: manifestURL)
        guard let name = boundedString(object["name"], maximumBytes: 256),
              let version = boundedString(object["version"], maximumBytes: 128),
              let manifestVersion = integer(object["manifest_version"]),
              [2, 3].contains(manifestVersion) else {
            throw ExtensionError.invalidManifest(
                "WebExtension name, version, and manifest_version 2 or 3 are required"
            )
        }
        var nativePermissions = stringArray(object["permissions"])
        nativePermissions.formUnion(stringArray(object["host_permissions"]))
        let requested = mapWebExtensionPermissions(nativePermissions)
        let engine: RenderingEngineID = format == .chromium ? .chromium : .webkit
        return GargantuaExtensionManifest(
            id: id,
            name: name,
            version: version,
            format: format,
            entryPoint: "manifest.json",
            supportedEngines: [engine],
            requestedPermissions: requested,
            nativeManifest: nativeManifest
        )
    }

    private static func loadGargantua(
        id: ExtensionID,
        packageRoot: URL
    ) throws -> GargantuaExtensionManifest {
        let manifestURL = packageRoot.appendingPathComponent("gargantua-extension.json")
        let (object, nativeManifest) = try readObject(at: manifestURL)
        guard let declaredID = boundedString(object["id"], maximumBytes: 255),
              declaredID == id.rawValue,
              let name = boundedString(object["name"], maximumBytes: 256),
              let version = boundedString(object["version"], maximumBytes: 128),
              let entryPoint = boundedString(object["entryPoint"], maximumBytes: 1_024) else {
            throw ExtensionError.invalidManifest(
                "Gargantua manifest id, name, version, and entryPoint are required"
            )
        }
        let permissionNames = stringArray(object["requestedPermissions"])
        let permissions = try Set(permissionNames.map { value in
            guard let permission = ExtensionPermission(rawValue: value) else {
                throw ExtensionError.invalidManifest("unknown Gargantua permission: \(value)")
            }
            return permission
        })
        let engineValues = stringArray(object["supportedEngines"])
        let engines = Set(engineValues.map(RenderingEngineID.init(rawValue:)))
        let minimumAPIVersion = integer(object["minimumAPIVersion"]) ?? 1
        return GargantuaExtensionManifest(
            id: id,
            name: name,
            version: version,
            format: .gargantua,
            entryPoint: entryPoint,
            supportedEngines: engines,
            requestedPermissions: permissions,
            minimumAPIVersion: minimumAPIVersion,
            nativeManifest: nativeManifest
        )
    }

    private static func mapWebExtensionPermissions(_ values: Set<String>) -> Set<ExtensionPermission> {
        var result: Set<ExtensionPermission> = []
        for value in values {
            switch value {
            case "storage", "unlimitedStorage":
                result.formUnion([.dataRead, .dataWrite])
            case "tabs", "activeTab":
                result.insert(.pageRead)
            case "scripting":
                result.insert(.pageModify)
            case "debugger":
                result.insert(.devTools)
            case "nativeMessaging":
                result.insert(.agentOperate)
            case "webRequest", "webRequestBlocking", "proxy", "cookies":
                result.insert(.externalNetwork)
            default:
                if value == "<all_urls>" || value.contains("://") {
                    result.insert(.externalNetwork)
                    if value.lowercased().hasPrefix("file://") { result.insert(.localFilesRead) }
                }
            }
        }
        return result
    }

    private static func readObject(at url: URL) throws -> ([String: Any], JSONValue) {
        let resource = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard resource.isRegularFile == true,
              let fileSize = resource.fileSize,
              fileSize <= maximumManifestBytes else {
            throw ExtensionError.invalidManifest("manifest is missing or exceeds 1 MiB")
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let value = try JSONSerialization.jsonObject(with: data, options: [])
        guard let object = value as? [String: Any] else {
            throw ExtensionError.invalidManifest("manifest root must be a JSON object")
        }
        return (object, try JSONDecoder().decode(JSONValue.self, from: data))
    }

    private static func boundedString(_ value: Any?, maximumBytes: Int) -> String? {
        guard let value = value as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.utf8.count <= maximumBytes else { return nil }
        return value
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double.rounded() == double,
              double >= Double(Int.min), double <= Double(Int.max) else { return nil }
        return Int(double)
    }

    private static func stringArray(_ value: Any?) -> Set<String> {
        guard let values = value as? [Any] else { return [] }
        return Set(values.compactMap { $0 as? String })
    }
}
