#if os(macOS)
import Foundation

/// Reads public GitHub sources. Only the resulting directory index outlives a scan.
public enum GitHubRepository {
    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private static let blobLimit = RepositoryIndex.countByteLimit
    private static let previewLimit = RepositoryIndex.previewByteLimit

    public static func source(url: String) throws -> RepositorySource {
        let input = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URLComponents(string: input), parsed.scheme?.lowercased() == "https",
              parsed.host?.lowercased() == "github.com", parsed.port == nil,
              parsed.user == nil, parsed.password == nil, parsed.query == nil, parsed.fragment == nil
        else { throw Failure("Enter a public repository URL such as https://github.com/owner/project.") }
        var path = parsed.percentEncodedPath
        if path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let valid = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard parts.count == 3, parts[0].isEmpty, parts[1...].allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(valid.contains)
        }) else { throw Failure("Enter the GitHub repository root URL.") }
        return RepositorySource(name: "\(parts[1])/\(parts[2])", kind: .github, location: "https://github.com\(path)")
    }

    public static func index(_ source: RepositorySource) async throws -> RepositorySnapshot {
        let canonical = try Self.source(url: source.location)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("AgentVault-GitHub-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        _ = try await git(["clone", "--bare", "--depth=1", "--no-tags", "--single-branch",
                           "--filter=blob:limit=\(blobLimit)", "--", canonical.location + ".git", "objects.git"],
                          in: scratch)
        let head = try await git(["-C", "objects.git", "rev-parse", "--verify", "HEAD"], in: scratch)
        let revision = String(decoding: head, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard validSHA(revision) else { throw Failure("GitHub returned no indexed revision.") }
        return try await snapshot(sourceID: source.id, revision: revision,
                                  gitFolder: scratch.appendingPathComponent("objects.git"), scratch: scratch)
    }

    static func snapshot(sourceID: UUID, revision: String, gitFolder: URL, scratch: URL) async throws -> RepositorySnapshot {
        let directory = ["-C", gitFolder.path]
        let tree = try await git(directory + ["ls-tree", "-rtz", revision], in: scratch)
        // Enumerate local objects only. A large omitted blob must never trigger a lazy fetch.
        let objects = try await git(directory + ["cat-file", "--batch-all-objects",
                                                  "--batch-check=%(objectname) %(objecttype) %(objectsize)"], in: scratch)
        var sizes = [String: Int]()
        for line in String(decoding: objects, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: " ")
            if fields.count == 3, fields[1] == "blob", let size = Int(fields[2]) { sizes[String(fields[0])] = size }
        }
        var entries = [RepositoryEntry]()
        for record in tree.split(separator: 0) {
            guard let separator = record.firstIndex(of: 9),
                  let path = String(data: Data(record.suffix(from: separator + 1)), encoding: .utf8)
            else { throw Failure("This repository contains a filename that cannot be displayed as UTF-8.") }
            let fields = String(decoding: record.prefix(upTo: separator), as: UTF8.self).split(separator: " ")
            guard fields.count == 3 else { throw Failure("Git returned an incomplete tree entry.") }
            let oid = String(fields[2])
            let kind: RepositoryEntry.Kind
            var issue: String?
            switch fields[0] {
            case "040000": kind = .folder
            case "120000": kind = .symlink; issue = "Symbolic link"
            case "160000": kind = .special; issue = "Submodule at \(oid.prefix(12))"
            default:
                kind = .file
                if sizes[oid].map({ $0 > blobLimit }) ?? true {
                    issue = "Exceeds the 8 MiB indexing limit"
                }
            }
            entries.append(RepositoryEntry(path: path, kind: kind, byteCount: sizes[oid].map(Int64.init),
                                           objectID: oid, issue: issue))
        }

        entries = RepositorySourceFilter.includedEntries(entries)
        let wanted = Set(entries.compactMap { $0.kind == .file && $0.issue == nil ? $0.objectID : nil })
        var counts = [String: Int]()
        var ids = [String]()
        var batchSize = 0
        func flush(_ ids: [String]) async throws -> [String: Int] {
            let data = try await git(directory + ["cat-file", "--batch"], in: scratch,
                                     input: Data((ids.joined(separator: "\n") + "\n").utf8))
            var lines = [String: Int]()
            var offset = data.startIndex
            for oid in ids {
                guard let headerEnd = data[offset...].firstIndex(of: 10), let size = sizes[oid],
                      String(decoding: data[offset..<headerEnd], as: UTF8.self) == "\(oid) blob \(size)",
                      headerEnd + 1 + size < data.endIndex, data[headerEnd + 1 + size] == 10
                else { throw Failure("Git returned an incomplete file during indexing.") }
                if let text = RepositoryIndex.text(data.subdata(in: (headerEnd + 1)..<(headerEnd + 1 + size))) {
                    lines[oid] = RepositoryIndex.lines(in: text)
                }
                offset = headerEnd + 2 + size
            }
            return lines
        }
        for oid in wanted {
            let size = sizes[oid] ?? 0
            if !ids.isEmpty, batchSize + size > 12 * 1024 * 1024 || ids.count >= 2048 {
                counts.merge(try await flush(ids)) { _, value in value }
                ids.removeAll(keepingCapacity: true)
                batchSize = 0
            }
            ids.append(oid)
            batchSize += size
        }
        if !ids.isEmpty { counts.merge(try await flush(ids)) { _, value in value } }
        let measured = entries.map { entry in
            guard entry.kind == .file, entry.issue == nil, let oid = entry.objectID else { return entry }
            return RepositoryEntry(path: entry.path, kind: .file, byteCount: entry.byteCount,
                                   lineCount: counts[oid], objectID: oid,
                                   issue: counts[oid] == nil ? "Binary or unsupported text encoding" : nil)
        }
        return RepositorySnapshot(sourceID: sourceID, revision: revision, entries: measured)
    }

    private static func validSHA(_ value: String) -> Bool {
        value.utf8.count == 40 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func requestContext(_ source: RepositorySource, snapshot: RepositorySnapshot,
                                       entry: RepositoryEntry) throws -> (String, String) {
        guard source.kind == .github, snapshot.sourceID == source.id, let revision = snapshot.revision,
              validSHA(revision), entry.kind == .file, !entry.path.isEmpty
        else { throw Failure("Select an indexed GitHub file.") }
        return (try Self.source(url: source.location).name, revision)
    }

    static func previewURL(_ source: RepositorySource, snapshot: RepositorySnapshot, entry: RepositoryEntry) throws -> URL {
        let (slug, revision) = try requestContext(source, snapshot: snapshot, entry: entry)
        // Only RFC 3986 unreserved bytes are literal in each path component.
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")
        let path = entry.path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw Failure("Invalid file path.") }
        let encoded = path.map { String($0).addingPercentEncoding(withAllowedCharacters: allowed)! }.joined(separator: "/")
        guard let url = URL(string: "https://raw.githubusercontent.com/\(slug)/\(revision)/\(encoded)") else {
            throw Failure("Invalid file path.")
        }
        return url
    }

    private static let session = URLSession(configuration: .ephemeral)

    public static func preview(_ source: RepositorySource, snapshot: RepositorySnapshot,
                               entry: RepositoryEntry) async throws -> RepositoryPreview {
        return try await fetchPreview(source, snapshot: snapshot, entry: entry, using: session)
    }

    static func fetchPreview(_ source: RepositorySource, snapshot: RepositorySnapshot,
                             entry: RepositoryEntry, using session: URLSession) async throws -> RepositoryPreview {
        let url = try previewURL(source, snapshot: snapshot, entry: entry)
        if entry.byteCount == 0 { return RepositoryPreview(text: "", truncated: false) }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("bytes=0-\(previewLimit)", forHTTPHeaderField: "Range")
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw Failure("GitHub could not load this file at the indexed revision.")
        }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > previewLimit { break }
        }
        let truncated = data.count > previewLimit
        if truncated { data.removeLast() }
        if let text = RepositoryIndex.previewText(data, truncated: truncated) {
            return RepositoryPreview(text: text, truncated: truncated)
        }
        throw Failure("Binary or unsupported text encoding.")
    }

    static func sourceChunk(_ source: RepositorySource, snapshot: RepositorySnapshot, entry: RepositoryEntry,
                            offset: Int64, limit: Int, using session: URLSession = session) async throws -> RepositorySourceChunk {
        let url = try previewURL(source, snapshot: snapshot, entry: entry)
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("bytes=\(offset)-\(offset + Int64(limit) - 1)", forHTTPHeaderField: "Range")
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw Failure("Invalid GitHub response.") }
        if http.statusCode == 416, http.value(forHTTPHeaderField: "Content-Range") == "bytes */\(offset)" {
            return .init(offset: offset, nextOffset: offset, eof: true, data: Data(), version: nil)
        }
        guard http.statusCode == 206, let range = http.value(forHTTPHeaderField: "Content-Range") else {
            throw Failure("GitHub did not honor the requested range.")
        }
        let fields = range.replacingOccurrences(of: "bytes ", with: "").split(whereSeparator: { $0 == "-" || $0 == "/" })
        guard fields.count == 3, let start = Int64(fields[0]), let end = Int64(fields[1]),
              let total = Int64(fields[2]), start == offset, end >= start, end < total,
              end - start < Int64(limit) else { throw Failure("Invalid GitHub range.") }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < limit else { throw Failure("Invalid GitHub range length.") }
            data.append(byte)
        }
        guard Int64(data.count) == end - start + 1 else { throw Failure("Incomplete GitHub range.") }
        return .init(offset: offset, nextOffset: end + 1, eof: end + 1 == total, data: data, version: nil)
    }

    public static func lastEdit(_ source: RepositorySource, snapshot: RepositorySnapshot,
                                entry: RepositoryEntry) async throws -> Date? {
        try await fetchLastEdit(source, snapshot: snapshot, entry: entry, using: session)
    }

    static func fetchLastEdit(_ source: RepositorySource, snapshot: RepositorySnapshot,
                              entry: RepositoryEntry, using session: URLSession) async throws -> Date? {
        let (slug, revision) = try requestContext(source, snapshot: snapshot, entry: entry)
        var endpoint = URLComponents(string: "https://api.github.com/repos/\(slug)/commits")!
        endpoint.queryItems = [URLQueryItem(name: "sha", value: revision), URLQueryItem(name: "path", value: entry.path),
                               URLQueryItem(name: "per_page", value: "1")]
        // A literal plus in Git filenames must survive form-style query decoding.
        endpoint.percentEncodedQuery = endpoint.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        let (data, response) = try await session.data(from: endpoint.url!)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            if let http = response as? HTTPURLResponse, http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
                throw Failure("GitHub’s public API rate limit was reached. Try the commit date again later.")
            }
            throw Failure("GitHub commit date unavailable.")
        }
        struct Item: Decodable {
            struct Commit: Decodable {
                struct Committer: Decodable { let date: Date? }
                let committer: Committer?
            }
            let commit: Commit
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([Item].self, from: data).first?.commit.committer?.date
    }

    /// Files avoid pipe backpressure for trees or batches larger than a pipe buffer.
    private static func git(_ arguments: [String], in scratch: URL, input: Data? = nil) async throws -> Data {
        try Task.checkCancellation()
        let output = scratch.appendingPathComponent(UUID().uuidString)
        let inputURL = scratch.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: output)
            try? FileManager.default.removeItem(at: inputURL)
        }
        try Data().write(to: output)
        let stdout = try FileHandle(forWritingTo: output)
        defer { try? stdout.close() }
        if let input { try input.write(to: inputURL) }
        let stdin = try input.map { _ in try FileHandle(forReadingFrom: inputURL) }
        defer { try? stdin?.close() }
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-c", "protocol.allow=never", "-c", "protocol.https.allow=always",
                         "-c", "http.followRedirects=false", "-c", "http.lowSpeedLimit=256",
                         "-c", "http.lowSpeedTime=30"] + arguments
        git.currentDirectoryURL = scratch
        git.environment = ["PATH": "/usr/bin:/bin", "HOME": scratch.path, "LC_ALL": "C",
                           "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                           "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1"]
        git.standardInput = stdin ?? FileHandle.nullDevice
        git.standardOutput = stdout
        git.standardError = FileHandle.nullDevice
        try git.run()
        do {
            let started = ContinuousClock.now
            var lastBudgetCheck = started
            while git.isRunning {
                try await Task.sleep(for: .milliseconds(25))
                let now = ContinuousClock.now
                if now - lastBudgetCheck >= .seconds(1) {
                    lastBudgetCheck = now
                    if now - started > .seconds(300) { throw Failure("GitHub indexing timed out.") }
                    try checkFileBudget(output, limit: 96 * 1024 * 1024)
                    if arguments.first == "clone" {
                        let packs = scratch.appendingPathComponent("objects.git/objects/pack")
                        if let files = try? FileManager.default.contentsOfDirectory(at: packs,
                                                                                includingPropertiesForKeys: [.fileSizeKey]) {
                            var total = 0
                            for file in files { total += (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
                            if total > 512 * 1024 * 1024 { throw Failure("This repository exceeds the 512 MiB Git transfer budget.") }
                        }
                    }
                }
            }
        } catch {
            if git.isRunning { git.terminate() }
            git.waitUntilExit()
            throw error
        }
        guard git.terminationStatus == 0 else {
            throw Failure("Git could not read the repository. Check the public URL and network connection.")
        }
        try checkFileBudget(output, limit: 96 * 1024 * 1024)
        return try Data(contentsOf: output)
    }

    private static func checkFileBudget(_ file: URL, limit: Int) throws {
        if let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > limit {
            throw Failure("This repository exceeds the index metadata budget.")
        }
    }
}
#endif
