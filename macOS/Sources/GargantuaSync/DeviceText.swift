import Foundation

extension DeviceFiles {
    /// Only one window of a large UTF-8 document is held by the native editor.
    /// The original, versioned download remains unchanged until the PC commits.
    public struct TextPage: Sendable {
        static let width = 64 * 1024
        public let index: Int
        public let count: Int
        public let text: String
        let download: Download
        let range: Range<Int>
        let size: Int
    }
}

extension DeviceFiles.Download {
    /// Seek directly to the requested page. Boundaries are calculated identically
    /// for both neighbours, including split UTF-8 scalars and CRLF line endings.
    public func textPage(at index: Int) async throws -> DeviceFiles.TextPage {
        try Task.checkCancellation()
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let width = DeviceFiles.TextPage.width
        guard let size = Int(exactly: try file.seekToEnd()), size > 0, index >= 0 else { throw SyncError.invalidFile }
        let pages = (size - 1) / width + 1
        guard index < pages else { throw SyncError.invalidFile }
        let start = index * width
        let end = start + min(width, size - start)
        let base = max(0, start - 3)
        let length = end - base + (end < size ? 1 : 0)
        try file.seek(toOffset: UInt64(base))
        guard let data = try file.read(upToCount: length), data.count == length else { throw SyncError.invalidFile }

        func boundary(_ position: Int) throws -> Int {
            guard position > 0, position < size else { return position - base }
            var i = position - base
            while data[i] & 0xc0 == 0x80 {
                guard i > 0, position - base - i < 3 else { throw SyncError.invalidFile }
                i -= 1
            }
            if i > 0, data[i] == 10, data[i - 1] == 13 { i -= 1 }
            return i
        }
        let lower = try boundary(start)
        let upper = try boundary(end)
        let bytes = data[lower..<upper]
        guard !bytes.contains(0), !(index == 0 && bytes.starts(with: "%PDF-".utf8)),
              let text = String(data: bytes, encoding: .utf8) else { throw SyncError.invalidFile }
        return .init(index: index, count: pages, text: text, download: self,
                     range: (base + lower)..<(base + upper), size: size)
    }
}
