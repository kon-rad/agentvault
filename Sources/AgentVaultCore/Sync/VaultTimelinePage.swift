import Foundation
import GRDB

/// Compact, keyset-paginated event metadata for a requested timeline window.
/// History outside the initial replica can be fetched without another full snapshot.
public struct VaultTimelinePage: Codable, Sendable {
    public let sessions: [SessionRecord]
    public let events: [EventRecord]
    public let textLengths: [String: Int]
    public let nextAfterID: Int64?

    public static func read(from database: VaultDatabase, start: Int64, end: Int64,
                            afterID: Int64 = 0, limit: Int = 2000) throws -> Self {
        let pageSize = max(1, min(limit, 5000))
        return try database.dbPool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, key, session_key, parent_key, seq, ts, kind, model,
                       SUBSTR(text, 1, ?) AS text, tool_name, call_id, is_error,
                       on_active_branch, active, redactions, native_type,
                       COALESCE(timeline_text_length, LENGTH(text), 0) AS full_text_length
                FROM events WHERE id IN (
                    SELECT id FROM events INDEXED BY events_ts_session
                    WHERE ts >= ? AND ts <= ? AND id > ?
                    ORDER BY id LIMIT ?
                )
                ORDER BY id
                """, arguments: [VaultThinSnapshotBuilder.maxPreviewChars, start, end, afterID, pageSize + 1])
            let page = Array(rows.prefix(pageSize))
            var lengths: [String: Int] = [:]
            let events = page.map { row -> EventRecord in
                let key: String = row["key"]
                lengths[key] = row["full_text_length"]
                return EventRecord(id: row["id"], key: key, sessionKey: row["session_key"],
                    parentKey: row["parent_key"], seq: row["seq"], ts: row["ts"], kind: row["kind"],
                    model: row["model"], text: row["text"], toolName: row["tool_name"],
                    callId: row["call_id"], isError: row["is_error"],
                    onActiveBranch: row["on_active_branch"], active: row["active"],
                    redactions: row["redactions"], nativeType: row["native_type"])
            }
            let keys = Set(events.map(\.sessionKey))
            let sessions = try SessionRecord.filter(keys.contains(Column("key"))).fetchAll(db)
            return Self(sessions: sessions, events: events, textLengths: lengths,
                nextAfterID: rows.count > pageSize ? events.last?.id : nil)
        }
    }

    public func merge(into database: VaultDatabase) async throws {
        try await database.dbPool.write { db in
            for var session in sessions {
                session.sourceId = nil
                try session.save(db)
            }
            let statement = try db.makeStatement(sql: """
                INSERT INTO events(id, key, session_key, parent_key, seq, ts, kind, model, text,
                    tool_name, call_id, is_error, on_active_branch, active, redactions, native_type, timeline_text_length)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET
                    ts = excluded.ts, kind = excluded.kind, model = excluded.model,
                    text = CASE WHEN LENGTH(COALESCE(events.text, '')) > LENGTH(COALESCE(excluded.text, ''))
                        THEN events.text ELSE excluded.text END,
                    tool_name = excluded.tool_name, call_id = excluded.call_id,
                    parent_key = excluded.parent_key, is_error = excluded.is_error,
                    active = excluded.active, on_active_branch = excluded.on_active_branch,
                    timeline_text_length = excluded.timeline_text_length
                """)
            for event in events {
                try statement.execute(arguments: [event.id, event.key, event.sessionKey, event.parentKey,
                    event.seq, event.ts, event.kind, event.model, event.text, event.toolName, event.callId,
                    event.isError, event.onActiveBranch, event.active, event.redactions, event.nativeType,
                    textLengths[event.key]])
            }
        }
    }
}
