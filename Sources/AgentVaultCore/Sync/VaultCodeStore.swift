#if os(macOS)
import Foundation

actor VaultCodeStore {
    struct Failure: Error {
        let status: Int
        let message: String
        init(_ status: Int, _ message: String) { self.status = status; self.message = message }
    }

    private let store: RepositoryIndexStore
    private struct FileVersion: Equatable {
        let inode: UInt64
        let bytes: Int
        let modified: Date?
    }
    private var cached: (version: FileVersion, snapshot: RepositorySnapshot)?
    init(databasePath: String) { store = RepositoryIndexStore(directory: RepositoryIndexStore.directory(forDatabasePath: databasePath)) }

    private func sources() throws -> [RepositorySource] {
        if let size = try? store.catalog.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size > CompanionCodeLimits.pageBytes { throw Failure(413, "Repository catalog exceeds the transfer limit.") }
        let sources = try store.loadSources()
        guard sources.count <= CompanionCodeLimits.repositories else { throw Failure(413, "Too many configured repositories.") }
        return sources
    }

    func catalog() throws -> [CompanionRepository] {
        try sources().map { source in
            let name = source.name.hasPrefix("/") ? (source.name as NSString).lastPathComponent : source.name
            guard name.utf8.count <= 512 else { throw Failure(413, "A repository display name is too long.") }
            return CompanionRepository(id: source.id, name: name, kind: source.kind)
        }
    }

    private func indexed(_ id: UUID, generation: String?) throws -> (RepositorySource, RepositorySnapshot) {
        guard let source = try sources().first(where: { $0.id == id }) else { throw Failure(404, "Source is unavailable.") }
        let url = store.snapshot(id)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber, let inode = attrs[.systemFileNumber] as? NSNumber else {
            throw Failure(404, "No completed index is available.")
        }
        let version = FileVersion(inode: inode.uint64Value, bytes: size.intValue, modified: attrs[.modificationDate] as? Date)
        guard version.bytes <= CompanionCodeLimits.indexBytes else { throw Failure(413, "Index exceeds the transfer limit.") }
        let snapshot: RepositorySnapshot
        if let cached, cached.snapshot.sourceID == id, cached.version == version {
            snapshot = cached.snapshot
        } else {
            guard let loaded = try store.loadSnapshot(for: id), loaded.sourceID == id else {
                throw Failure(404, "No completed index is available.")
            }
            guard loaded.entries.count <= CompanionCodeLimits.entries else { throw Failure(413, "Too many indexed entries.") }
            // Validate persisted relative paths before exposing metadata or using it as a read capability.
            guard loaded.entries.allSatisfy({ entry in
                !entry.path.utf8.contains(0) && entry.path.split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." } && !entry.path.isEmpty
            }) else { throw Failure(409, "Refresh this repository index on the Mac.") }
            snapshot = loaded
            cached = (version, loaded)
        }
        if let generation, generation != snapshot.codeGeneration { throw Failure(409, "Index was refreshed.") }
        return (source, snapshot)
    }

    func page(source id: UUID, offset: Int, generation: String?) throws -> CompanionCodePage {
        guard offset >= 0, offset == 0 || generation != nil else { throw Failure(400, "Invalid snapshot cursor.") }
        let (_, index) = try indexed(id, generation: generation)
        guard offset <= index.entries.count else { throw Failure(400, "Invalid snapshot cursor.") }
        // Reserve framing space and conservatively bound JSON string escaping.
        var budget = CompanionCodeLimits.pageBytes - 2048
        var entries: [RepositoryEntry] = []
        for entry in index.entries.dropFirst(offset).prefix(CompanionCodeLimits.page) {
            let cost = 256 + 6 * (entry.path.utf8.count + (entry.objectID?.utf8.count ?? 0) + (entry.issue?.utf8.count ?? 0))
            if cost > budget {
                if entries.isEmpty { throw Failure(413, "Index entry is too large.") }
                break
            }
            entries.append(entry)
            budget -= cost
        }
        return CompanionCodePage(sourceID: id, indexedAt: index.indexedAt, revision: index.revision,
                                 offset: offset, total: index.entries.count, entries: entries)
    }

    func chunk(source id: UUID, generation: String, entry ordinal: Int, offset: Int64,
               version: String?) async throws -> RepositorySourceChunk {
        guard offset >= 0, offset <= Int64.max - Int64(CompanionCodeLimits.chunkBytes) else { throw Failure(400, "Invalid file cursor.") }
        let (source, snapshot) = try indexed(id, generation: generation)
        guard snapshot.entries.indices.contains(ordinal), snapshot.entries[ordinal].kind == .file else {
            throw Failure(404, "Indexed file is unavailable.")
        }
        try Task.checkCancellation()
        let entry = snapshot.entries[ordinal]
        let result: RepositorySourceChunk
        switch source.kind {
        case .local:
            result = try RepositoryIndex.sourceChunkLocal(entry, in: source, offset: offset,
                                                          limit: CompanionCodeLimits.chunkBytes, version: version)
        case .github:
            guard version == nil else { throw Failure(400, "Invalid file cursor.") }
            do { result = try await GitHubRepository.sourceChunk(source, snapshot: snapshot, entry: entry,
                                                                  offset: offset, limit: CompanionCodeLimits.chunkBytes) }
            catch is CancellationError { throw CancellationError() }
            catch { throw Failure(409, "Indexed file is unavailable at the indexed revision.") }
        }
        try Task.checkCancellation()
        let (currentSource, _) = try indexed(id, generation: generation)
        guard currentSource == source else { throw Failure(409, "Source changed. Reload the index.") }
        return result
    }

    func file(source id: UUID, generation: String, entry ordinal: Int) async throws -> CompanionRepositoryFile {
        let (source, snapshot) = try indexed(id, generation: generation)
        guard snapshot.entries.indices.contains(ordinal), snapshot.entries[ordinal].kind == .file else {
            throw Failure(404, "Indexed file is unavailable.")
        }
        let entry = snapshot.entries[ordinal]
        switch source.kind {
        case .local:
            do {
                let preview = try RepositoryIndex.previewLocal(entry, in: source)
                return .init(preview: preview, modifiedAt: entry.modifiedAt, notice: nil)
            } catch {
                return .init(preview: nil, modifiedAt: entry.modifiedAt, notice: "File contents are unavailable or use an unsupported encoding.")
            }
        case .github:
            async let date = try? GitHubRepository.lastEdit(source, snapshot: snapshot, entry: entry)
            let preview = try? await GitHubRepository.preview(source, snapshot: snapshot, entry: entry)
            let modifiedAt = await date
            let notice: String? = preview == nil ? "File contents are unavailable at the indexed commit."
                : (modifiedAt == nil ? "Last commit date unavailable." : nil)
            return .init(preview: preview, modifiedAt: modifiedAt, notice: notice)
        }
    }
}
#endif
