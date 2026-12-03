import Foundation
import simd
import AgentVaultCore

/// Visual event categories driving the ribbon flash colors.
public enum TimelineEventCategory: UInt8, CaseIterable, Sendable, Hashable {
    case error = 0
    case toolCall = 1
    case user = 2
    case assistant = 3
    case thinking = 4
    case other = 5

    public var label: String {
        switch self {
        case .error: return "Error"
        case .toolCall: return "Tool Call"
        case .user: return "User"
        case .assistant: return "Agent"
        case .thinking: return "Thinking"
        case .other: return "System"
        }
    }

    /// Linear-friendly bright RGB color for GPU event flashes.
    public var rgb: SIMD3<Float> {
        switch self {
        case .error:     return SIMD3<Float>(0.98, 0.24, 0.24) // Red
        case .toolCall:  return SIMD3<Float>(0.98, 0.84, 0.18) // Yellow
        case .user:      return SIMD3<Float>(0.24, 0.88, 0.46) // Green
        case .assistant: return SIMD3<Float>(0.28, 0.62, 0.99) // Blue
        case .thinking:  return SIMD3<Float>(0.74, 0.42, 0.98) // Purple
        case .other:     return SIMD3<Float>(0.48, 0.52, 0.60) // Slate
        }
    }

    public static func classify(kind: String, isError: Int?) -> TimelineEventCategory {
        if (isError ?? 0) != 0 {
            return .error
        }
        switch kind {
        case EventKind.toolCall.rawValue, EventKind.toolResult.rawValue:
            return .toolCall
        case EventKind.user.rawValue:
            return .user
        case EventKind.assistant.rawValue:
            return .assistant
        case EventKind.thinking.rawValue:
            return .thinking
        default:
            return .other
        }
    }
}

/// Harness border colors matching AgentVaultApp's UIFormat.harnessColor palette.
public enum TimelineHarnessPalette {
    public static func rgb(for harness: String) -> SIMD3<Float> {
        switch harness {
        case HarnessKind.claudeCode.rawValue: return SIMD3<Float>(0.85, 0.45, 0.28)
        case HarnessKind.codex.rawValue:      return SIMD3<Float>(0.18, 0.65, 0.52)
        case HarnessKind.hermes.rawValue:     return SIMD3<Float>(0.48, 0.38, 0.86)
        case HarnessKind.piAgent.rawValue:    return SIMD3<Float>(0.85, 0.62, 0.18)
        case HarnessKind.antigravity.rawValue:return SIMD3<Float>(0.22, 0.56, 0.94)
        default:                              return SIMD3<Float>(0.62, 0.66, 0.72)
        }
    }

    public static func displayName(for harness: String) -> String {
        HarnessKind(rawValue: harness)?.displayName ?? harness
    }
}

/// Lightweight per-event record (no transcript text loaded).
public struct TimelineEvent: Sendable, Hashable {
    public let seq: Int
    public let ts: Int64
    public let category: TimelineEventCategory
    public let textLength: Int
    public let toolName: String?

    public init(seq: Int, ts: Int64, category: TimelineEventCategory, textLength: Int, toolName: String?) {
        self.seq = seq
        self.ts = ts
        self.category = category
        self.textLength = textLength
        self.toolName = toolName
    }
}

/// Complete event text admitted to the bounded spatial Text View layer.
public struct TimelineTextPanel: Identifiable, Sendable {
    public let sessionKey: String
    public let seq: Int
    public let ts: Int64
    public let category: TimelineEventCategory
    public let toolName: String?
    public let text: String

    public var id: String { "\(sessionKey)#\(seq)" }

    public init(sessionKey: String, seq: Int, ts: Int64,
                category: TimelineEventCategory, toolName: String?, text: String) {
        self.sessionKey = sessionKey
        self.seq = seq
        self.ts = ts
        self.category = category
        self.toolName = toolName
        self.text = text
    }
}

/// Lazily fetched transcript line for Tier-2 close-zoom rendering and hover tooltips.
public struct TimelineTranscriptLine: Sendable, Hashable {
    public let seq: Int
    public let ts: Int64
    public let category: TimelineEventCategory
    public let toolName: String?
    public let text: String

    public init(seq: Int, ts: Int64, category: TimelineEventCategory, toolName: String?, text: String) {
        self.seq = seq
        self.ts = ts
        self.category = category
        self.toolName = toolName
        self.text = text
    }
}

/// A session (or contiguous activity segment of a long-lived session) positioned on the 3D timeline.
public struct TimelineSession: Identifiable, Sendable {
    public let id: String
    public let key: String
    public let harness: String
    public let machine: String
    public let title: String
    public let model: String?
    public let parentKey: String?
    public let startedAt: Int64
    public let endedAt: Int64
    public let eventCount: Int
    public let toolErrorCount: Int
    public let events: [TimelineEvent]
    public var laneIndex: Int
    public var zPosition: Float

    public init(
        id: String? = nil,
        key: String,
        harness: String,
        machine: String,
        title: String,
        model: String?,
        parentKey: String?,
        startedAt: Int64,
        endedAt: Int64,
        eventCount: Int,
        toolErrorCount: Int,
        events: [TimelineEvent],
        laneIndex: Int = 0,
        zPosition: Float = 0
    ) {
        self.id = id ?? key
        self.key = key
        self.harness = harness
        self.machine = machine
        self.title = title
        self.model = model
        self.parentKey = parentKey
        self.startedAt = startedAt
        self.endedAt = max(endedAt, startedAt + 1)
        self.eventCount = eventCount
        self.toolErrorCount = toolErrorCount
        self.events = events
        self.laneIndex = laneIndex
        self.zPosition = zPosition
    }
}

/// Z-axis tether connecting a subagent session to its parent session at spawn time.
public struct SubagentTether: Sendable, Hashable {
    public let parentKey: String
    public let childKey: String
    public let spawnTs: Int64
    public let parentZ: Float
    public let childZ: Float
    public let harness: String

    public init(parentKey: String, childKey: String, spawnTs: Int64, parentZ: Float, childZ: Float, harness: String) {
        self.parentKey = parentKey
        self.childKey = childKey
        self.spawnTs = spawnTs
        self.parentZ = parentZ
        self.childZ = childZ
        self.harness = harness
    }
}

/// Immutable snapshot of all geometry data for the selected time window.
public struct TimelineSnapshot: Sendable {
    public let windowStart: Int64
    public let windowEnd: Int64
    public let sessions: [TimelineSession]
    public let tethers: [SubagentTether]
    public let totalEvents: Int
    public let minZ: Float
    public let maxZ: Float

    public static let empty = TimelineSnapshot(
        windowStart: 0,
        windowEnd: 3600,
        sessions: [],
        tethers: [],
        totalEvents: 0,
        minZ: 0,
        maxZ: 0
    )
}

/// Hit-test result when hovering or clicking a ribbon in 3D space.
public struct TimelineSelection: Sendable, Equatable {
    public let sessionKey: String
    public let sessionTitle: String
    public let harness: String
    public let eventSeq: Int?
    public let eventTs: Int64
    public let category: TimelineEventCategory?
    public let toolName: String?
    public let snippet: String?
}
