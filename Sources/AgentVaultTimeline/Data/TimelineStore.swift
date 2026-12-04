import Foundation
import GRDB
import AgentVaultCore

/// Fast, read-only SQLite data provider for the 3D timeline.
/// Separates compact metadata queries (Macro/Meso LOD) from lazy transcript text fetches (Micro LOD).
public final class TimelineStore: Sendable {
    private let db: VaultDatabase

    public init(db: VaultDatabase) {
        self.db = db
    }

    /// Real conversational & tool-call event kinds that define when a session actually starts and ends.
    private static let messageKindsSQL = "('user', 'assistant', 'thinking', 'tool_call', 'tool_result')"

    /// Returns the min/max timestamps present in active message/tool events.
    public func fetchTimeBounds() throws -> (minTs: Int64, maxTs: Int64)? {
        try db.dbPool.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT MIN(ts) AS min_ts, MAX(ts) AS max_ts
                FROM events
                WHERE active = 1 AND kind IN \(Self.messageKindsSQL)
                """)
            if let row,
               let minTs: Int64 = row["min_ts"],
               let maxTs: Int64 = row["max_ts"] {
                return (minTs, max(maxTs, minTs + 60))
            }
            // Fallback to sessions table if events table is empty
            let sRow = try Row.fetchOne(db, sql: """
                SELECT MIN(started_at) AS min_ts, MAX(COALESCE(ended_at, started_at)) AS max_ts
                FROM sessions
                """)
            guard let sRow,
                  let minTs: Int64 = sRow["min_ts"],
                  let maxTs: Int64 = sRow["max_ts"] else {
                return nil
            }
            return (minTs, max(maxTs, minTs + 60))
        }
    }

    /// Loads complete text for a small, already selected set of timeline events.
    public func fetchEventTexts(sessionKey: String, sequences: [Int]) throws -> [Int: String] {
        guard !sequences.isEmpty else { return [:] }
        return try db.dbPool.read { db in
            let placeholders = Array(repeating: "?", count: sequences.count).joined(separator: ",")
            let sql = "SELECT seq, text FROM events WHERE active = 1 AND session_key = ? AND seq IN (\(placeholders)) AND LENGTH(COALESCE(text, '')) >= COALESCE(timeline_text_length, LENGTH(COALESCE(text, '')))"
            var arguments: [any DatabaseValueConvertible] = [sessionKey]
            arguments.append(contentsOf: sequences)
            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
            return Dictionary(uniqueKeysWithValues: rows.map { row in
                (row["seq"] as Int, (row["text"] as String?) ?? "[No text content]")
            })
        }
    }

    /// Returns binned event counts across `[start, end]` for the 2D minimap sparkline.
    public func fetchDensitySparkline(
        start: Int64,
        end: Int64,
        bins: Int = 120,
        harness: String? = nil
    ) throws -> [Int] {
        guard end > start, bins > 0 else { return Array(repeating: 0, count: max(bins, 1)) }
        let span = Double(end - start)
        return try db.dbPool.read { db in
            var sql = """
                SELECT e.ts
                FROM events e
                """
            var args: [DatabaseValueConvertible] = []
            if let harness, harness != "all" {
                sql += " JOIN sessions s ON s.key = e.session_key WHERE e.ts >= ? AND e.ts <= ? AND s.harness = ?"
                args = [start, end, harness]
            } else {
                sql += " WHERE e.ts >= ? AND e.ts <= ?"
                args = [start, end]
            }
            let timestamps = try Int64.fetchCursor(db, sql: sql, arguments: StatementArguments(args))
            var counts = Array(repeating: 0, count: bins)
            while let ts = try timestamps.next() {
                let norm = Double(ts - start) / span
                let idx = min(max(Int(norm * Double(bins)), 0), bins - 1)
                counts[idx] += 1
            }
            return counts
        }
    }

    /// Fetches all sessions that have active message/tool events in `[start, end]`.
    /// Each session's ribbon starts at its FIRST message/tool-call timestamp and ends at its LAST message/tool-call timestamp.
    /// Long-lived / resumed sessions with idle gaps larger than `maxActivityGapSeconds` (default 4h) are split into
    /// separate active ribbon bursts so no multi-day empty wall ever stretches across idle days.
    public func fetchSnapshot(
        start: Int64,
        end: Int64,
        harness: String? = nil,
        includeSubagents: Bool = true,
        maxSessions: Int = 4000,
        maxActivityGapSeconds: Int64 = 4 * 3600
    ) throws -> TimelineSnapshot {
        let clampedEnd = max(end, start + 1)

        return try db.dbPool.read { db in
            // 1. Find all sessions that have active message/tool events inside [start, end].
            var sessionSQL = """
                WITH window_spans AS (
                    SELECT session_key,
                           MIN(ts) AS first_ev_ts,
                           MAX(ts) AS last_ev_ts
                    FROM events
                    WHERE active = 1
                      AND kind IN \(Self.messageKindsSQL)
                      AND ts >= ? AND ts <= ?
                    GROUP BY session_key
                )
                SELECT s.key, s.harness, s.machine, s.title, s.first_prompt, s.native_id, s.model, s.parent_key,
                       w.first_ev_ts, w.last_ev_ts,
                       s.event_count, s.tool_error_count
                FROM window_spans w
                JOIN sessions s ON s.key = w.session_key
                WHERE 1 = 1
                """
            var args: [DatabaseValueConvertible] = [start, clampedEnd]
            if let harness, harness != "all" {
                sessionSQL += " AND s.harness = ?"
                args.append(harness)
            }
            if !includeSubagents {
                sessionSQL += " AND s.parent_key IS NULL"
            }
            sessionSQL += " ORDER BY w.last_ev_ts DESC LIMIT ?"
            args.append(maxSessions)

            let sessionRows = try Row.fetchAll(db, sql: sessionSQL, arguments: StatementArguments(args))
            guard !sessionRows.isEmpty else {
                return TimelineSnapshot(
                    windowStart: start,
                    windowEnd: clampedEnd,
                    sessions: [],
                    tethers: [],
                    totalEvents: 0,
                    minZ: 0,
                    maxZ: 0
                )
            }

            let sessionKeySet = Set(sessionRows.map { $0["key"] as String })

            // 2. Fetch compact event metadata for the window using the indexed `events_ts_session` range scan.
            var eventSQL = """
                SELECT e.session_key, e.seq, e.ts, e.kind, e.is_error, COALESCE(e.timeline_text_length, length(e.text), 0) AS text_len, e.tool_name
                FROM events e
                """
            var eventArgs: [DatabaseValueConvertible] = []
            if let harness, harness != "all" {
                eventSQL += """

                    JOIN sessions s ON s.key = e.session_key
                    WHERE e.ts >= ? AND e.ts <= ?
                      AND e.active = 1
                      AND e.kind IN \(Self.messageKindsSQL)
                      AND s.harness = ?
                    ORDER BY e.session_key ASC, e.ts ASC, e.seq ASC
                    """
                eventArgs = [start, clampedEnd, harness]
            } else {
                eventSQL += """

                    WHERE e.ts >= ? AND e.ts <= ?
                      AND e.active = 1
                      AND e.kind IN \(Self.messageKindsSQL)
                    ORDER BY e.session_key ASC, e.ts ASC, e.seq ASC
                    """
                eventArgs = [start, clampedEnd]
            }
            let eventCursor = try Row.fetchCursor(db, sql: eventSQL, arguments: StatementArguments(eventArgs))

            var eventsBySession: [String: [TimelineEvent]] = [:]
            eventsBySession.reserveCapacity(sessionRows.count)
            while let row = try eventCursor.next() {
                let sKey: String = row["session_key"]
                guard sessionKeySet.contains(sKey) else { continue }
                let seq: Int = row["seq"]
                let ts: Int64 = row["ts"]
                let kind: String = row["kind"]
                let isErr: Int? = row["is_error"]
                let textLen: Int = row["text_len"]
                let toolName: String? = row["tool_name"]
                let cat = TimelineEventCategory.classify(kind: kind, isError: isErr)
                eventsBySession[sKey, default: []].append(
                    TimelineEvent(seq: seq, ts: ts, category: cat, textLength: textLen, toolName: toolName)
                )
            }

            var rawSessions: [TimelineSession] = []
            rawSessions.reserveCapacity(sessionRows.count)
            var totalEvents = 0

            for row in sessionRows {
                let key: String = row["key"]
                let h: String = row["harness"]
                let machine: String = row["machine"]
                let titleRaw: String? = row["title"]
                let firstPrompt: String? = row["first_prompt"]
                let nativeId: String = row["native_id"]
                let model: String? = row["model"]
                let parentKey: String? = row["parent_key"]
                let errCount: Int = row["tool_error_count"]

                let displayTitle: String
                if let t = titleRaw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                    displayTitle = t
                } else if let fp = firstPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !fp.isEmpty {
                    displayTitle = String(fp.prefix(72))
                } else {
                    displayTitle = nativeId
                }

                let evs = eventsBySession[key] ?? []
                guard !evs.isEmpty else { continue }
                totalEvents += evs.count

                // Split long-lived / resumed sessions across idle gaps > maxActivityGapSeconds
                // so every ribbon reflects real active work from first message to last message.
                var segStartIdx = 0
                var segIndex = 0
                for i in 1...evs.count {
                    let isEnd = (i == evs.count)
                    let hasLargeGap = !isEnd && (evs[i].ts - evs[i - 1].ts > maxActivityGapSeconds)
                    if isEnd || hasLargeGap {
                        let slice = Array(evs[segStartIdx..<i])
                        let exactStart = slice.first!.ts
                        let exactEnd = max(slice.last!.ts, exactStart + 1)
                        let segId = segIndex == 0 ? key : "\(key)#\(segIndex)"
                        rawSessions.append(TimelineSession(
                            id: segId,
                            key: key,
                            harness: h,
                            machine: machine,
                            title: displayTitle,
                            model: model,
                            parentKey: segIndex == 0 ? parentKey : nil,
                            startedAt: exactStart,
                            endedAt: exactEnd,
                            eventCount: slice.count,
                            toolErrorCount: errCount,
                            events: slice
                        ))
                        segStartIdx = i
                        segIndex += 1
                    }
                }
            }

            let packed = LanePacker.pack(rawSessions)
            return TimelineSnapshot(
                windowStart: start,
                windowEnd: clampedEnd,
                sessions: packed.sessions,
                tethers: packed.tethers,
                totalEvents: totalEvents,
                minZ: packed.minZ,
                maxZ: packed.maxZ
            )
        }
    }

    /// Lazily fetches transcript text for a single zoomed-in session within `[startTs, endTs]`.
    public func fetchTranscriptLines(
        sessionKey: String,
        startTs: Int64? = nil,
        endTs: Int64? = nil,
        limit: Int = 240
    ) throws -> [TimelineTranscriptLine] {
        try db.dbPool.read { db in
            var sql = """
                SELECT seq, ts, kind, is_error, tool_name, substr(COALESCE(text, ''), 1, 240) AS snippet
                FROM events
                WHERE session_key = ? AND active = 1
                """
            var args: [DatabaseValueConvertible] = [sessionKey]
            if let startTs {
                sql += " AND ts >= ?"
                args.append(startTs)
            }
            if let endTs {
                sql += " AND ts <= ?"
                args.append(endTs)
            }
            sql += " ORDER BY ts ASC, seq ASC LIMIT ?"
            args.append(limit)

            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
            return rows.map { row in
                let kind: String = row["kind"]
                let isErr: Int? = row["is_error"]
                let toolName: String? = row["tool_name"]
                let snippet: String = row["snippet"]
                let cat = TimelineEventCategory.classify(kind: kind, isError: isErr)
                let cleaned = snippet
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let labelText: String
                if !cleaned.isEmpty {
                    labelText = cleaned
                } else if let toolName, !toolName.isEmpty {
                    labelText = "[\(toolName)]"
                } else {
                    labelText = "[\(cat.label)]"
                }
                return TimelineTranscriptLine(
                    seq: row["seq"],
                    ts: row["ts"],
                    category: cat,
                    toolName: toolName,
                    text: labelText
                )
            }
        }
    }
}
