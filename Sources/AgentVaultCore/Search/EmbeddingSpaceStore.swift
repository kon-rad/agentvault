import CryptoKit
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

public struct EmbeddingSpaceStore: Sendable {
    private let db: VaultDatabase

    public init(db: VaultDatabase) { self.db = db }

    private struct PlacedBasis {
        let transform: FrozenPCABasis
        let origin: SIMD3<Float>

        init(_ row: Row, dims: Int) throws {
            transform = try FrozenPCABasis(encoded: row["transform"], dims: dims)
            let slot: Int64 = row["origin_slot"]
            guard slot >= 0 else { throw ProjectionFailure.invalidBasis }
            // A centered unit vector has length <= 2, so a spacing of 5 leaves
            // a gutter even when new outliers arrive on both sides.
            origin = SIMD3(Float(slot) * 5, 0, 0)
        }
    }

    private func savedRow(_ sql: Database, _ group: EmbeddingSpaceGroup) throws -> Row? {
        try Row.fetchOne(sql, sql: """
            SELECT transform, origin_slot FROM embedding_space_bases WHERE model=? AND dims=? AND version=1
            """, arguments: [group.model, group.dims])
    }

    private func fit(_ sql: Database, group: EmbeddingSpaceGroup) throws -> FrozenPCABasis? {
        guard group.dims > 0 else { return nil }
        let keys = try Row.fetchCursor(sql, sql: """
            SELECT id, content_hash FROM event_embeddings WHERE model=? AND dims=?
            """, arguments: [group.model, group.dims])
        var ranked = [(rank: UInt64, id: Int64)]()
        while let row = try keys.next() {
            let id: Int64 = row["id"], hash: String = row["content_hash"]
            let digest = SHA256.hash(data: Data("\(group.model)\0\(hash)\0\(id)".utf8))
            let rank = digest.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self)) }
            ranked.append((rank, id))
        }
        ranked.sort { ($0.rank, $0.id) < ($1.rank, $1.id) }
        let statement = try sql.makeStatement(sql: "SELECT vector FROM event_embeddings WHERE id=?")
        var samples = [[Float]]()
        for (_, id) in ranked {
            try Task.checkCancellation()
            guard let data = try Data.fetchOne(statement, arguments: [id]),
                  let unit = FrozenPCABasis.normalized(data, dims: group.dims) else { continue }
            samples.append(unit)
            if samples.count == 4096 { break }
        }
        return samples.isEmpty ? nil : try FrozenPCABasis.fit(samples)
    }

    /// Scoped rebuild keeps the group's origin and can only run following an explicit UI action.
    public func rebuild(group: EmbeddingSpaceGroup) throws {
        let snapshot = try db.dbPool.makeSnapshot()
        guard let basis = try snapshot.read({ try fit($0, group: group) }) else { return }
        try db.dbPool.write { sql in
            try sql.execute(sql: """
                UPDATE embedding_space_bases SET transform=? WHERE model=? AND dims=? AND version=1
                """, arguments: [basis.encoded, group.model, group.dims])
        }
    }

    public func overview() throws -> EmbeddingSpaceOverview {
        // The long-lived reader sees one committed generation throughout. Fit outside
        // the writer, then use the unique key to resolve a simultaneous first visit.
        let snapshot = try db.dbPool.makeSnapshot()
        let groups = try snapshot.read { sql in
            try Row.fetchAll(sql, sql: "SELECT DISTINCT model, dims FROM event_embeddings ORDER BY model, dims")
                .map { EmbeddingSpaceGroup(model: $0["model"], dims: $0["dims"]) }
        }
        var bases = [EmbeddingSpaceGroup: PlacedBasis]()
        var errors = [EmbeddingSpaceGroup: String]()
        for group in groups {
            try Task.checkCancellation()
            do {
                if let saved = try snapshot.read({ try savedRow($0, group).map { try PlacedBasis($0, dims: group.dims) } }) {
                    bases[group] = saved
                } else if let fitted = try snapshot.read({ try fit($0, group: group) }) {
                    bases[group] = try db.dbPool.write { sql in
                        try sql.execute(sql: """
                            INSERT INTO embedding_space_bases(model, dims, version, transform, origin_slot)
                            SELECT ?, ?, 1, ?, COALESCE(MAX(origin_slot)+1, 0) FROM embedding_space_bases WHERE true
                            ON CONFLICT(model, dims, version) DO NOTHING
                            """, arguments: [group.model, group.dims, fitted.encoded])
                        guard let row = try savedRow(sql, group) else { throw ProjectionFailure.invalidBasis }
                        return try PlacedBasis(row, dims: group.dims)
                    }
                }
            } catch let failure as ProjectionFailure {
                errors[group] = failure.localizedDescription
            }
        }

        return try snapshot.read { sql in
            let totalSessions = try Int.fetchOne(sql, sql: "SELECT count(*) FROM sessions") ?? 0
            var points = [EmbeddingSpacePoint]()
            var indexedSessions = Set<String>()
            var hasToolRows = false
            var invalid = 0
            var strings = Set<String>()
            let page = try sql.makeStatement(sql: """
                SELECT b.id, b.vector, b.model, b.dims, b.session_key, s.harness, e.kind
                FROM event_embeddings b JOIN sessions s ON s.key=b.session_key JOIN events e ON e.id=b.event_id
                WHERE b.id > ? ORDER BY b.id LIMIT 512
                """)
            var lastID = Int64.min
            while true {
                try Task.checkCancellation()
                let rows = try Row.fetchCursor(page, arguments: [lastID])
                var count = 0
                while let row = try rows.next() {
                    count += 1
                    lastID = row["id"]
                    let model = strings.insert(row["model"]).memberAfterInsert
                    let group = EmbeddingSpaceGroup(model: model, dims: row["dims"])
                    let session = indexedSessions.insert(row["session_key"]).memberAfterInsert
                    let kind = strings.insert(row["kind"]).memberAfterInsert
                    if kind == "tool_call" || kind == "tool_result" { hasToolRows = true }
                    if errors[group] != nil { continue }
                    guard let basis = bases[group],
                          let vector = FrozenPCABasis.normalized(row["vector"], dims: group.dims) else {
                        invalid += 1
                        continue
                    }
                    points.append(EmbeddingSpacePoint(
                        id: lastID, position: basis.origin + basis.transform.project(vector), group: group,
                        harness: strings.insert(row["harness"]).memberAfterInsert,
                        kind: kind, sessionKey: session
                    ))
                }
                if count < 512 { break }
            }
            return EmbeddingSpaceOverview(points: points, totalSessions: totalSessions,
                                          unembeddedSessions: totalSessions - indexedSessions.count,
                                          hasToolRows: hasToolRows, invalidCount: invalid, groupErrors: errors)
        }
    }

    public func detail(id: Int64) throws -> EmbeddingSpaceDetail? {
        try db.dbPool.read { sql in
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
}
