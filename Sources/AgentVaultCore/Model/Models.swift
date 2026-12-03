import Foundation
import GRDB

public enum HarnessKind: String, Codable, CaseIterable, Sendable {
    case claudeCode = "claude-code"
    case codex = "codex"
    case hermes = "hermes"
    case piAgent = "pi-agent"
    case antigravity = "agy"

    public var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .hermes: return "Hermes"
        case .piAgent: return "pi"
        case .antigravity: return "Antigravity"
        }
    }
}

public enum EventKind: String, Codable, CaseIterable, Sendable {
    case user
    case assistant
    case thinking
    case toolCall = "tool_call"
    case toolResult = "tool_result"
    case system
    case meta
    case unknown
}

public struct SourceRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "sources"
    public var id: Int64?
    public var harness: String
    public var path: String
    public var fingerprint: String
    public var cursor: String
    public var status: String
    public var lastError: String?
    public var lastIngestedAt: Int64?

    enum CodingKeys: String, CodingKey {
        case id, harness, path, fingerprint, cursor, status
        case lastError = "last_error"
        case lastIngestedAt = "last_ingested_at"
    }

    public init(
        id: Int64? = nil,
        harness: String,
        path: String,
        fingerprint: String,
        cursor: String,
        status: String = "ok",
        lastError: String? = nil,
        lastIngestedAt: Int64? = nil
    ) {
        self.id = id
        self.harness = harness
        self.path = path
        self.fingerprint = fingerprint
        self.cursor = cursor
        self.status = status
        self.lastError = lastError
        self.lastIngestedAt = lastIngestedAt
    }
}

public struct SessionRecord: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable, Hashable {
    public static let databaseTableName = "sessions"
    public var id: String { key }
    public var key: String
    public var harness: String
    public var machine: String
    public var nativeId: String
    public var sourceId: Int64?
    public var parentKey: String?
    public var parentKind: String?
    public var profile: String?
    public var title: String?
    public var firstPrompt: String?
    public var cwd: String?
    public var projectRoot: String?
    public var gitBranch: String?
    public var model: String?
    public var harnessVersion: String?
    public var startedAt: Int64
    public var endedAt: Int64?
    public var eventCount: Int
    public var toolCallCount: Int
    public var toolErrorCount: Int
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheReadTokens: Int
    public var cacheWriteTokens: Int
    public var reasoningTokens: Int
    public var costReportedUsd: Double?
    public var metaJson: String?

    enum CodingKeys: String, CodingKey {
        case key, harness, machine, profile, title, cwd, model
        case nativeId = "native_id"
        case sourceId = "source_id"
        case parentKey = "parent_key"
        case parentKind = "parent_kind"
        case firstPrompt = "first_prompt"
        case projectRoot = "project_root"
        case gitBranch = "git_branch"
        case harnessVersion = "harness_version"
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case eventCount = "event_count"
        case toolCallCount = "tool_call_count"
        case toolErrorCount = "tool_error_count"
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case cacheReadTokens = "cache_read_tokens"
        case cacheWriteTokens = "cache_write_tokens"
        case reasoningTokens = "reasoning_tokens"
        case costReportedUsd = "cost_reported_usd"
        case metaJson = "meta_json"
    }

    public init(
        key: String,
        harness: String,
        machine: String,
        nativeId: String,
        sourceId: Int64? = nil,
        parentKey: String? = nil,
        parentKind: String? = nil,
        profile: String? = nil,
        title: String? = nil,
        firstPrompt: String? = nil,
        cwd: String? = nil,
        projectRoot: String? = nil,
        gitBranch: String? = nil,
        model: String? = nil,
        harnessVersion: String? = nil,
        startedAt: Int64,
        endedAt: Int64? = nil,
        eventCount: Int = 0,
        toolCallCount: Int = 0,
        toolErrorCount: Int = 0,
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cacheReadTokens: Int = 0,
        cacheWriteTokens: Int = 0,
        reasoningTokens: Int = 0,
        costReportedUsd: Double? = nil,
        metaJson: String? = nil
    ) {
        self.key = key
        self.harness = harness
        self.machine = machine
        self.nativeId = nativeId
        self.sourceId = sourceId
        self.parentKey = parentKey
        self.parentKind = parentKind
        self.profile = profile
        self.title = title
        self.firstPrompt = firstPrompt
        self.cwd = cwd
        self.projectRoot = projectRoot
        self.gitBranch = gitBranch
        self.model = model
        self.harnessVersion = harnessVersion
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.eventCount = eventCount
        self.toolCallCount = toolCallCount
        self.toolErrorCount = toolErrorCount
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
        self.costReportedUsd = costReportedUsd
        self.metaJson = metaJson
    }

    public var totalTokens: Int {
        inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens + reasoningTokens
    }

    public var displayTitle: String {
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        if let firstPrompt, !firstPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(firstPrompt.prefix(80))
        }
        return nativeId
    }
}

public struct EventRecord: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    public static let databaseTableName = "events"
    public var id: Int64?
    public var key: String
    public var sessionKey: String
    public var parentKey: String?
    public var seq: Int
    public var ts: Int64
    public var kind: String
    public var model: String?
    public var text: String?
    public var bodyZ: Data?
    public var toolName: String?
    public var callId: String?
    public var isError: Int?
    public var onActiveBranch: Int
    public var active: Int
    public var redactions: Int
    public var rawJson: String?
    public var nativeType: String?

    enum CodingKeys: String, CodingKey {
        case id, key, seq, ts, kind, model, text, active, redactions
        case sessionKey = "session_key"
        case parentKey = "parent_key"
        case bodyZ = "body_z"
        case toolName = "tool_name"
        case callId = "call_id"
        case isError = "is_error"
        case onActiveBranch = "on_active_branch"
        case rawJson = "raw_json"
        case nativeType = "native_type"
    }

    public init(
        id: Int64? = nil,
        key: String,
        sessionKey: String,
        parentKey: String? = nil,
        seq: Int,
        ts: Int64,
        kind: String,
        model: String? = nil,
        text: String? = nil,
        bodyZ: Data? = nil,
        toolName: String? = nil,
        callId: String? = nil,
        isError: Int? = nil,
        onActiveBranch: Int = 1,
        active: Int = 1,
        redactions: Int = 0,
        rawJson: String? = nil,
        nativeType: String? = nil
    ) {
        self.id = id
        self.key = key
        self.sessionKey = sessionKey
        self.parentKey = parentKey
        self.seq = seq
        self.ts = ts
        self.kind = kind
        self.model = model
        self.text = text
        self.bodyZ = bodyZ
        self.toolName = toolName
        self.callId = callId
        self.isError = isError
        self.onActiveBranch = onActiveBranch
        self.active = active
        self.redactions = redactions
        self.rawJson = rawJson
        self.nativeType = nativeType
    }
}

public struct EventEmbeddingRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "event_embeddings"
    public var id: Int64?
    public var eventId: Int64
    public var sessionKey: String
    public var chunkIndex: Int
    public var contentHash: String
    public var model: String
    public var dims: Int
    public var vector: Data
    public var indexedText: String?
    public var createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case id, model, dims, vector
        case eventId = "event_id"
        case sessionKey = "session_key"
        case chunkIndex = "chunk_index"
        case contentHash = "content_hash"
        case indexedText = "indexed_text"
        case createdAt = "created_at"
    }

    public init(
        id: Int64? = nil,
        eventId: Int64,
        sessionKey: String,
        chunkIndex: Int,
        contentHash: String,
        model: String,
        dims: Int,
        vector: Data,
        createdAt: Int64,
        indexedText: String? = nil
    ) {
        self.id = id
        self.eventId = eventId
        self.sessionKey = sessionKey
        self.chunkIndex = chunkIndex
        self.contentHash = contentHash
        self.model = model
        self.dims = dims
        self.vector = vector
        self.createdAt = createdAt
        self.indexedText = indexedText
    }
}

public struct UsageRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "usage"
    public var key: String
    public var sessionKey: String
    public var ts: Int64
    public var model: String?
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheReadTokens: Int
    public var cacheWriteTokens: Int
    public var reasoningTokens: Int

    enum CodingKeys: String, CodingKey {
        case key, ts, model
        case sessionKey = "session_key"
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case cacheReadTokens = "cache_read_tokens"
        case cacheWriteTokens = "cache_write_tokens"
        case reasoningTokens = "reasoning_tokens"
    }

    public init(
        key: String,
        sessionKey: String,
        ts: Int64,
        model: String? = nil,
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cacheReadTokens: Int = 0,
        cacheWriteTokens: Int = 0,
        reasoningTokens: Int = 0
    ) {
        self.key = key
        self.sessionKey = sessionKey
        self.ts = ts
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
    }
}

public struct LimitSnapshotRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "limit_snapshots"
    public var observedAt: Int64
    public var window: String
    public var windowMinutes: Int?
    public var usedPercent: Double?
    public var resetsAt: Int64?
    public var planType: String?

    enum CodingKeys: String, CodingKey {
        case window
        case observedAt = "observed_at"
        case windowMinutes = "window_minutes"
        case usedPercent = "used_percent"
        case resetsAt = "resets_at"
        case planType = "plan_type"
    }
}

public struct IngestIssueRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "ingest_issues"
    public var harness: String
    public var harnessVersion: String
    public var kind: String
    public var nativeType: String
    public var count: Int
    public var lastSeen: Int64

    enum CodingKeys: String, CodingKey {
        case harness, kind, count
        case harnessVersion = "harness_version"
        case nativeType = "native_type"
        case lastSeen = "last_seen"
    }
}

public enum SearchMode: String, Codable, CaseIterable, Sendable {
    case hybrid
    case exact
    case semantic
}

public struct SearchHit: Identifiable, Codable, Sendable {
    public var id: String { "\(sessionKey):\(seq)" }
    public let sessionKey: String
    public let sessionTitle: String
    public let harness: String
    public let projectRoot: String?
    public let eventId: Int64
    public let seq: Int
    public let kind: String
    public let ts: Int64
    public let snippet: String
    public let score: Double
    public let matchSource: String // "hybrid", "exact", "semantic"

    public init(
        sessionKey: String,
        sessionTitle: String,
        harness: String,
        projectRoot: String?,
        eventId: Int64,
        seq: Int,
        kind: String,
        ts: Int64,
        snippet: String,
        score: Double,
        matchSource: String
    ) {
        self.sessionKey = sessionKey
        self.sessionTitle = sessionTitle
        self.harness = harness
        self.projectRoot = projectRoot
        self.eventId = eventId
        self.seq = seq
        self.kind = kind
        self.ts = ts
        self.snippet = snippet
        self.score = score
        self.matchSource = matchSource
    }
}
