import CryptoKit
import Foundation
import GargantuaCore

public actor SharedHTTPCache {
    private struct Record: Codable, Sendable {
        var key: String
        var partition: String
        var url: URL
        var statusCode: Int
        var headers: [String: String]
        var storedAt: Date
        var expiresAt: Date
        var lastAccessedAt: Date
        var bodyFile: String
        var byteCount: Int
    }

    private let root: URL
    private let indexURL: URL
    private let maximumBytes: Int
    private var records: [String: Record]

    public init(root: URL, maximumBytes: Int = 512 * 1_024 * 1_024) throws {
        self.root = root
        self.indexURL = root.appendingPathComponent("index.json")
        self.maximumBytes = maximumBytes
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        if let data = try? Data(contentsOf: indexURL),
           let decoded = try? JSONDecoder().decode([String: Record].self, from: data) {
            records = decoded
        } else {
            records = [:]
        }
    }

    public func response(for request: NetworkRequest, now: Date = Date()) -> NetworkResponse? {
        guard request.method == "GET" else { return nil }
        let key = cacheKey(for: request)
        guard var record = records[key], record.expiresAt > now else { return nil }
        let bodyURL = root.appendingPathComponent(record.bodyFile)
        guard let body = try? Data(contentsOf: bodyURL) else {
            records.removeValue(forKey: key)
            return nil
        }
        record.lastAccessedAt = now
        records[key] = record
        return NetworkResponse(
            url: record.url,
            statusCode: record.statusCode,
            headers: record.headers,
            body: body,
            source: .sharedCache
        )
    }

    public func store(_ response: NetworkResponse, for request: NetworkRequest, now: Date = Date()) throws {
        guard isCacheable(response, for: request) else { return }
        let key = cacheKey(for: request)
        let bodyFile = key + ".body"
        let sanitizedHeaders = response.headers.filter { $0.key.caseInsensitiveCompare("Set-Cookie") != .orderedSame }
        let record = Record(
            key: key,
            partition: request.partition,
            url: response.url,
            statusCode: response.statusCode,
            headers: sanitizedHeaders,
            storedAt: now,
            expiresAt: expiry(for: response.headers, now: now),
            lastAccessedAt: now,
            bodyFile: bodyFile,
            byteCount: response.body.count
        )
        try response.body.write(to: root.appendingPathComponent(bodyFile), options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: root.appendingPathComponent(bodyFile).path
        )
        records[key] = record
        try evictIfNeeded()
        try persistIndex()
    }

    public func removePartition(_ partition: String) throws {
        let doomed = records.values.filter { $0.partition == partition }
        for record in doomed {
            let bodyURL = root.appendingPathComponent(record.bodyFile)
            if FileManager.default.fileExists(atPath: bodyURL.path) {
                try FileManager.default.removeItem(at: bodyURL)
            }
            records.removeValue(forKey: record.key)
        }
        try persistIndex()
    }

    public func removeAll() throws {
        for record in records.values {
            let bodyURL = root.appendingPathComponent(record.bodyFile)
            if FileManager.default.fileExists(atPath: bodyURL.path) {
                try FileManager.default.removeItem(at: bodyURL)
            }
        }
        records.removeAll()
        try persistIndex()
    }

    public func totalByteCount() -> Int {
        records.values.reduce(0) { $0 + $1.byteCount }
    }

    /// Returns opaque, profile-partitioned resource leases for an engine-switch plan. Callers
    /// never receive cache file paths; the target engine reuses the representations through the
    /// authenticated loopback Network Service.
    public func references(partition: String, limit: Int = 512) -> [SharedResourceReference] {
        records.values
            .filter { $0.partition == partition }
            .sorted { $0.lastAccessedAt > $1.lastAccessedAt }
            .prefix(max(0, min(limit, 2_048)))
            .map { record in
                SharedResourceReference(
                    cacheKey: record.key,
                    url: record.url,
                    validationTag: record.headers.first {
                        $0.key.caseInsensitiveCompare("ETag") == .orderedSame
                    }?.value
                )
            }
    }

    private func cacheKey(for request: NetworkRequest) -> String {
        let selectedHeaders = ["Accept", "Accept-Language", "Accept-Encoding"]
            .map { name in request.headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value ?? "" }
            .joined(separator: "\u{1f}")
        let material = [request.partition, request.method, request.url.absoluteString, selectedHeaders]
            .joined(separator: "\u{1e}")
        return SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func isCacheable(_ response: NetworkResponse, for request: NetworkRequest) -> Bool {
        // Range-aware cache keys and representation merging are deliberately not implemented.
        // Refuse 206 responses so a partial body can never satisfy a later full GET.
        guard request.method == "GET", [200, 203, 204, 300, 301, 404, 410].contains(response.statusCode) else { return false }
        let control = header("Cache-Control", in: response.headers).lowercased()
        guard !control.contains("no-store") else { return false }
        let supportedVaryHeaders = Set(["accept", "accept-language", "accept-encoding"])
        let varyHeaders = Set(
            header("Vary", in: response.headers)
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        guard !varyHeaders.contains("*"), varyHeaders.isSubset(of: supportedVaryHeaders) else { return false }
        let hasCredentials = request.headers.keys.contains { key in
            key.caseInsensitiveCompare("Authorization") == .orderedSame || key.caseInsensitiveCompare("Cookie") == .orderedSame
        }
        if (control.contains("private") || hasCredentials), !request.permitsPrivateCaching { return false }
        return response.body.count <= 64 * 1_024 * 1_024
    }

    private func expiry(for headers: [String: String], now: Date) -> Date {
        let control = header("Cache-Control", in: headers)
        if let match = control.range(of: #"max-age\s*=\s*(\d+)"#, options: .regularExpression) {
            let token = control[match].split(separator: "=").last?.trimmingCharacters(in: .whitespaces) ?? "0"
            return now.addingTimeInterval(TimeInterval(token) ?? 0)
        }
        if let value = headers.first(where: { $0.key.caseInsensitiveCompare("Expires") == .orderedSame })?.value,
           let date = Self.httpDateFormatter.date(from: value) {
            return date
        }
        return now.addingTimeInterval(5 * 60)
    }

    private func header(_ name: String, in headers: [String: String]) -> String {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value ?? ""
    }

    private func evictIfNeeded() throws {
        var total = records.values.reduce(0) { $0 + $1.byteCount }
        for record in records.values.sorted(by: { $0.lastAccessedAt < $1.lastAccessedAt }) where total > maximumBytes {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(record.bodyFile))
            records.removeValue(forKey: record.key)
            total -= record.byteCount
        }
    }

    private func persistIndex() throws {
        let data = try JSONEncoder().encode(records)
        try data.write(to: indexURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: indexURL.path)
    }

    private static let httpDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        return formatter
    }()
}
