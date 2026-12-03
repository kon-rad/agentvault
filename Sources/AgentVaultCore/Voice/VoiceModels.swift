import Foundation
import GRDB

// MARK: - Voice Command Schema

public enum VoiceTabTarget: String, Codable, CaseIterable, Sendable {
    case overview
    case timeline
    case embeddingSpace = "embedding-space"
    case sessions
    case transcripts
    case search
    case settings

    public static func parse(_ raw: String) -> VoiceTabTarget? {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "overview", "dashboard", "home": return .overview
        case "timeline", "3d", "3d timeline": return .timeline
        case "embedding-space", "embedding_space", "embeddings", "embedding space", "map": return .embeddingSpace
        case "sessions", "list": return .sessions
        case "transcripts", "chat", "transcript": return .transcripts
        case "search": return .search
        case "settings", "preferences": return .settings
        default: return nil
        }
    }
}

public enum VoiceOperation: Equatable, Sendable, Codable {
    case navigateTab(tab: VoiceTabTarget)
    case setGlobalHarness(harness: String)
    case syncNow
    case resetFilters(scope: String)
    case dashboardSetRange(range: String)
    case timelineSetPreset(preset: String)
    case timelineSetCustomRange(startIso: String, endIso: String)
    case timelineSetHarnesses(harnesses: [String])
    case timelineSetCategories(categories: [String])
    case timelineSetSubagents(enabled: Bool)
    case timelinePlayback(action: String, speed: Double?, autoSkipIdle: Bool?)
    case timelineCamera(action: String)
    case timelineHandControl(enabled: Bool)
    case sessionsSetFilters(
        harness: String?,
        machine: String?,
        project: String?,
        model: String?,
        range: String?,
        errorsOnly: Bool?,
        includeSubagents: Bool?,
        sort: String?
    )
    case sessionsOpen(which: String?, sessionKey: String?)
    case searchRun(
        query: String,
        mode: String?,
        harness: String?,
        project: String?,
        kind: String?,
        range: String?
    )
    case spatialMode(action: String)
    case spatialScene(scene: String)
    case spatialTransform(action: String)
    case noop

    public var opName: String {
        switch self {
        case .navigateTab: return "navigate_tab"
        case .setGlobalHarness: return "set_global_harness"
        case .syncNow: return "sync_now"
        case .resetFilters: return "reset_filters"
        case .dashboardSetRange: return "dashboard_set_range"
        case .timelineSetPreset: return "timeline_set_preset"
        case .timelineSetCustomRange: return "timeline_set_custom_range"
        case .timelineSetHarnesses: return "timeline_set_harnesses"
        case .timelineSetCategories: return "timeline_set_categories"
        case .timelineSetSubagents: return "timeline_set_subagents"
        case .timelinePlayback: return "timeline_playback"
        case .timelineCamera: return "timeline_camera"
        case .timelineHandControl: return "timeline_hand_control"
        case .sessionsSetFilters: return "sessions_set_filters"
        case .sessionsOpen: return "sessions_open"
        case .searchRun: return "search_run"
        case .spatialMode: return "spatial_mode"
        case .spatialScene: return "spatial_scene"
        case .spatialTransform: return "spatial_transform"
        case .noop: return "noop"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case op
        case tab
        case harness
        case harnesses
        case scope
        case range
        case preset
        case startIso = "start_iso"
        case endIso = "end_iso"
        case categories
        case enabled
        case action
        case speed
        case autoSkipIdle = "auto_skip_idle"
        case machine
        case project
        case model
        case errorsOnly = "errors_only"
        case includeSubagents = "include_subagents"
        case sort
        case which
        case sessionKey = "session_key"
        case query
        case mode
        case kind
        case scene
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let op = try c.decode(String.self, forKey: .op).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch op {
        case "navigate_tab":
            let rawTab = try c.decode(String.self, forKey: .tab)
            guard let tab = VoiceTabTarget.parse(rawTab) else {
                throw DecodingError.dataCorruptedError(forKey: .tab, in: c, debugDescription: "Unknown tab: \(rawTab)")
            }
            self = .navigateTab(tab: tab)

        case "set_global_harness":
            let harness = try c.decode(String.self, forKey: .harness)
            self = .setGlobalHarness(harness: harness)

        case "sync_now":
            self = .syncNow

        case "reset_filters":
            let scope = try c.decodeIfPresent(String.self, forKey: .scope) ?? "all"
            self = .resetFilters(scope: scope)

        case "dashboard_set_range":
            let range = try c.decode(String.self, forKey: .range)
            self = .dashboardSetRange(range: range)

        case "timeline_set_preset":
            let preset = try c.decode(String.self, forKey: .preset)
            self = .timelineSetPreset(preset: preset)

        case "timeline_set_custom_range":
            let startIso = try c.decode(String.self, forKey: .startIso)
            let endIso = try c.decode(String.self, forKey: .endIso)
            self = .timelineSetCustomRange(startIso: startIso, endIso: endIso)

        case "timeline_set_harnesses":
            let harnesses = try c.decodeIfPresent([String].self, forKey: .harnesses) ?? []
            self = .timelineSetHarnesses(harnesses: harnesses)

        case "timeline_set_categories":
            let categories = try c.decodeIfPresent([String].self, forKey: .categories) ?? []
            self = .timelineSetCategories(categories: categories)

        case "timeline_set_subagents":
            let enabled = try c.decode(Bool.self, forKey: .enabled)
            self = .timelineSetSubagents(enabled: enabled)

        case "timeline_playback":
            let action = try c.decode(String.self, forKey: .action)
            let speed = try c.decodeIfPresent(Double.self, forKey: .speed)
            let autoSkip = try c.decodeIfPresent(Bool.self, forKey: .autoSkipIdle)
            self = .timelinePlayback(action: action, speed: speed, autoSkipIdle: autoSkip)

        case "timeline_camera":
            let action = try c.decode(String.self, forKey: .action)
            self = .timelineCamera(action: action)

        case "timeline_hand_control":
            let enabled = try c.decode(Bool.self, forKey: .enabled)
            self = .timelineHandControl(enabled: enabled)

        case "sessions_set_filters":
            self = .sessionsSetFilters(
                harness: try c.decodeIfPresent(String.self, forKey: .harness),
                machine: try c.decodeIfPresent(String.self, forKey: .machine),
                project: try c.decodeIfPresent(String.self, forKey: .project),
                model: try c.decodeIfPresent(String.self, forKey: .model),
                range: try c.decodeIfPresent(String.self, forKey: .range),
                errorsOnly: try c.decodeIfPresent(Bool.self, forKey: .errorsOnly),
                includeSubagents: try c.decodeIfPresent(Bool.self, forKey: .includeSubagents),
                sort: try c.decodeIfPresent(String.self, forKey: .sort)
            )

        case "sessions_open":
            self = .sessionsOpen(
                which: try c.decodeIfPresent(String.self, forKey: .which),
                sessionKey: try c.decodeIfPresent(String.self, forKey: .sessionKey)
            )

        case "search_run":
            let query = try c.decode(String.self, forKey: .query)
            self = .searchRun(
                query: query,
                mode: try c.decodeIfPresent(String.self, forKey: .mode),
                harness: try c.decodeIfPresent(String.self, forKey: .harness),
                project: try c.decodeIfPresent(String.self, forKey: .project),
                kind: try c.decodeIfPresent(String.self, forKey: .kind),
                range: try c.decodeIfPresent(String.self, forKey: .range)
            )

        case "spatial_mode":
            let action = try c.decode(String.self, forKey: .action)
            self = .spatialMode(action: action)

        case "spatial_scene":
            let scene = try c.decode(String.self, forKey: .scene)
            self = .spatialScene(scene: scene)

        case "spatial_transform":
            let action = try c.decode(String.self, forKey: .action)
            self = .spatialTransform(action: action)

        case "noop":
            self = .noop

        default:
            throw DecodingError.dataCorruptedError(forKey: .op, in: c, debugDescription: "Unknown op: \(op)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(opName, forKey: .op)
        switch self {
        case .navigateTab(let tab):
            try c.encode(tab.rawValue, forKey: .tab)
        case .setGlobalHarness(let harness):
            try c.encode(harness, forKey: .harness)
        case .syncNow:
            break
        case .resetFilters(let scope):
            try c.encode(scope, forKey: .scope)
        case .dashboardSetRange(let range):
            try c.encode(range, forKey: .range)
        case .timelineSetPreset(let preset):
            try c.encode(preset, forKey: .preset)
        case .timelineSetCustomRange(let startIso, let endIso):
            try c.encode(startIso, forKey: .startIso)
            try c.encode(endIso, forKey: .endIso)
        case .timelineSetHarnesses(let harnesses):
            try c.encode(harnesses, forKey: .harnesses)
        case .timelineSetCategories(let categories):
            try c.encode(categories, forKey: .categories)
        case .timelineSetSubagents(let enabled):
            try c.encode(enabled, forKey: .enabled)
        case .timelinePlayback(let action, let speed, let autoSkipIdle):
            try c.encode(action, forKey: .action)
            try c.encodeIfPresent(speed, forKey: .speed)
            try c.encodeIfPresent(autoSkipIdle, forKey: .autoSkipIdle)
        case .timelineCamera(let action):
            try c.encode(action, forKey: .action)
        case .timelineHandControl(let enabled):
            try c.encode(enabled, forKey: .enabled)
        case .sessionsSetFilters(let harness, let machine, let project, let model, let range, let errorsOnly, let includeSubagents, let sort):
            try c.encodeIfPresent(harness, forKey: .harness)
            try c.encodeIfPresent(machine, forKey: .machine)
            try c.encodeIfPresent(project, forKey: .project)
            try c.encodeIfPresent(model, forKey: .model)
            try c.encodeIfPresent(range, forKey: .range)
            try c.encodeIfPresent(errorsOnly, forKey: .errorsOnly)
            try c.encodeIfPresent(includeSubagents, forKey: .includeSubagents)
            try c.encodeIfPresent(sort, forKey: .sort)
        case .sessionsOpen(let which, let sessionKey):
            try c.encodeIfPresent(which, forKey: .which)
            try c.encodeIfPresent(sessionKey, forKey: .sessionKey)
        case .searchRun(let query, let mode, let harness, let project, let kind, let range):
            try c.encode(query, forKey: .query)
            try c.encodeIfPresent(mode, forKey: .mode)
            try c.encodeIfPresent(harness, forKey: .harness)
            try c.encodeIfPresent(project, forKey: .project)
            try c.encodeIfPresent(kind, forKey: .kind)
            try c.encodeIfPresent(range, forKey: .range)
        case .spatialMode(let action):
            try c.encode(action, forKey: .action)
        case .spatialScene(let scene):
            try c.encode(scene, forKey: .scene)
        case .spatialTransform(let action):
            try c.encode(action, forKey: .action)
        case .noop:
            break
        }
    }
}

public struct VoiceCommandResponse: Codable, Equatable, Sendable {
    public var commands: [VoiceOperation]
    public var summary: String
    public var confidence: Double
    public var clarification: String?

    public init(
        commands: [VoiceOperation],
        summary: String,
        confidence: Double = 1.0,
        clarification: String? = nil
    ) {
        self.commands = commands
        self.summary = summary
        self.confidence = confidence
        self.clarification = clarification
    }

    private enum CodingKeys: String, CodingKey {
        case commands, summary, confidence, clarification
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        commands = try c.decodeIfPresent([VoiceOperation].self, forKey: .commands) ?? []
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        confidence = try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 0.8
        clarification = try c.decodeIfPresent(String.self, forKey: .clarification)
    }
}

// MARK: - Live UI Phase

public enum VoiceSessionPhase: Equatable, Sendable {
    case idle
    case recording(level: Float, partial: String)
    case transcribing
    case thinking(transcript: String)
    case applied(summary: String, opsCount: Int, interactionId: String, rawJson: String?)
    case clarification(message: String, transcript: String?)
    case failed(error: String)

    public var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    /// Processing excludes passive listening, unlike the broader busy/interaction lock.
    public var isProcessing: Bool {
        switch self {
        case .transcribing, .thinking: return true
        default: return false
        }
    }

    public var isBusy: Bool {
        switch self {
        case .recording, .transcribing, .thinking: return true
        default: return false
        }
    }
}

// MARK: - Live App Context Snapshot for Prompt Injection

public struct VoiceContextSnapshot: Codable, Equatable, Sendable {
    public var currentTimeIso: String
    public var activeTab: String
    public var availableHarnesses: [String]
    public var availableMachines: [String]
    public var machineDisplayNames: [String: String]
    public var availableProjects: [String]
    public var availableModels: [String]

    public init(
        currentTimeIso: String = ISO8601DateFormatter().string(from: Date()),
        activeTab: String = "overview",
        availableHarnesses: [String] = HarnessKind.allCases.map(\.rawValue),
        availableMachines: [String] = [],
        machineDisplayNames: [String: String] = [:],
        availableProjects: [String] = [],
        availableModels: [String] = []
    ) {
        self.currentTimeIso = currentTimeIso
        self.activeTab = activeTab
        self.availableHarnesses = availableHarnesses
        self.availableMachines = availableMachines
        self.machineDisplayNames = machineDisplayNames
        self.availableProjects = availableProjects
        self.availableModels = availableModels
    }
}

// MARK: - Local Model Discovery Result

public struct DiscoveredLLMModel: Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var sizeBytes: Int64?
    public var provider: VoiceLLMProviderKind

    public init(id: String, name: String, sizeBytes: Int64? = nil, provider: VoiceLLMProviderKind) {
        self.id = id
        self.name = name
        self.sizeBytes = sizeBytes
        self.provider = provider
    }

    public var displayLabel: String {
        if let bytes = sizeBytes, bytes > 0 {
            let gb = Double(bytes) / 1_073_741_824.0
            if gb >= 1.0 {
                return String(format: "%@ (%.1f GB)", name, gb)
            } else {
                let mb = Double(bytes) / 1_048_576.0
                return String(format: "%@ (%.0f MB)", name, mb)
            }
        }
        return name
    }
}

// MARK: - SQLite Audit Record (`voice_interactions`)

public enum VoiceInteractionStatus: String, Codable, Sendable {
    case applied
    case clarification
    case noOp = "no_op"
    case parseError = "parse_error"
    case llmError = "llm_error"
    case sttError = "stt_error"
    case undone
}

public struct VoiceInteractionRecord: Codable, FetchableRecord, PersistableRecord, Identifiable, Equatable, Sendable {
    public static let databaseTableName = "voice_interactions"

    public var id: String
    public var createdAt: Int64
    public var activeTab: String
    public var audioDurationMs: Int
    public var sttEngine: String
    public var sttModel: String?
    public var sttLatencyMs: Int
    public var rawTranscript: String
    public var correctedTranscript: String
    public var llmProvider: String
    public var llmModel: String
    public var llmEndpoint: String
    public var llmLatencyMs: Int
    public var rawLlmJson: String?
    public var parsedCommandsJson: String?
    public var executionStatus: String
    public var appliedSummary: String?
    public var errorMessage: String?

    public enum CodingKeys: String, CodingKey {
        case id
        case createdAt = "created_at"
        case activeTab = "active_tab"
        case audioDurationMs = "audio_duration_ms"
        case sttEngine = "stt_engine"
        case sttModel = "stt_model"
        case sttLatencyMs = "stt_latency_ms"
        case rawTranscript = "raw_transcript"
        case correctedTranscript = "corrected_transcript"
        case llmProvider = "llm_provider"
        case llmModel = "llm_model"
        case llmEndpoint = "llm_endpoint"
        case llmLatencyMs = "llm_latency_ms"
        case rawLlmJson = "raw_llm_json"
        case parsedCommandsJson = "parsed_commands_json"
        case executionStatus = "execution_status"
        case appliedSummary = "applied_summary"
        case errorMessage = "error_message"
    }

    public init(
        id: String = UUID().uuidString,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970),
        activeTab: String,
        audioDurationMs: Int = 0,
        sttEngine: String,
        sttModel: String? = nil,
        sttLatencyMs: Int = 0,
        rawTranscript: String,
        correctedTranscript: String,
        llmProvider: String,
        llmModel: String,
        llmEndpoint: String,
        llmLatencyMs: Int = 0,
        rawLlmJson: String? = nil,
        parsedCommandsJson: String? = nil,
        executionStatus: VoiceInteractionStatus,
        appliedSummary: String? = nil,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.activeTab = activeTab
        self.audioDurationMs = audioDurationMs
        self.sttEngine = sttEngine
        self.sttModel = sttModel
        self.sttLatencyMs = sttLatencyMs
        self.rawTranscript = rawTranscript
        self.correctedTranscript = correctedTranscript
        self.llmProvider = llmProvider
        self.llmModel = llmModel
        self.llmEndpoint = llmEndpoint
        self.llmLatencyMs = llmLatencyMs
        self.rawLlmJson = rawLlmJson
        self.parsedCommandsJson = parsedCommandsJson
        self.executionStatus = executionStatus.rawValue
        self.appliedSummary = appliedSummary
        self.errorMessage = errorMessage
    }
}
