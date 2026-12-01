import Foundation
import GRDB

public struct HermesAdapter: SourceAdapter {
    public let harness: HarnessKind = .hermes
    private let rootPath: String

    public init(rootPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(".hermes")) {
        self.rootPath = rootPath
    }

    public func discover() -> [DiscoveredSource] {
        var paths: [String] = []
        let mainDB = (rootPath as NSString).appendingPathComponent("state.db")
        if FileManager.default.fileExists(atPath: mainDB) {
            paths.append(mainDB)
        }
        let profilesDir = (rootPath as NSString).appendingPathComponent("profiles")
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: profilesDir) {
            for entry in entries {
                let pDB = ((profilesDir as NSString).appendingPathComponent(entry) as NSString).appendingPathComponent("state.db")
                if FileManager.default.fileExists(atPath: pDB) {
                    paths.append(pDB)
                }
            }
        }
        return paths.map { DiscoveredSource(harness: .hermes, path: $0, fingerprint: AdapterHelpers.fileFingerprint(path: $0)) }
    }

    public func read(source: DiscoveredSource, fromCursor: String, machineId: String, redactor: Redactor) throws -> ParsedBatch {
        let lastMsgId = Int64(fromCursor) ?? 0
        var config = Configuration()
        config.readonly = true
        let dbQueue = try DatabaseQueue(path: source.path, configuration: config)

        var batch = ParsedBatch(newCursor: fromCursor)
        var maxMsgId = lastMsgId

        try dbQueue.read { db in
            let sessionRows = try Row.fetchAll(db, sql: """
                SELECT id, source, model, title, parent_session_id, started_at, ended_at,
                       input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
                       reasoning_tokens, estimated_cost_usd, actual_cost_usd
                FROM sessions
                ORDER BY started_at DESC
                LIMIT 500
                """)

            for row in sessionRows {
                let nativeId: String = row["id"]
                let sessionKey = "hermes:\(machineId):\(nativeId)"
                let parentId: String? = row["parent_session_id"]
                let parentKey = parentId.map { "hermes:\(machineId):\($0)" }
                let startedAt = Int64((row["started_at"] as Double?) ?? Date().timeIntervalSince1970)
                let endedAt = (row["ended_at"] as Double?).map { Int64($0) }
                let rawTitle: String? = row["title"]
                let title = rawTitle.map { redactor.redact($0).text }
                let cost: Double? = row["actual_cost_usd"] ?? row["estimated_cost_usd"]

                batch.sessions.append(SessionRecord(
                    key: sessionKey,
                    harness: HarnessKind.hermes.rawValue,
                    machine: machineId,
                    nativeId: nativeId,
                    parentKey: parentKey,
                    parentKind: parentKey != nil ? "continuation" : nil,
                    title: title,
                    model: row["model"],
                    startedAt: startedAt,
                    endedAt: endedAt,
                    inputTokens: row["input_tokens"] ?? 0,
                    outputTokens: row["output_tokens"] ?? 0,
                    cacheReadTokens: row["cache_read_tokens"] ?? 0,
                    cacheWriteTokens: row["cache_write_tokens"] ?? 0,
                    reasoningTokens: row["reasoning_tokens"] ?? 0,
                    costReportedUsd: cost
                ))
            }

            let msgRows = try Row.fetchAll(db, sql: """
                SELECT id, session_id, role, content, reasoning, tool_name, tool_calls, timestamp, active
                FROM messages
                WHERE id > ?
                ORDER BY id ASC
                LIMIT 5000
                """, arguments: [lastMsgId])

            for (idx, row) in msgRows.enumerated() {
                let msgId: Int64 = row["id"]
                maxMsgId = max(maxMsgId, msgId)
                let sessionId: String = row["session_id"]
                let sessionKey = "hermes:\(machineId):\(sessionId)"
                let role: String = row["role"] ?? "assistant"
                let ts = Int64((row["timestamp"] as Double?) ?? Date().timeIntervalSince1970)
                let isActive: Int = (row["active"] as Int?) ?? 1

                let kind: String
                switch role {
                case "user": kind = EventKind.user.rawValue
                case "tool": kind = EventKind.toolResult.rawValue
                case "system": kind = EventKind.system.rawValue
                default: kind = EventKind.assistant.rawValue
                }

                if let content: String = row["content"], !content.isEmpty {
                    let red = redactor.redact(content)
                    let (inline, bodyZ) = AdapterHelpers.splitTextAndBody(red.text)
                    batch.events.append(EventRecord(
                        key: "\(sessionKey):m:\(msgId)",
                        sessionKey: sessionKey,
                        seq: idx,
                        ts: ts,
                        kind: kind,
                        text: inline,
                        bodyZ: bodyZ,
                        toolName: row["tool_name"],
                        active: isActive,
                        redactions: red.count,
                        nativeType: role
                    ))
                }
                if let reasoning: String = row["reasoning"], !reasoning.isEmpty {
                    let red = redactor.redact(reasoning)
                    let (inline, bodyZ) = AdapterHelpers.splitTextAndBody(red.text)
                    batch.events.append(EventRecord(
                        key: "\(sessionKey):r:\(msgId)",
                        sessionKey: sessionKey,
                        seq: idx,
                        ts: ts,
                        kind: EventKind.thinking.rawValue,
                        text: inline,
                        bodyZ: bodyZ,
                        active: isActive,
                        redactions: red.count,
                        nativeType: "reasoning"
                    ))
                }
            }
        }

        batch.newCursor = String(maxMsgId)
        return batch
    }
}
