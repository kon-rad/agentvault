import Foundation
import GRDB

public enum ChatFilterMode: String, CaseIterable, Identifiable, Sendable {
    case proseOnly = "Prose only"
    case proseAndTools = "Prose + tools"
    case everything = "Everything"

    public var id: String { rawValue }

    public var allowedKinds: [String] {
        switch self {
        case .proseOnly:
            return ["user", "assistant"]
        case .proseAndTools:
            return ["user", "assistant", "tool_call", "tool_result"]
        case .everything:
            return ["user", "assistant", "thinking", "tool_call", "tool_result", "system", "meta", "unknown"]
        }
    }
}

public struct LightweightEvent: Identifiable, Sendable, Hashable {
    public let id: Int64
    public let key: String
    public let sessionKey: String
    public let parentKey: String?
    public let seq: Int
    public let ts: Int64
    public let kind: String
    public let model: String?
    public let text: String
    public let hasBodyZ: Bool
    public let hasRawJson: Bool
    public let toolName: String?
    public let callId: String?
    public let isError: Bool
    public let onActiveBranch: Bool
    public let active: Bool
    public let redactions: Int
    public let nativeType: String?
}

public struct EventMinimapMarker: Identifiable, Sendable, Hashable {
    public let id: Int64
    public let seq: Int
    public let kind: String
    public let isError: Bool
}

public struct SessionDetailMetadata: Sendable {
    public let session: SessionRecord
    public let sourcePath: String?
    public let cost: CostBreakdown
    public let totalEventCount: Int
    public let hasOffBranchEvents: Bool
    public let childSessions: [SessionRecord]
    public let parentSession: SessionRecord?
    public let minimap: [EventMinimapMarker]
}

public final class SessionDetailStore: Sendable {
    private let db: VaultDatabase
    private let prices: PriceCatalog

    public init(db: VaultDatabase, prices: PriceCatalog = PriceCatalog.load()) {
        self.db = db
        self.prices = prices
    }

    public func loadSessionMetadata(
        sessionKey: String,
        filterMode: ChatFilterMode = .everything,
        activeBranchOnly: Bool = true
    ) throws -> SessionDetailMetadata? {
        try db.dbPool.read { db in
            guard let session = try SessionRecord.filter(Column("key") == sessionKey).fetchOne(db) else {
                return nil
            }

            let sourcePath: String?
            if let sid = session.sourceId {
                sourcePath = try String.fetchOne(db, sql: "SELECT path FROM sources WHERE id = ?", arguments: [sid])
            } else {
                sourcePath = nil
            }

            let totalEventCount: Int = try Int.fetchOne(
                db,
                sql: "SELECT count(*) FROM events WHERE session_key = ?",
                arguments: [sessionKey]
            ) ?? 0

            let offBranchCount: Int = try Int.fetchOne(
                db,
                sql: "SELECT count(*) FROM events WHERE session_key = ? AND on_active_branch = 0",
                arguments: [sessionKey]
            ) ?? 0

            let childSessions = try SessionRecord
                .filter(Column("parent_key") == sessionKey)
                .order(Column("started_at").asc)
                .fetchAll(db)

            let parentSession: SessionRecord?
            if let pk = session.parentKey {
                parentSession = try SessionRecord.filter(Column("key") == pk).fetchOne(db)
            } else {
                parentSession = nil
            }

            // Compute session cost from usage rows, falling back to session totals
            let usageRows = try Row.fetchAll(db, sql: """
                SELECT model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens
                FROM usage WHERE session_key = ?
                """, arguments: [sessionKey])

            var pricedUsd = 0.0
            var unpricedTokens = 0
            var unpricedModels = Set<String>()

            if !usageRows.isEmpty {
                for r in usageRows {
                    let m: String? = r["model"]
                    let calc = prices.calculate(
                        model: m,
                        input: r["input_tokens"] ?? 0,
                        output: r["output_tokens"] ?? 0,
                        cacheRead: r["cache_read_tokens"] ?? 0,
                        cacheWrite: r["cache_write_tokens"] ?? 0,
                        reasoning: r["reasoning_tokens"] ?? 0
                    )
                    if let usd = calc.usd {
                        pricedUsd += usd
                    } else if calc.totalTokens > 0 {
                        unpricedTokens += calc.totalTokens
                        unpricedModels.insert(m ?? "unknown")
                    }
                }
            } else if session.totalTokens > 0 {
                let calc = prices.calculate(
                    model: session.model,
                    input: session.inputTokens,
                    output: session.outputTokens,
                    cacheRead: session.cacheReadTokens,
                    cacheWrite: session.cacheWriteTokens,
                    reasoning: session.reasoningTokens
                )
                if let usd = calc.usd {
                    pricedUsd += usd
                } else {
                    unpricedTokens += calc.totalTokens
                    unpricedModels.insert(session.model ?? "unknown")
                }
            }

            let cost = CostBreakdown(
                pricedUsd: pricedUsd,
                unpricedTokens: unpricedTokens,
                unpricedModels: unpricedModels.sorted()
            )

            // Lightweight minimap index
            let kindsPlaceholders = filterMode.allowedKinds.map { _ in "?" }.joined(separator: ",")
            var mapSQL = """
                SELECT id, seq, kind, COALESCE(is_error, 0) AS is_err
                FROM events
                WHERE session_key = ? AND kind IN (\(kindsPlaceholders))
                """
            let args: [DatabaseValueConvertible] = [sessionKey] + filterMode.allowedKinds
            if activeBranchOnly {
                mapSQL += " AND on_active_branch = 1"
            }
            mapSQL += " ORDER BY seq ASC, id ASC"

            let minimap: [EventMinimapMarker] = try Row.fetchAll(db, sql: mapSQL, arguments: StatementArguments(args)).map { r in
                EventMinimapMarker(
                    id: r["id"],
                    seq: r["seq"],
                    kind: r["kind"],
                    isError: (r["is_err"] as Int? ?? 0) != 0
                )
            }

            return SessionDetailMetadata(
                session: session,
                sourcePath: sourcePath,
                cost: cost,
                totalEventCount: totalEventCount,
                hasOffBranchEvents: offBranchCount > 0,
                childSessions: childSessions,
                parentSession: parentSession,
                minimap: minimap
            )
        }
    }

    /// Loads a page of lightweight events (excluding body_z & raw_json blobs for smooth 5,000+ event scrolling).
    public func loadEventsPage(
        sessionKey: String,
        filterMode: ChatFilterMode,
        activeBranchOnly: Bool,
        offset: Int,
        limit: Int
    ) throws -> [LightweightEvent] {
        try db.dbPool.read { db in
            let kindsPlaceholders = filterMode.allowedKinds.map { _ in "?" }.joined(separator: ",")
            var sql = """
                SELECT id, key, session_key, parent_key, seq, ts, kind, model,
                       COALESCE(text, '') AS text,
                       (body_z IS NOT NULL) AS has_body_z,
                       (raw_json IS NOT NULL AND raw_json != '') AS has_raw_json,
                       tool_name, call_id, COALESCE(is_error, 0) AS is_err,
                       on_active_branch, active, redactions, native_type
                FROM events
                WHERE session_key = ? AND kind IN (\(kindsPlaceholders))
                """
            var args: [DatabaseValueConvertible] = [sessionKey] + filterMode.allowedKinds
            if activeBranchOnly {
                sql += " AND on_active_branch = 1"
            }
            sql += " ORDER BY seq ASC, id ASC LIMIT ? OFFSET ?"
            args.append(limit)
            args.append(offset)

            return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)).map { r in
                LightweightEvent(
                    id: r["id"],
                    key: r["key"],
                    sessionKey: r["session_key"],
                    parentKey: r["parent_key"],
                    seq: r["seq"],
                    ts: r["ts"],
                    kind: r["kind"],
                    model: r["model"],
                    text: r["text"] ?? "",
                    hasBodyZ: (r["has_body_z"] as Int? ?? 0) != 0,
                    hasRawJson: (r["has_raw_json"] as Int? ?? 0) != 0,
                    toolName: r["tool_name"],
                    callId: r["call_id"],
                    isError: (r["is_err"] as Int? ?? 0) != 0,
                    onActiveBranch: (r["on_active_branch"] as Int? ?? 1) != 0,
                    active: (r["active"] as Int? ?? 1) != 0,
                    redactions: r["redactions"] ?? 0,
                    nativeType: r["native_type"]
                )
            }
        }
    }

    /// Lazily loads and decompresses `body_z` for a single event (> 64 KB payloads).
    public func loadFullBody(eventId: Int64) throws -> String? {
        try db.dbPool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT text, body_z FROM events WHERE id = ?", arguments: [eventId]) else {
                return nil
            }
            if let blob: Data = row["body_z"], let decompressed = AdapterHelpers.decompressBody(blob) {
                return decompressed
            }
            return row["text"]
        }
    }

    /// Lazily loads `raw_json` for a single event.
    public func loadRawJson(eventId: Int64) throws -> String? {
        try db.dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT raw_json FROM events WHERE id = ?", arguments: [eventId])
        }
    }

    public static func resumeCommand(for session: SessionRecord) -> String {
        switch session.harness {
        case HarnessKind.claudeCode.rawValue:
            return "claude --resume \(session.nativeId)"
        case HarnessKind.codex.rawValue:
            return "codex resume \(session.nativeId)"
        case HarnessKind.hermes.rawValue:
            return "hermes --resume \(session.nativeId)"
        case HarnessKind.piAgent.rawValue:
            return "pi --session \(session.nativeId)"
        case HarnessKind.antigravity.rawValue:
            return "agy --conversation \(session.nativeId)"
        default:
            return "# \(session.harness): \(session.nativeId)"
        }
    }
}
