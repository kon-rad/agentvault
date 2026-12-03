import Foundation
import GRDB

public struct ThinSnapshotStats: Sendable, Equatable {
    public let outputURL: URL
    public let uncompressedBytes: Int64
    public let sessionCount: Int
    public let eventCount: Int
    public let usageCount: Int
    public let graphPointCount: Int
    public let windowDays: Int
    public let buildDurationMs: Int
}

/// Projects the full `vault.sqlite` (potentially multi-GB) into a compact self-contained SQLite
/// thin replica (~45-80 MB) suitable for instant 90 Hz rendering on Apple Vision Pro.
public struct VaultThinSnapshotBuilder: Sendable {
    public static let maxPreviewChars = 200

    public init() {}

    /// Builds a self-contained thin SQLite database at `outputURL`.
    /// Includes all `sessions`, `usage`, `limit_snapshots`, `passage_graph_groups`,
    /// `passage_graph_points`, vector-stripped `event_embeddings` for graphed passages,
    /// and compact `events` (last `windowDays` + events referenced by `passage_graph_points`)
    /// with `text` truncated to 200 chars and `raw_json`/`body_z` nulled out.
    public func buildThinSnapshot(
        from sourceDB: VaultDatabase,
        to outputURL: URL,
        windowDays: Int = VaultSyncConstants.defaultWindowDays
    ) throws -> ThinSnapshotStats {
        let t0 = Date()
        let fm = FileManager.default
        let clampedDays = max(1, min(windowDays, 3650))
        let cutoffTs = Int64(Date().timeIntervalSince1970) - Int64(clampedDays) * 86_400

        // Remove any existing output + WAL/SHM siblings
        for suffix in ["", "-wal", "-shm"] {
            let p = outputURL.path + suffix
            if fm.fileExists(atPath: p) {
                try? fm.removeItem(atPath: p)
            }
        }

        let targetDB = try VaultDatabase(path: outputURL.path)

        var sessionCount = 0
        var eventCount = 0
        var usageCount = 0
        var graphPointCount = 0

        let snapshotStartedTs = Int64(Date().timeIntervalSince1970)
        let snapshot = try sourceDB.dbPool.makeSnapshot()
        let eventCursor = try snapshot.read { try Int64.fetchOne($0, sql: "SELECT COALESCE(MAX(id), 0) FROM events") ?? 0 }

        // Read all rows from source snapshot in consistent view, then batch-insert into target.
        let sessions = try snapshot.read { db in
            try SessionRecord.fetchAll(db)
        }
        sessionCount = sessions.count

        let usageRows = try snapshot.read { db in
            try UsageRecord.fetchAll(db)
        }
        usageCount = usageRows.count

        let limitRows = try snapshot.read { db in
            try LimitSnapshotRecord.fetchAll(db)
        }

        let graphGroups: [PassageGraphGroupDTO] = try snapshot.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, model, dims, revision, fitted_revision, valid_count
                FROM passage_graph_groups ORDER BY id
                """).map { row in
                PassageGraphGroupDTO(
                    id: row["id"],
                    model: row["model"],
                    dims: row["dims"],
                    revision: row["revision"],
                    fittedRevision: row["fitted_revision"],
                    validCount: row["valid_count"]
                )
            }
        }

        let graphPoints: [PassageGraphPointDTO] = try snapshot.read { db in
            try Row.fetchAll(db, sql: """
                SELECT embedding_id, group_id, x, y, z, neighbors
                FROM passage_graph_points ORDER BY embedding_id
                """).map { row in
                PassageGraphPointDTO(
                    embeddingId: row["embedding_id"],
                    groupId: row["group_id"],
                    x: row["x"],
                    y: row["y"],
                    z: row["z"],
                    neighbors: row["neighbors"]
                )
            }
        }
        graphPointCount = graphPoints.count

        let thinEmbeddings: [ThinEmbeddingDTO] = try snapshot.read { db in
            try Row.fetchAll(db, sql: """
                SELECT b.id, b.event_id, b.session_key, b.chunk_index,
                       b.content_hash, b.model, b.dims, b.indexed_text, b.created_at
                FROM event_embeddings b
                INNER JOIN passage_graph_points p ON p.embedding_id = b.id
                ORDER BY b.id
                """).map { row in
                ThinEmbeddingDTO(
                    id: row["id"],
                    eventId: row["event_id"],
                    sessionKey: row["session_key"],
                    chunkIndex: row["chunk_index"],
                    contentHash: row["content_hash"],
                    model: row["model"],
                    dims: row["dims"],
                    indexedText: row["indexed_text"],
                    createdAt: row["created_at"]
                )
            }
        }

        // Compact events: within windowDays OR referenced by a graphed embedding.
        var textLengths: [Int64: Int] = [:]
        let compactEvents: [EventRecord] = try snapshot.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT e.id, e.key, e.session_key, e.parent_key, e.seq, e.ts, e.kind,
                       e.model, SUBSTR(e.text, 1, ?) AS text, LENGTH(e.text) AS full_text_length, e.tool_name, e.call_id,
                       e.is_error, e.on_active_branch, e.active, e.redactions, e.native_type
                FROM events e
                WHERE e.ts >= ?
                   OR e.id IN (
                       SELECT b.event_id FROM event_embeddings b
                       INNER JOIN passage_graph_points p ON p.embedding_id = b.id
                   )
                ORDER BY e.id
                """, arguments: [Self.maxPreviewChars, cutoffTs])
            return rows.map { row in
                let id: Int64 = row["id"]
                textLengths[id] = row["full_text_length"] ?? 0
                return EventRecord(
                    id: row["id"],
                    key: row["key"],
                    sessionKey: row["session_key"],
                    parentKey: row["parent_key"],
                    seq: row["seq"],
                    ts: row["ts"],
                    kind: row["kind"],
                    model: row["model"],
                    text: row["text"],
                    bodyZ: nil,
                    toolName: row["tool_name"],
                    callId: row["call_id"],
                    isError: row["is_error"],
                    onActiveBranch: row["on_active_branch"] ?? 1,
                    active: row["active"] ?? 1,
                    redactions: row["redactions"] ?? 0,
                    rawJson: nil,
                    nativeType: row["native_type"]
                )
            }
        }
        eventCount = compactEvents.count

        // Populate target DB inside one transaction
        try targetDB.dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO replica_checkpoint(singleton, source_id, since_ts, graph_revision, event_id)
                VALUES (1, '', ?, ?, ?)
                """, arguments: [snapshotStartedTs, graphGroups.reduce(Int64(0)) { $0 + $1.revision }, eventCursor])
            // Drop FTS triggers temporarily so thin replica doesn't bloat with FTS5 indexes
            try db.execute(sql: """
                DROP TRIGGER IF EXISTS events_ai;
                DROP TRIGGER IF EXISTS events_ad;
                DROP TRIGGER IF EXISTS events_au;
                DROP TRIGGER IF EXISTS passage_graph_insert;
                DROP TRIGGER IF EXISTS passage_graph_delete;
                DROP TRIGGER IF EXISTS passage_graph_update;
                DROP TRIGGER IF EXISTS passage_graph_replace_insert;
                DROP TRIGGER IF EXISTS passage_graph_replace_update;
                """)

            for var s in sessions {
                s.sourceId = nil
                try s.insert(db)
            }

            let usageStmt = try db.makeStatement(sql: """
                INSERT OR REPLACE INTO usage(
                    key, session_key, ts, model,
                    input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            for u in usageRows {
                try usageStmt.execute(arguments: [
                    u.key, u.sessionKey, u.ts, u.model,
                    u.inputTokens, u.outputTokens, u.cacheReadTokens, u.cacheWriteTokens, u.reasoningTokens
                ])
            }

            let limitStmt = try db.makeStatement(sql: """
                INSERT OR REPLACE INTO limit_snapshots(
                    observed_at, window, window_minutes, used_percent, resets_at, plan_type
                ) VALUES (?, ?, ?, ?, ?, ?)
                """)
            for l in limitRows {
                try limitStmt.execute(arguments: [
                    l.observedAt, l.window, l.windowMinutes, l.usedPercent, l.resetsAt, l.planType
                ])
            }

            let eventStmt = try db.makeStatement(sql: """
                INSERT OR REPLACE INTO events(
                    id, key, session_key, parent_key, seq, ts, kind, model, text,
                    body_z, tool_name, call_id, is_error, on_active_branch, active,
                    redactions, raw_json, native_type
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, NULL, ?)
                """)
            for e in compactEvents {
                try eventStmt.execute(arguments: [
                    e.id, e.key, e.sessionKey, e.parentKey, e.seq, e.ts, e.kind, e.model, e.text,
                    e.toolName, e.callId, e.isError, e.onActiveBranch, e.active, e.redactions, e.nativeType
                ])
                try db.execute(sql: "UPDATE events SET timeline_text_length = ? WHERE id = ?",
                    arguments: [textLengths[e.id ?? -1] ?? 0, e.id])
            }

            let embStmt = try db.makeStatement(sql: """
                INSERT OR REPLACE INTO event_embeddings(
                    id, event_id, session_key, chunk_index, content_hash,
                    model, dims, vector, created_at, indexed_text
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            let emptyBlob = Data()
            for emb in thinEmbeddings {
                try embStmt.execute(arguments: [
                    emb.id, emb.eventId, emb.sessionKey, emb.chunkIndex, emb.contentHash,
                    emb.model, emb.dims, emptyBlob, emb.createdAt, emb.indexedText
                ])
            }

            let groupStmt = try db.makeStatement(sql: """
                INSERT OR REPLACE INTO passage_graph_groups(
                    id, model, dims, revision, fitted_revision, valid_count
                ) VALUES (?, ?, ?, ?, ?, ?)
                """)
            for g in graphGroups {
                try groupStmt.execute(arguments: [
                    g.id, g.model, g.dims, g.revision, g.fittedRevision, g.validCount
                ])
            }

            let pointStmt = try db.makeStatement(sql: """
                INSERT OR REPLACE INTO passage_graph_points(
                    embedding_id, group_id, x, y, z, neighbors
                ) VALUES (?, ?, ?, ?, ?, ?)
                """)
            for p in graphPoints {
                try pointStmt.execute(arguments: [
                    p.embeddingId, p.groupId, p.x, p.y, p.z, p.neighbors
                ])
            }
        }

        // Compact into a single self-contained SQLite file (switch out of WAL so there are no sidecar files)
        try targetDB.dbPool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            try db.execute(sql: "VACUUM")
            try db.execute(sql: "PRAGMA journal_mode = DELETE")
        }

        let attrs = try fm.attributesOfItem(atPath: outputURL.path)
        let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let durationMs = Int(Date().timeIntervalSince(t0) * 1000)

        return ThinSnapshotStats(
            outputURL: outputURL,
            uncompressedBytes: bytes,
            sessionCount: sessionCount,
            eventCount: eventCount,
            usageCount: usageCount,
            graphPointCount: graphPointCount,
            windowDays: clampedDays,
            buildDurationMs: durationMs
        )
    }

    /// Computes a lightweight monotonic revision number for the source DB (max session/event ts + counts).
    public static func vaultRevision(in db: VaultDatabase) throws -> (revision: Int64, sessions: Int, events: Int, graphRev: Int64) {
        try db.dbPool.read { sql in
            let sCount = try Int.fetchOne(sql, sql: "SELECT COUNT(*) FROM sessions") ?? 0
            let eCount = try Int.fetchOne(sql, sql: "SELECT COUNT(*) FROM events") ?? 0
            let maxEventId = try Int64.fetchOne(sql, sql: "SELECT COALESCE(MAX(id), 0) FROM events") ?? 0
            let graphRev = try Int64.fetchOne(sql, sql: "SELECT COALESCE(SUM(revision), 0) FROM passage_graph_groups") ?? 0
            let rev = maxEventId ^ (Int64(sCount) << 32) ^ (graphRev << 16)
            return (rev, sCount, eCount, graphRev)
        }
    }
}
