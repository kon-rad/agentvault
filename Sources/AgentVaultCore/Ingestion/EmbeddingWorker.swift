import Foundation
import GRDB

public struct EmbeddingPassResult: Sendable {
    public internal(set) var embedded = 0
    public internal(set) var skippedJunk = 0
    public internal(set) var examined = 0
    public internal(set) var pages = 0
    public internal(set) var offline = false
    var lastEventID: Int64?
}

struct EmbeddingWorker {
    let db: VaultDatabase
    let provider: any EmbeddingProvider

    private struct Work: Sendable {
        let id: Int64
        let event: EventRecord
        let session: SessionRecord
        let missing: [EmbeddingChunk]
        let junk: Bool
    }

    private func candidates(model: String, after id: Int64?) async throws -> [Work] {
        if id == Int64.max { return [] }
        let firstID = id.map { $0 + 1 } ?? Int64.min
        return try await db.dbPool.read { db in
            let events = try EventRecord.fetchAll(db, sql: """
                SELECT e.* FROM events e
                WHERE e.id >= ? AND e.kind IN ('user', 'assistant') AND e.on_active_branch = 1 AND e.active = 1
                AND NOT EXISTS (SELECT 1 FROM embedding_skips
                    WHERE event_id = e.id AND model = ? AND preparation_version = ?)
                AND (EXISTS (SELECT 1 FROM embedding_legacy_review WHERE event_id = e.id AND model = ?)
                    OR NOT EXISTS (SELECT 1 FROM event_embeddings WHERE event_id = e.id AND model = ?))
                ORDER BY e.id LIMIT 500
                """, arguments: [firstID, model, EmbeddingHygiene.preparationVersion, model, model])
            guard !events.isEmpty else { return [] }
            let sessionKeys = Set(events.map(\.sessionKey))
            let sessions = try SessionRecord.filter(sessionKeys.contains(Column("key"))).fetchAll(db)
            let byKey = Dictionary(uniqueKeysWithValues: sessions.map { ($0.key, $0) })
            let ids = events.compactMap(\.id)
            let existing = try Row.fetchAll(db, EventEmbeddingRecord
                .filter(ids.contains(Column("event_id")) && Column("model") == model)
                .select(Column("event_id"), Column("chunk_index")))
            var indices = [Int64: Set<Int>]()
            for row in existing {
                indices[row["event_id"], default: []].insert(row["chunk_index"])
            }
            return events.compactMap { event in
                guard let id = event.id, let session = byKey[event.sessionKey] else { return nil }
                let chunks = EmbeddingHygiene.prepare(event: event, session: session, model: model)
                let present = indices[id] ?? []
                return Work(id: id, event: event, session: session,
                            missing: chunks.filter { !present.contains($0.chunkIndex) },
                            junk: chunks.isEmpty && present.isEmpty)
            }
        }
    }

    func page(batchSize: Int, after id: Int64? = nil) async throws -> EmbeddingPassResult {
        guard batchSize > 0 else { throw WorkerError.invalidBatchSize }
        let model = provider.modelName
        let work = try await candidates(model: model, after: id)
        var result = EmbeddingPassResult()
        guard !work.isEmpty else { return result }
        result.examined = work.count
        result.pages = 1
        result.lastEventID = work.last?.id

        // Record exclusions even when the service is offline. A reviewed legacy
        // event with every chunk already present also needs no provider request.
        let local = work.filter { $0.missing.isEmpty }
        if !local.isEmpty {
            let saved = try await persist(local, vectors: [], model: model)
            result.skippedJunk = saved.skippedJunk
        }

        let pending = work.filter { !$0.missing.isEmpty }
        var start = 0
        while start < pending.count {
            try Task.checkCancellation()
            // Group whole events into a request. A single large event may need
            // several requests. Keep those results in memory until all succeed.
            var end = start + 1
            var count = pending[start].missing.count
            while end < pending.count && pending[end].missing.count <= batchSize - count {
                count += pending[end].missing.count
                end += 1
            }
            let group = Array(pending[start..<end])
            let texts = group.flatMap { $0.missing.map(\.textForEmbedding) }
            var vectors = [[Float]]()
            do {
                while vectors.count < texts.count {
                    try Task.checkCancellation()
                    let length = min(batchSize, texts.count - vectors.count)
                    let range = vectors.count..<(vectors.count + length)
                    let response = try await provider.embed(texts: Array(texts[range]))
                    let dims = vectors.first?.count ?? response.first?.count ?? 0
                    guard response.count == length, dims > 0,
                          response.allSatisfy({ vector in
                              vector.count == dims && vector.allSatisfy { Float16($0).isFinite }
                                  && vector.contains { Float16($0) != 0 }
                          }) else { throw WorkerError.invalidResponse }
                    vectors.append(contentsOf: response)
                }
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                result.offline = true
                return result
            }
            try Task.checkCancellation()
            let saved = try await persist(group, vectors: vectors, model: model)
            result.embedded += saved.embedded
            start = end
        }
        return result
    }

    private func persist(_ group: [Work], vectors: [[Float]], model: String) async throws -> EmbeddingPassResult {
        try await db.dbPool.write { db in
            var result = EmbeddingPassResult()
            var offset = 0
            let now = Int64(Date().timeIntervalSince1970)
            for item in group {
                defer { offset += item.missing.count }
                // The network call ran outside this transaction. Validate the
                // snapshot against the current event and its prefix inputs.
                let matches = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS (
                        SELECT 1 FROM events e JOIN sessions s ON s.key = e.session_key
                        WHERE e.id = ? AND e.key = ? AND e.session_key = ? AND e.kind = ?
                          AND e.text IS ? AND e.active = 1 AND e.on_active_branch = 1
                          AND s.harness = ? AND s.project_root IS ? AND s.native_id = ?
                          AND s.title IS ? AND s.first_prompt IS ?)
                    """, arguments: [item.id, item.event.key, item.session.key, item.event.kind, item.event.text,
                                     item.session.harness, item.session.projectRoot, item.session.nativeId,
                                     item.session.title, item.session.firstPrompt])
                guard matches == true else { continue }
                if item.junk {
                    try db.execute(sql: """
                        INSERT INTO embedding_skips(event_id, model, preparation_version) VALUES (?, ?, ?)
                        ON CONFLICT DO NOTHING
                        """, arguments: [item.id, model, EmbeddingHygiene.preparationVersion])
                    result.skippedJunk += db.changesCount
                }
                for (index, chunk) in item.missing.enumerated() {
                    let vector = vectors[offset + index]
                    try db.execute(sql: """
                        INSERT INTO event_embeddings(event_id, session_key, chunk_index, content_hash,
                            model, dims, vector, created_at, indexed_text)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(event_id, chunk_index, model) DO NOTHING
                        """, arguments: [item.id, item.session.key, chunk.chunkIndex, chunk.contentHash,
                                         model, vector.count, LocalEmbeddingClient.packFloat16(vector),
                                         now, chunk.textForEmbedding])
                    result.embedded += db.changesCount
                }
                try db.execute(sql: "DELETE FROM embedding_legacy_review WHERE event_id = ? AND model = ?",
                               arguments: [item.id, model])
            }
            return result
        }
    }

    private enum WorkerError: Error {
        case invalidBatchSize
        case invalidResponse
    }
}
