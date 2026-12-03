import Foundation
import GRDB

public struct SearchFilter: Sendable {
    public var harness: String?
    public var project: String?
    public var since: Int64?
    public var until: Int64?
    public var kind: String?
    public var limit: Int

    public init(
        harness: String? = nil,
        project: String? = nil,
        since: Int64? = nil,
        until: Int64? = nil,
        kind: String? = nil,
        limit: Int = 20
    ) {
        self.harness = harness
        self.project = project
        self.since = since
        self.until = until
        self.kind = kind
        self.limit = limit
    }
}

public struct SearchResponse: Codable, Sendable {
    public let hits: [SearchHit]
    public let usedSemantic: Bool
    public let fallbackReason: String?

    public init(hits: [SearchHit], usedSemantic: Bool, fallbackReason: String?) {
        self.hits = hits
        self.usedSemantic = usedSemantic
        self.fallbackReason = fallbackReason
    }
}

public final class HybridSearchEngine: Sendable {
    private let db: VaultDatabase
    private let embedder: any EmbeddingProvider

    public init(db: VaultDatabase, embedder: any EmbeddingProvider = LocalEmbeddingClient()) {
        self.db = db
        self.embedder = embedder
    }

    public func search(query: String, mode: SearchMode = .hybrid, filter: SearchFilter = SearchFilter()) async throws -> SearchResponse {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return SearchResponse(hits: [], usedSemantic: false, fallbackReason: nil)
        }

        if mode == .exact {
            let lex = try lexicalSearch(query: trimmed, filter: filter, limit: filter.limit)
            return SearchResponse(hits: lex, usedSemantic: false, fallbackReason: nil)
        }

        var semanticHits: [SearchHit] = []
        var fallbackReason: String?
        var usedSemantic = false

        do {
            let vecs = try await embedder.embed(texts: [trimmed])
            if let qVec = vecs.first {
                semanticHits = try semanticSearch(queryVector: qVec, filter: filter, limit: 50)
                usedSemantic = true
            }
        } catch {
            fallbackReason = "Embedding server offline; using FTS5 exact search"
            if mode == .semantic {
                let lex = try lexicalSearch(query: trimmed, filter: filter, limit: filter.limit)
                return SearchResponse(hits: lex, usedSemantic: false, fallbackReason: fallbackReason)
            }
        }

        if mode == .semantic {
            return SearchResponse(hits: Array(semanticHits.prefix(filter.limit)), usedSemantic: usedSemantic, fallbackReason: fallbackReason)
        }

        let lexicalHits = try lexicalSearch(query: trimmed, filter: filter, limit: 50)
        if !usedSemantic {
            return SearchResponse(hits: Array(lexicalHits.prefix(filter.limit)), usedSemantic: false, fallbackReason: fallbackReason)
        }

        let fused = reciprocalRankFusion(lexical: lexicalHits, semantic: semanticHits, limit: filter.limit)
        return SearchResponse(hits: fused, usedSemantic: true, fallbackReason: nil)
    }

    private func lexicalSearch(query: String, filter: SearchFilter, limit: Int) throws -> [SearchHit] {
        // Escape FTS5 special characters by quoting tokens
        let tokens = query.split(whereSeparator: { $0.isWhitespace }).map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }
        guard !tokens.isEmpty else { return [] }
        let ftsQuery = tokens.joined(separator: " ")

        return try db.dbPool.read { db in
            var sql = """
            SELECT e.id AS event_id, e.session_key, e.seq, e.kind, e.ts,
                   s.title, s.first_prompt, s.harness, s.project_root,
                   snippet(events_fts, 0, '[', ']', '...', 24) AS snip,
                   bm25(events_fts) AS rank_score
            FROM events_fts
            JOIN events e ON e.id = events_fts.rowid
            JOIN sessions s ON s.key = e.session_key
            WHERE events_fts MATCH ?
            """
            var args: [DatabaseValueConvertible] = [ftsQuery]

            if let h = filter.harness { sql += " AND s.harness = ?"; args.append(h) }
            if let p = filter.project { sql += " AND s.project_root LIKE ?"; args.append("%\(p)%") }
            if let since = filter.since { sql += " AND e.ts >= ?"; args.append(since) }
            if let until = filter.until { sql += " AND e.ts <= ?"; args.append(until) }
            if let k = filter.kind { sql += " AND e.kind = ?"; args.append(k) }

            sql += " ORDER BY rank_score ASC LIMIT ?"
            args.append(limit)

            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
            return rows.map { row in
                let title: String = (row["title"] as String?) ?? (row["first_prompt"] as String?).map { String($0.prefix(80)) } ?? row["session_key"]
                let rawScore: Double = row["rank_score"] ?? 0
                return SearchHit(
                    sessionKey: row["session_key"],
                    sessionTitle: title,
                    harness: row["harness"],
                    projectRoot: row["project_root"],
                    eventId: row["event_id"],
                    seq: row["seq"],
                    kind: row["kind"],
                    ts: row["ts"],
                    snippet: row["snip"] ?? "",
                    score: -rawScore,
                    matchSource: "exact"
                )
            }
        }
    }

    private func semanticSearch(queryVector: [Float], filter: SearchFilter, limit: Int) throws -> [SearchHit] {
        try db.dbPool.read { db in
            var sql = """
            SELECT emb.event_id, emb.vector, e.session_key, e.seq, e.kind, e.ts, e.text,
                   s.title, s.first_prompt, s.harness, s.project_root
            FROM event_embeddings emb
            JOIN events e ON e.id = emb.event_id
            JOIN sessions s ON s.key = emb.session_key
            WHERE emb.model = ?
            """
            var args: [DatabaseValueConvertible] = [embedder.modelName]
            if let h = filter.harness { sql += " AND s.harness = ?"; args.append(h) }
            if let p = filter.project { sql += " AND s.project_root LIKE ?"; args.append("%\(p)%") }
            if let since = filter.since { sql += " AND e.ts >= ?"; args.append(since) }
            if let until = filter.until { sql += " AND e.ts <= ?"; args.append(until) }
            if let k = filter.kind { sql += " AND e.kind = ?"; args.append(k) }

            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
            var bestByEvent: [Int64: SearchHit] = [:]

            for row in rows {
                let vecData: Data = row["vector"]
                let vec = LocalEmbeddingClient.unpackFloat16(vecData)
                let sim = Double(LocalEmbeddingClient.cosineSimilarity(queryVector, vec))
                let eventId: Int64 = row["event_id"]

                if let existing = bestByEvent[eventId], existing.score >= sim {
                    continue
                }
                let title: String = (row["title"] as String?) ?? (row["first_prompt"] as String?).map { String($0.prefix(80)) } ?? row["session_key"]
                let text: String = row["text"] ?? ""
                bestByEvent[eventId] = SearchHit(
                    sessionKey: row["session_key"],
                    sessionTitle: title,
                    harness: row["harness"],
                    projectRoot: row["project_root"],
                    eventId: eventId,
                    seq: row["seq"],
                    kind: row["kind"],
                    ts: row["ts"],
                    snippet: String(text.prefix(240)),
                    score: sim,
                    matchSource: "semantic"
                )
            }

            return bestByEvent.values.sorted { $0.score > $1.score }.prefix(limit).map { $0 }
        }
    }

    private func reciprocalRankFusion(lexical: [SearchHit], semantic: [SearchHit], limit: Int) -> [SearchHit] {
        var scores: [Int64: Double] = [:]
        var hitByEvent: [Int64: SearchHit] = [:]

        for (idx, hit) in lexical.enumerated() {
            scores[hit.eventId, default: 0] += 1.0 / Double(60 + idx + 1)
            hitByEvent[hit.eventId] = hit
        }
        for (idx, hit) in semantic.enumerated() {
            scores[hit.eventId, default: 0] += 1.0 / Double(60 + idx + 1)
            if hitByEvent[hit.eventId] == nil {
                hitByEvent[hit.eventId] = hit
            }
        }

        return scores.sorted { $0.value > $1.value }
            .prefix(limit)
            .compactMap { eventId, rrfScore in
                guard let base = hitByEvent[eventId] else { return nil }
                return SearchHit(
                    sessionKey: base.sessionKey,
                    sessionTitle: base.sessionTitle,
                    harness: base.harness,
                    projectRoot: base.projectRoot,
                    eventId: base.eventId,
                    seq: base.seq,
                    kind: base.kind,
                    ts: base.ts,
                    snippet: base.snippet,
                    score: rrfScore,
                    matchSource: "hybrid"
                )
            }
    }
}
