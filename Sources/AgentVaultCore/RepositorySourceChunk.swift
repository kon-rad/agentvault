import Foundation

/// A bounded range of the original file bytes. Concatenate data in cursor order before
/// decoding, so UTF-8 scalars and UTF-16 code units can span arbitrary chunk boundaries.
public struct RepositorySourceChunk: Codable, Sendable {
    public let offset: Int64
    public let nextOffset: Int64
    public let eof: Bool
    public let data: Data
    public let version: String?
}

/// Decode the concatenated original bytes using the same supported encodings as previews.
public func decodeRepositorySource(_ data: Data) -> String? {
    if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
        guard data.count.isMultiple(of: 2) else { return nil }
        return String(data: data, encoding: .utf16)
    }
    guard !data.contains(0) else { return nil }
    return String(data: data.starts(with: [0xEF, 0xBB, 0xBF]) ? Data(data.dropFirst(3)) : data, encoding: .utf8)
}

#if os(macOS)
import Darwin

extension RepositoryIndex {
    static func sourceChunkLocal(_ entry: RepositoryEntry, in source: RepositorySource,
                                 offset: Int64, limit: Int, version: String?) throws -> RepositorySourceChunk {
        let parts = entry.path.components(separatedBy: "/")
        guard source.kind == .local, source.location.hasPrefix("/"), !source.location.utf8.contains(0),
              entry.kind == .file, let leaf = parts.last,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }) else {
            throw VaultCodeStore.Failure(409, "Invalid indexed file.")
        }
        var directory = open(source.location, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw VaultCodeStore.Failure(409, "Indexed file is unavailable.") }
        defer { close(directory) }
        for part in parts.dropLast() {
            let next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw VaultCodeStore.Failure(409, "Indexed file is unavailable.") }
            close(directory); directory = next
        }
        let fd = openat(directory, leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw VaultCodeStore.Failure(409, "Indexed file is unavailable.") }
        defer { close(fd) }
        func identity(_ info: stat) -> String {
            "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
        }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG else {
            throw VaultCodeStore.Failure(409, "Indexed file is unavailable.")
        }
        let token = identity(before)
        let modified = Date(timeIntervalSince1970: Double(before.st_mtimespec.tv_sec) + Double(before.st_mtimespec.tv_nsec) / 1e9)
        guard entry.byteCount == before.st_size, entry.modifiedAt == modified,
              (offset == 0 && version == nil) || version == token else {
            throw VaultCodeStore.Failure(409, "Indexed file changed. Refresh the index.")
        }
        guard offset <= before.st_size else { throw VaultCodeStore.Failure(400, "Invalid file cursor.") }
        try Task.checkCancellation()
        var buffer = [UInt8](repeating: 0, count: min(limit, Int(before.st_size - offset)))
        var count = 0
        let bufferSize = buffer.count
        while count < bufferSize {
            try Task.checkCancellation()
            let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress!.advanced(by: count), bufferSize - count, offset + Int64(count)) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw VaultCodeStore.Failure(409, "Indexed file changed. Refresh the index.") }
            count += n
        }
        var after = stat()
        guard fstat(fd, &after) == 0, identity(after) == token else {
            throw VaultCodeStore.Failure(409, "Indexed file changed. Refresh the index.")
        }
        try Task.checkCancellation()
        let next = offset + Int64(count)
        return .init(offset: offset, nextOffset: next, eof: next == before.st_size, data: Data(buffer), version: token)
    }

    /// Loads one selected indexed file, preserving the source identity across chunks.
    public static func completeSource(_ entry: RepositoryEntry, in source: RepositorySource,
                                      snapshot: RepositorySnapshot) async throws -> String {
        guard source.id == snapshot.sourceID, snapshot.entries.contains(entry), entry.kind == .file else {
            throw RepositoryIndexError.unavailable("Select an indexed file.")
        }
        var offset: Int64 = 0
        var version: String?
        var data = Data()
        repeat {
            try Task.checkCancellation()
            let part: RepositorySourceChunk
            switch source.kind {
            case .local:
                part = try sourceChunkLocal(entry, in: source, offset: offset, limit: 64 * 1024, version: version)
            case .github:
                part = try await GitHubRepository.sourceChunk(source, snapshot: snapshot, entry: entry, offset: offset, limit: 64 * 1024)
            }
            data.append(part.data)
            offset = part.nextOffset
            version = part.version
            if part.eof { break }
        } while true
        guard let text = decodeRepositorySource(data) else {
            throw RepositoryIndexError.unavailable("Binary or unsupported text encoding.")
        }
        return text
    }
}
#endif
