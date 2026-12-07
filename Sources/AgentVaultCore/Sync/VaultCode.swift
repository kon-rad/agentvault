import CryptoKit
import Foundation

/// The catalog deliberately excludes filesystem locations and repository URLs.
public struct CompanionRepository: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let kind: RepositorySource.Kind

    public init(id: UUID, name: String, kind: RepositorySource.Kind) {
        self.id = id
        self.name = name
        self.kind = kind
    }
}

public struct CompanionRepositoryFile: Codable, Sendable {
    public let preview: RepositoryPreview?
    public let modifiedAt: Date?
    public let notice: String?
}

struct CompanionCodePage: Codable {
    let sourceID: UUID
    let indexedAt: Date
    let revision: String?
    let offset: Int
    let total: Int
    let entries: [RepositoryEntry]
}

enum CompanionCodeLimits {
    static let chunkBytes = 64 * 1024
    static let repositories = 1_024
    static let entries = 100_000
    static let page = 512
    static let pageBytes = 1_048_576
    static let indexBytes = 64 * 1_048_576
}

// Bind each cursor and selection to the exact commit and scan time. JSON Date encoding
// round-trips its time interval; local working-folder snapshots have no Git revision.
private func generationToken(indexedAt: Date, revision: String?) -> String {
    let stamp = String(indexedAt.timeIntervalSinceReferenceDate.bitPattern, radix: 16)
    let bytes = Data((stamp + ":" + (revision ?? "")).utf8)
    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

extension RepositorySnapshot {
    var codeGeneration: String { generationToken(indexedAt: indexedAt, revision: revision) }
}

extension VaultRemoteClient {
    public func codeRepositories() async throws -> [CompanionRepository] {
        let data: Data
        do {
            (data, _) = try await performRequest(method: "GET", pathAndQuery: "/v1/code/repositories", responseLimit: CompanionCodeLimits.pageBytes)
        } catch ClientError.serverError(404, _) {
            throw RepositoryIndexError.unavailable("Update AgentVault on the paired Mac to share Code repositories.")
        }
        let sources = try JSONDecoder().decode([CompanionRepository].self, from: data)
        guard sources.count <= CompanionCodeLimits.repositories else { throw invalidCodeResponse }
        return sources
    }

    public func codeSnapshot(for id: UUID) async throws -> RepositorySnapshot {
        var entries: [RepositoryEntry] = []
        var first: CompanionCodePage?
        var sourceBytes = 0
        repeat {
            try Task.checkCancellation()
            var query = "/v1/code/snapshot?source=\(id.uuidString)&offset=\(entries.count)"
            if let first { query += "&generation=" + generationToken(indexedAt: first.indexedAt, revision: first.revision) }
            let data = try await codeRequest(query)
            sourceBytes += data.count
            guard data.count <= CompanionCodeLimits.pageBytes, sourceBytes <= CompanionCodeLimits.indexBytes else {
                throw RepositoryIndexError.unavailable("This index exceeds the headset transfer limit.")
            }
            let page = try JSONDecoder().decode(CompanionCodePage.self, from: data)
            guard page.sourceID == id, (0...CompanionCodeLimits.entries).contains(page.total),
                  page.offset == entries.count, page.entries.count <= CompanionCodeLimits.page,
                  entries.count + page.entries.count <= page.total,
                  !page.entries.isEmpty || entries.count == page.total else { throw invalidCodeResponse }
            if let first {
                guard first.indexedAt == page.indexedAt, first.revision == page.revision,
                      first.total == page.total else { throw invalidCodeResponse }
            } else { first = page }
            entries.append(contentsOf: page.entries)
            if entries.count == page.total {
                return RepositorySnapshot(sourceID: id, revision: page.revision, indexedAt: page.indexedAt, entries: entries)
            }
        } while true
    }

    public func codeFile(in snapshot: RepositorySnapshot, path: String) async throws -> CompanionRepositoryFile {
        guard let index = snapshot.entries.firstIndex(where: { $0.kind == .file && $0.path.utf8.elementsEqual(path.utf8) }) else {
            throw RepositoryIndexError.unavailable("Select an indexed file.")
        }
        // No client-supplied path reaches the server filesystem.
        let data = try await codeRequest("/v1/code/file?source=\(snapshot.sourceID.uuidString)&generation=\(snapshot.codeGeneration)&entry=\(index)",
                                         limit: 2 * CompanionCodeLimits.pageBytes)
        return try JSONDecoder().decode(CompanionRepositoryFile.self, from: data)
    }

    /// Read one bounded byte range. Pass the returned nextOffset and version to the next call.
    public func codeSourceChunk(in snapshot: RepositorySnapshot, path: String, offset: Int64 = 0,
                                version: String? = nil) async throws -> RepositorySourceChunk {
        guard offset >= 0, let index = snapshot.entries.firstIndex(where: {
            $0.kind == .file && $0.path.utf8.elementsEqual(path.utf8)
        }) else { throw RepositoryIndexError.unavailable("Select an indexed file.") }
        var query = "/v1/code/chunk?source=\(snapshot.sourceID.uuidString)&generation=\(snapshot.codeGeneration)&entry=\(index)&offset=\(offset)"
        if let version {
            guard let encoded = version.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { throw invalidCodeResponse }
            query += "&version=" + encoded
        }
        try Task.checkCancellation()
        let data = try await codeRequest(query)
        let chunk = try JSONDecoder().decode(RepositorySourceChunk.self, from: data)
        guard chunk.offset == offset, chunk.data.count <= CompanionCodeLimits.chunkBytes,
              chunk.nextOffset == offset + Int64(chunk.data.count),
              chunk.eof || !chunk.data.isEmpty else { throw invalidCodeResponse }
        try Task.checkCancellation()
        return chunk
    }

    private var invalidCodeResponse: RepositoryIndexError {
        .unavailable("The Mac returned an invalid Code index. Reload the repository.")
    }

    private func codeRequest(_ path: String, limit: Int = CompanionCodeLimits.pageBytes) async throws -> Data {
        do { return try await performRequest(method: "GET", pathAndQuery: path, responseLimit: limit).0 }
        catch ClientError.serverError(404, _) {
            throw RepositoryIndexError.unavailable("This source or index is unavailable. Open Code on the Mac and check its index.")
        } catch ClientError.serverError(409, _) {
            throw RepositoryIndexError.unavailable("The repository changed on the Mac. Reload it before continuing.")
        } catch ClientError.serverError(413, _) {
            throw RepositoryIndexError.unavailable("This repository exceeds the headset index limit. Index a smaller folder on the Mac.")
        }
    }
}
