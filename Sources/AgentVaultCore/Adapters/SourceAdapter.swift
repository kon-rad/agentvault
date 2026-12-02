import Foundation
import Compression
import CryptoKit

public struct DiscoveredSource: Sendable {
    public let harness: HarnessKind
    public let path: String
    public let fingerprint: String

    public init(harness: HarnessKind, path: String, fingerprint: String) {
        self.harness = harness
        self.path = path
        self.fingerprint = fingerprint
    }
}

public struct ParsedBatch: Sendable {
    public var sessions: [SessionRecord] = []
    public var events: [EventRecord] = []
    public var usage: [UsageRecord] = []
    public var limitSnapshots: [LimitSnapshotRecord] = []
    public var issues: [IngestIssueRecord] = []
    public var newCursor: String

    public init(newCursor: String) {
        self.newCursor = newCursor
    }
}

public protocol SourceAdapter: Sendable {
    var harness: HarnessKind { get }
    func discover() -> [DiscoveredSource]
    func read(source: DiscoveredSource, fromCursor: String, machineId: String, redactor: Redactor) throws -> ParsedBatch
}

public enum AdapterHelpers {
    public static let maxInlineTextBytes = 65_536

    public static func fileFingerprint(path: String) -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return "missing"
        }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.int64Value ?? 0
        return "\(inode):\(size)"
    }

    public static func parseISO8601Optional(_ value: String?) -> Int64? {
        guard let str = value?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty else {
            return nil
        }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fmt.date(from: str) { return Int64(d.timeIntervalSince1970) }
        fmt.formatOptions = [.withInternetDateTime]
        if let d = fmt.date(from: str) { return Int64(d.timeIntervalSince1970) }
        return nil
    }

    public static func parseISO8601(_ value: String?) -> Int64 {
        parseISO8601Optional(value) ?? Int64(Date().timeIntervalSince1970)
    }

    public static func splitTextAndBody(_ text: String) -> (inline: String, compressed: Data?) {
        if text.utf8.count <= maxInlineTextBytes {
            return (text, nil)
        }
        let prefix = String(text.prefix(16_384))
        let data = Data(text.utf8)
        let compressed = (try? (data as NSData).compressed(using: .zlib)) as Data?
        return (prefix, compressed)
    }

    public static func decompressBody(_ data: Data) -> String? {
        guard let decompressed = (try? (data as NSData).decompressed(using: .zlib)) as Data? else {
            return nil
        }
        return String(data: decompressed, encoding: .utf8)
    }

    public static func stableHash(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public static func readLinesIncremental(path: String, fromOffset: Int64) -> (lines: [(offset: Int64, line: String)], newOffset: Int64)? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        let fileSize = (try? handle.seekToEnd()) ?? 0
        let startOffset: UInt64 = (UInt64(max(0, fromOffset)) <= fileSize) ? UInt64(max(0, fromOffset)) : 0
        if startOffset == fileSize {
            return ([], Int64(fileSize))
        }

        try? handle.seek(toOffset: startOffset)
        let data = handle.readDataToEndOfFile()
        guard !data.isEmpty else { return ([], Int64(startOffset)) }

        // Only advance past the last newline
        guard let lastNewlineIdx = data.lastIndex(of: 0x0A) else {
            return ([], Int64(startOffset))
        }

        let completeSlice = data[data.startIndex...lastNewlineIdx]
        let newOffset = Int64(startOffset) + Int64(completeSlice.count)
        guard let str = String(data: completeSlice, encoding: .utf8) else {
            return ([], newOffset)
        }

        var results: [(Int64, String)] = []
        var currentOffset = Int64(startOffset)
        for rawLine in str.split(separator: "\n", omittingEmptySubsequences: false) {
            let lineStr = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            if !lineStr.isEmpty {
                results.append((currentOffset, lineStr))
            }
            currentOffset += Int64(rawLine.utf8.count) + 1
        }
        return (results, newOffset)
    }
}
