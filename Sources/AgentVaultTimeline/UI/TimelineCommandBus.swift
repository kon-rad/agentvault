import Foundation
import Combine

public enum TimelineVoiceCommand: Equatable, Sendable {
    case setPreset(TimelineWindowPreset)
    case setCustomRange(startTs: Int64, endTs: Int64)
    case setHarnesses([String])
    case setCategories([TimelineEventCategory])
    case setSubagents(Bool)
    case playback(action: String, speed: TimelinePlaybackSpeed?)
    case camera(action: String)
    case setHandControl(Bool)
    case resetFilters
}

/// Observable command queue allowing `AppState` / `VoiceCommandDispatcher` to control `TimelinePageView`
/// even across tab transitions.
@MainActor
public final class TimelineCommandBus: ObservableObject {
    @Published public private(set) var revision: Int = 0
    private var queue: [TimelineVoiceCommand] = []

    public init() {}

    public func send(_ command: TimelineVoiceCommand) {
        queue.append(command)
        revision &+= 1
    }

    public func drain() -> [TimelineVoiceCommand] {
        guard !queue.isEmpty else { return [] }
        let items = queue
        queue.removeAll(keepingCapacity: true)
        return items
    }
}
