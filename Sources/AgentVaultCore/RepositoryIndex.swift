import Foundation
#if os(macOS)
import Darwin
#endif

/// Sources and snapshots contain file references and metadata. Only an inspector request returns contents.
public struct RepositorySource: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case local, github }
    public let id: UUID
    public var name: String
    public var kind: Kind
    public var location: String

    public init(id: UUID = UUID(), name: String, kind: Kind, location: String) {
        self.id = id
        self.name = name
        self.kind = kind
        self.location = location
    }
}

public struct RepositoryEntry: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case folder, file, symlink, special }
    public var id: String { path }
    public let path: String
    public let kind: Kind
    public let byteCount: Int64?
    public let lineCount: Int?
    public let modifiedAt: Date?
    public let objectID: String?
    public let issue: String?
    public var name: String { String(path.split(separator: "/").last ?? "") }
    public var parentPath: String { path.lastIndex(of: "/").map { String(path[..<$0]) } ?? "" }

    public init(path: String, kind: Kind, byteCount: Int64? = nil, lineCount: Int? = nil,
                modifiedAt: Date? = nil, objectID: String? = nil, issue: String? = nil) {
        self.path = path
        self.kind = kind
        self.byteCount = byteCount
        self.lineCount = lineCount
        self.modifiedAt = modifiedAt
        self.objectID = objectID
        self.issue = issue
    }
}

public struct RepositorySnapshot: Codable, Equatable, Sendable {
    public let sourceID: UUID
    public let revision: String?
    public let indexedAt: Date
    public let entries: [RepositoryEntry]

    public init(sourceID: UUID, revision: String? = nil, indexedAt: Date = Date(), entries: [RepositoryEntry]) {
        self.sourceID = sourceID
        self.revision = revision
        self.indexedAt = indexedAt
        self.entries = entries
    }
}

public enum RepositoryRevisionDisplay {
    public static func label(kind: RepositorySource.Kind, revision: String?) -> String {
        guard kind == .github else { return "Local source · no GitHub commit" }
        guard let revision, !revision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "GitHub commit unavailable"
        }
        return "GitHub commit " + String(revision.prefix(10))
    }
}

public struct RepositoryPreview: Codable, Equatable, Sendable {
    public let text: String
    public let truncated: Bool

    public init(text: String, truncated: Bool) {
        self.text = text
        self.truncated = truncated
    }
}

public enum RepositoryIndexError: LocalizedError {
    case unavailable(String)
    public var errorDescription: String? {
        switch self { case .unavailable(let message): return message }
    }
}

#if os(macOS)
public enum RepositoryIndex {
    public static let previewByteLimit = 256 * 1024
    public static let countByteLimit = 8 * 1024 * 1024

    public static func text(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            guard data.count.isMultiple(of: 2) else { return nil }
            return String(data: data, encoding: .utf16)
        }
        guard !data.contains(0) else { return nil }
        let bytes = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
        return String(data: bytes, encoding: .utf8)
    }

    public static func lines(in text: String) -> Int {
        var count = 0
        var previous: UInt8?
        for byte in text.utf8 {
            if byte == 13 || (byte == 10 && previous != 13) { count += 1 }
            previous = byte
        }
        if let previous, previous != 13 && previous != 10 { count += 1 }
        return count
    }

    /// A byte ceiling can split the last Unicode scalar or UTF-16 surrogate pair in a preview.
    public static func previewText(_ data: Data, truncated: Bool) -> String? {
        if let value = text(data) { return value }
        guard truncated else { return nil }
        for trim in 1...3 where trim < data.count {
            if let value = text(data.dropLast(trim)) { return value }
        }
        return nil
    }

    public static func scanLocal(_ source: RepositorySource) throws -> RepositorySnapshot {
        let root = try rootDirectory(source)
        defer { close(root) }
        var entries: [RepositoryEntry] = []
        try enumerate(root, prefix: "", into: &entries)
        entries.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        return RepositorySnapshot(sourceID: source.id, entries: entries)
    }

    // Use directory-relative file descriptors throughout. A folder replaced by a symlink
    // while it is being indexed or between indexing and a click cannot redirect a read.
    private static func enumerate(_ directory: Int32, prefix: String, into entries: inout [RepositoryEntry]) throws {
        let copy = dup(directory)
        guard copy >= 0 else { throw osError() }
        guard let listing = fdopendir(copy) else {
            let error = osError()
            close(copy)
            throw error
        }
        defer { closedir(listing) }
        let parentName = String(prefix.split(separator: "/").last ?? "")
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let cursor = readdir(listing) else {
                if errno != 0 { throw osError() }
                break
            }
            let name = withUnsafeBytes(of: &cursor.pointee.d_name) {
                String(decoding: $0.prefix(Int(cursor.pointee.d_namlen)), as: UTF8.self)
            }
            guard name != ".", name != ".." else { continue }
            let path = prefix.isEmpty ? name : prefix + "/" + name
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                entries.append(RepositoryEntry(path: path, kind: .special, issue: osError().localizedDescription))
                continue
            }
            let type = info.st_mode & S_IFMT
            let kind: RepositoryEntry.Kind
            switch type {
            case S_IFDIR: kind = .folder
            case S_IFREG: kind = .file
            case S_IFLNK: kind = .symlink
            default: kind = .special
            }
            guard !RepositorySourceFilter.excludes(name: name, parent: parentName, kind: kind) else { continue }
            let date = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
            switch kind {
            case .folder:
                var issue: String?
                if name == ".git" {
                    issue = "Git administrative directory"
                } else {
                    let child = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    if child >= 0 {
                        defer { close(child) }
                        if RepositorySourceFilter.generatedDirectory(child, name: name) { continue }
                        do { try enumerate(child, prefix: path, into: &entries) }
                        catch is CancellationError { throw CancellationError() }
                        catch { issue = error.localizedDescription }
                    } else { issue = osError().localizedDescription }
                }
                entries.append(RepositoryEntry(path: path, kind: .folder, modifiedAt: date, issue: issue))
            case .file:
                var count: Int?
                var issue: String?
                if info.st_size > countByteLimit {
                    issue = "Line count unavailable above 8 MiB"
                } else {
                    do {
                        let (data, truncated) = try readRegular(directory: directory, name: name, limit: countByteLimit, expected: info)
                        if !truncated, let decoded = text(data) { count = lines(in: decoded) }
                        else { issue = truncated ? "File grew during indexing" : "Binary or unsupported text encoding" }
                    } catch is CancellationError { throw CancellationError() }
                    catch { issue = error.localizedDescription }
                }
                entries.append(RepositoryEntry(path: path, kind: .file, byteCount: info.st_size,
                                               lineCount: count, modifiedAt: date, issue: issue))
            default:
                entries.append(RepositoryEntry(path: path, kind: kind,
                                               byteCount: info.st_size, modifiedAt: date))
            }
        }
    }

    public static func previewLocal(_ entry: RepositoryEntry, in source: RepositorySource) throws -> RepositoryPreview {
        let parts = entry.path.components(separatedBy: "/")
        guard entry.kind == .file, let leaf = parts.last,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }) else {
            throw RepositoryIndexError.unavailable("This entry has no file preview.")
        }
        var directory = try rootDirectory(source)
        defer { close(directory) }
        for part in parts.dropLast() {
            let next = openat(directory, part, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_DIRECTORY)
            guard next >= 0 else { throw osError() }
            close(directory)
            directory = next
        }
        let (data, truncated) = try readRegular(directory: directory, name: leaf, limit: previewByteLimit)
        guard let decoded = previewText(data, truncated: truncated) else {
            throw RepositoryIndexError.unavailable("Binary or unsupported text encoding.")
        }
        return RepositoryPreview(text: decoded, truncated: truncated)
    }

    private static func rootDirectory(_ source: RepositorySource) throws -> Int32 {
        guard source.kind == .local, source.location.hasPrefix("/"), !source.location.utf8.contains(0) else {
            throw RepositoryIndexError.unavailable("Choose a local folder to index.")
        }
        let fd = open(source.location, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw osError() }
        return fd
    }

    private static func readRegular(directory: Int32, name: String, limit: Int, expected: stat? = nil) throws -> (Data, Bool) {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw osError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw osError() }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw RepositoryIndexError.unavailable("The selected entry is no longer a regular file.")
        }
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: min(limit + 1, 65536))
        while result.count <= limit {
            try Task.checkCancellation()
            let size = min(chunk.count, limit + 1 - result.count)
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, size) }
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                throw osError()
            }
            result.append(contentsOf: chunk.prefix(n))
        }
        if let expected {
            var after = stat()
            guard fstat(fd, &after) == 0 else { throw osError() }
            guard expected.st_dev == after.st_dev, expected.st_ino == after.st_ino,
                  expected.st_size == after.st_size,
                  expected.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                  expected.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else {
                throw RepositoryIndexError.unavailable("File changed during indexing. Refresh to count it again.")
            }
        }
        let truncated = result.count > limit
        if truncated { result.removeLast() }
        return (result, truncated)
    }

    private static func osError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

public struct RepositoryIndexStore: Sendable {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }

    public static func directory(forDatabasePath path: String) -> URL {
        URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("Repositories", isDirectory: true)
    }

    var catalog: URL { directory.appendingPathComponent("repositories-v1.json") }
    func snapshot(_ id: UUID) -> URL {
        directory.appendingPathComponent("index-v1-" + id.uuidString + ".json")
    }

    public func loadSources() throws -> [RepositorySource] { try load([RepositorySource].self, catalog) ?? [] }
    public func saveSources(_ sources: [RepositorySource]) throws { try save(sources, catalog) }
    public func loadSnapshot(for id: UUID) throws -> RepositorySnapshot? {
        guard let cached = try load(RepositorySnapshot.self, snapshot(id)) else { return nil }
        let visible = RepositorySourceFilter.includedEntries(cached.entries)
        guard visible.count != cached.entries.count else { return cached }
        return RepositorySnapshot(sourceID: cached.sourceID, revision: cached.revision,
                                  indexedAt: cached.indexedAt, entries: visible)
    }
    public func saveSnapshot(_ index: RepositorySnapshot) throws { try save(index, snapshot(index.sourceID)) }
    public func removeSnapshot(for id: UUID) throws {
        do { try FileManager.default.removeItem(at: snapshot(id)) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    private func load<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T? {
        do { return try JSONDecoder().decode(type, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func save<T: Encodable>(_ value: T, _ url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }
}
#endif
