import Foundation
import GRDB

public struct EmbeddingSpaceGroup: Hashable, Sendable {
    public let model: String
    public let dims: Int

    public init(model: String, dims: Int) {
        self.model = model
        self.dims = dims
    }
}

public struct EmbeddingSpacePoint: Identifiable, Sendable {
    public let id: Int64
    public let position: SIMD3<Float>
    public let group: EmbeddingSpaceGroup
    public let harness: String
    public let kind: String
    public let sessionKey: String
    public var isTool: Bool { kind == "tool_call" || kind == "tool_result" }
}

public struct EmbeddingSpaceOverview: Sendable {
    public let points: [EmbeddingSpacePoint]
    public let totalSessions: Int
    public let unembeddedSessions: Int
    public let hasToolRows: Bool
    public let invalidCount: Int
    public let groupErrors: [EmbeddingSpaceGroup: String]
}

public struct EmbeddingSpaceDetail: Identifiable, Sendable {
    public let id: Int64
    public let sessionKey: String
    public let title: String
    public let harness: String
    public let kind: String
    public let seq: Int
    public let timestamp: Date?
    public let indexedText: String?
}

public struct EmbeddingSpaceNeighbor: Identifiable, Sendable {
    public let id: Int64
    public let score: Float
    public let sessionKey: String
    public let title: String
    public let harness: String
    public let indexedText: String?
}

public struct EmbeddingSpaceStore: Sendable {
    private let db: VaultDatabase

    public init(db: VaultDatabase) { self.db = db }

    private struct Group {
        let key: EmbeddingSpaceGroup
        let id: Int64
        let revision: Int64
        let fittedRevision: Int64?
        let validCount: Int

        init(_ row: Row) {
            key = .init(model: row["model"], dims: row["dims"])
            id = row["id"]
            revision = row["revision"]
            fittedRevision = row["fitted_revision"]
            validCount = row["valid_count"]
        }
    }

    private enum GraphError: LocalizedError {
        case damagedCache
        var errorDescription: String? { "The saved passage graph is damaged. Rebuild this group to recover it." }
    }

    private struct Match {
        let id: Int64
        let score: Float

        // v6 uses fixed-width little-endian pairs (Int64 embedding ID, Float32 cosine).
        static func encode(_ neighbors: [CosineUMAP.Neighbor], ids: [Int64]) -> Data {
            var data = Data(capacity: neighbors.count * 12)
            for neighbor in neighbors {
                withUnsafeBytes(of: ids[neighbor.index].littleEndian) { data.append(contentsOf: $0) }
                withUnsafeBytes(of: neighbor.score.bitPattern.littleEndian) { data.append(contentsOf: $0) }
            }
            return data
        }

        static func decode(_ data: Data) throws -> [Match] {
            guard data.count.isMultiple(of: 12), data.count / 12 <= CosineUMAP.neighborCount else {
                throw GraphError.damagedCache
            }
            return try data.withUnsafeBytes { bytes in
                try stride(from: 0, to: bytes.count, by: 12).map { i in
                    let id = Int64(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: Int64.self))
                    let scoreBits = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: i+8, as: UInt32.self))
                    let score = Float(bitPattern: scoreBits)
                    guard score.isFinite, abs(score) <= 1 else { throw GraphError.damagedCache }
                    return Match(id: id, score: score)
                }
            }
        }
    }

    public func rebuild(group: EmbeddingSpaceGroup) throws {
        // The next overview refits and publishes atomically. Incrementing also
        // prevents an already-running fit for the previous revision from winning.
        try db.dbPool.write { sql in
            try sql.execute(sql: "UPDATE passage_graph_groups SET revision=revision+1 WHERE model=? AND dims=?",
                            arguments: [group.model, group.dims])
        }
    }

    private func loadSaved(_ group: Group, from sql: Database) throws -> [Int64: SIMD3<Float>] {
        var positions = [Int64: SIMD3<Float>]()
        positions.reserveCapacity(group.validCount)
        let rows = try Row.fetchCursor(sql, sql: """
            SELECT embedding_id,x,y,z FROM passage_graph_points WHERE group_id=?
            """, arguments: [group.id])
        while let row = try rows.next() {
            if positions.count.isMultiple(of: 512) { try Task.checkCancellation() }
            let p = SIMD3<Float>(row["x"], row["y"], row["z"])
            guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { throw GraphError.damagedCache }
            positions[row["embedding_id"]] = p
        }
        guard positions.count == group.validCount else { throw GraphError.damagedCache }
        return positions
    }

    private func fit(_ group: Group, snapshot: DatabaseSnapshot) throws -> [Int64: SIMD3<Float>] {
        let (ids, vectors) = try snapshot.read { sql in
            var ids: [Int64] = [], vectors: [Float] = []
            let rows = try Row.fetchCursor(sql, sql: """
                SELECT id, vector FROM event_embeddings WHERE model=? AND dims=? ORDER BY id
                """, arguments: [group.key.model, group.key.dims])
            while let row = try rows.next() {
                try Task.checkCancellation()
                guard let unit = LocalEmbeddingClient.unitVector(row["vector"], dims: group.key.dims) else { continue }
                ids.append(row["id"])
                vectors.append(contentsOf: unit)
            }
            return (ids, vectors)
        }
        let fit = ids.isEmpty ? CosineUMAP.Result(neighbors: [], positions: [])
            : try CosineUMAP.fit(unitVectors: vectors, dimensions: group.key.dims, ids: ids)
        try db.dbPool.write { sql in
            try Task.checkCancellation()
            try sql.execute(sql: """
                UPDATE passage_graph_groups SET fitted_revision=revision, valid_count=?
                WHERE id=? AND revision=? AND fitted_revision IS NOT revision
                """, arguments: [ids.count, group.id, group.revision])
            // Another reader may have published this fit, or a writer may have
            // committed newer data during fitting. Never publish stale edges.
            guard sql.changesCount == 1 else { return }
            try sql.execute(sql: "DELETE FROM passage_graph_points WHERE group_id=?", arguments: [group.id])
            let insert = try sql.makeStatement(sql: """
                INSERT OR REPLACE INTO passage_graph_points(embedding_id,group_id,x,y,z,neighbors)
                VALUES(?,?,?,?,?,?)
                """)
            for (i,id) in ids.enumerated() {
                if i.isMultiple(of: 512) { try Task.checkCancellation() }
                let p = fit.positions[i]
                try insert.execute(arguments: [id, group.id, p.x, p.y, p.z, Match.encode(fit.neighbors[i], ids: ids)])
            }
        }
        return Dictionary(uniqueKeysWithValues: zip(ids, fit.positions))
    }

    public func overview() throws -> EmbeddingSpaceOverview {
        let snapshot = try db.dbPool.makeSnapshot()
        let groups = try snapshot.read { sql in
            try Row.fetchAll(sql, sql: "SELECT * FROM passage_graph_groups ORDER BY id").map(Group.init)
        }
        var positions = [Int64: SIMD3<Float>]()
        var errors = [EmbeddingSpaceGroup: String]()
        for group in groups {
            try Task.checkCancellation()
            do {
                let local = group.fittedRevision == group.revision
                    ? try snapshot.read { try loadSaved(group, from: $0) }
                    : try fit(group, snapshot: snapshot)
                let origin = SIMD3<Float>(Float(group.id - 1) * 3, 0, 0)
                for (id, coordinate) in local { positions[id] = origin + coordinate }
            } catch let error as GraphError {
                errors[group.key] = error.localizedDescription
            } catch let error as CosineUMAP.FitError {
                errors[group.key] = error.localizedDescription
            }
        }
        return try snapshot.read { sql in
            let totalSessions = try Int.fetchOne(sql, sql: "SELECT count(*) FROM sessions") ?? 0
            let rows = try Row.fetchCursor(sql, sql: """
                SELECT b.id,b.model,b.dims,b.session_key,s.harness,e.kind
                FROM event_embeddings b JOIN sessions s ON s.key=b.session_key JOIN events e ON e.id=b.event_id
                ORDER BY b.id
                """)
            var points = [EmbeddingSpacePoint]()
            points.reserveCapacity(positions.count)
            var sessions = Set<String>(), strings = Set<String>()
            var hasTools = false, invalid = 0
            while let row = try rows.next() {
                try Task.checkCancellation()
                let id: Int64 = row["id"]
                let group = EmbeddingSpaceGroup(model: strings.insert(row["model"]).memberAfterInsert, dims: row["dims"])
                let session = sessions.insert(row["session_key"]).memberAfterInsert
                let kind = strings.insert(row["kind"]).memberAfterInsert
                hasTools = hasTools || kind == "tool_call" || kind == "tool_result"
                guard let p = positions[id] else {
                    if errors[group] == nil { invalid += 1 }
                    continue
                }
                points.append(EmbeddingSpacePoint(id: id, position: p, group: group,
                    harness: strings.insert(row["harness"]).memberAfterInsert, kind: kind, sessionKey: session))
            }
            return EmbeddingSpaceOverview(points: points, totalSessions: totalSessions,
                unembeddedSessions: totalSessions - sessions.count, hasToolRows: hasTools,
                invalidCount: invalid, groupErrors: errors)
        }
    }

    /// Direct comparison works for any two valid passages in one vector space,
    /// including pairs without a graph edge.
    public func cosineScore(from firstID: Int64, to secondID: Int64) throws -> Float? {
        try db.dbPool.read { sql in
            guard let pair = try Row.fetchOne(sql, sql: """
                SELECT a.vector AS first_vector,b.vector AS second_vector,a.dims
                FROM event_embeddings a JOIN event_embeddings b ON a.model=b.model AND a.dims=b.dims
                WHERE a.id=? AND b.id=?
                """, arguments: [firstID, secondID]),
                  let a = LocalEmbeddingClient.unitVector(pair["first_vector"], dims: pair["dims"]),
                  let b = LocalEmbeddingClient.unitVector(pair["second_vector"], dims: pair["dims"]) else { return nil }
            return min(1, max(-1, LocalEmbeddingClient.cosineSimilarity(a, b)))
        }
    }

    /// Reads the selected node's directed outgoing edges. A restricted search
    /// ranks eligible vectors before truncation, so valid deeper matches survive.
    public func neighbors(id: Int64, otherSessionsOnly: Bool = false, showTools: Bool = true,
                          limit: Int = 15) throws -> [EmbeddingSpaceNeighbor] {
        guard limit > 0 else { return [] }
        return try db.dbPool.read { sql in
            var matches: [Match]
            if !otherSessionsOnly, showTools, limit <= CosineUMAP.neighborCount,
               let data = try Data.fetchOne(sql, sql: """
                   SELECT p.neighbors FROM passage_graph_points p JOIN passage_graph_groups g ON g.id=p.group_id
                   WHERE p.embedding_id=? AND g.revision=g.fitted_revision
                   """, arguments: [id]) {
                matches = Array(try Match.decode(data).prefix(limit))
            } else {
                guard let source = try Row.fetchOne(sql, sql: "SELECT * FROM event_embeddings WHERE id=?", arguments: [id]),
                      let unit = LocalEmbeddingClient.unitVector(source["vector"], dims: source["dims"]) else { return [] }
                let rows = try Row.fetchCursor(sql, sql: """
                    SELECT b.id,b.vector FROM event_embeddings b JOIN events e ON e.id=b.event_id
                    WHERE b.model=? AND b.dims=? AND b.id!=? AND (?=0 OR b.session_key!=?)
                    AND (? OR e.kind NOT IN ('tool_call','tool_result'))
                    """, arguments: [source["model"] as String, unit.count, id, otherSessionsOnly,
                                     source["session_key"] as String, showTools])
                matches = []
                while let row = try rows.next() {
                    try Task.checkCancellation()
                    guard let other = LocalEmbeddingClient.unitVector(row["vector"], dims: unit.count) else { continue }
                    let score = min(1, max(-1, LocalEmbeddingClient.cosineSimilarity(unit, other)))
                    matches.append(Match(id: row["id"], score: score))
                }
                matches.sort { $0.score == $1.score ? $0.id < $1.id : $0.score > $1.score }
            }
            return try matches.prefix(limit).compactMap { match in
                guard let detail = try Self.detail(id: match.id, in: sql) else { return nil }
                return EmbeddingSpaceNeighbor(id: detail.id, score: match.score, sessionKey: detail.sessionKey,
                    title: detail.title, harness: detail.harness, indexedText: detail.indexedText)
            }
        }
    }

    public func detail(id: Int64) throws -> EmbeddingSpaceDetail? {
        try db.dbPool.read { try Self.detail(id: id, in: $0) }
    }

    private static func detail(id: Int64, in sql: Database) throws -> EmbeddingSpaceDetail? {
        guard let row = try Row.fetchOne(sql, sql: """
            SELECT event_id, session_key, chunk_index, content_hash, model, indexed_text FROM event_embeddings WHERE id=?
            """, arguments: [id]),
              let event = try EventRecord.fetchOne(sql, key: row["event_id"] as Int64),
              let session = try SessionRecord.fetchOne(sql, key: row["session_key"] as String) else { return nil }
        var text: String? = row["indexed_text"]
        if text == nil {
            let index: Int = row["chunk_index"], hash: String = row["content_hash"]
            text = EmbeddingHygiene.prepare(event: event, session: session, model: row["model"])
                .first { $0.chunkIndex == index && $0.contentHash == hash }?.textForEmbedding
        }
        return EmbeddingSpaceDetail(id: id, sessionKey: session.key, title: session.displayTitle,
                                    harness: session.harness, kind: event.kind, seq: event.seq,
                                    timestamp: event.ts > 0 ? Date(timeIntervalSince1970: Double(event.ts)) : nil,
                                    indexedText: text)
    }
}
