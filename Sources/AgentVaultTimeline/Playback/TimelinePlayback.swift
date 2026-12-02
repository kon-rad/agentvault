import Foundation
import Observation

/// Preset durations for the timeline window.
public enum TimelineWindowPreset: String, CaseIterable, Identifiable, Sendable {
    case min15 = "15m"
    case hour1 = "1h"
    case hour6 = "6h"
    case hour24 = "24h"
    case days7 = "7d"
    case days30 = "30d"

    public var id: String { rawValue }

    public var durationSeconds: Int64 {
        switch self {
        case .min15:  return 15 * 60
        case .hour1:  return 60 * 60
        case .hour6:  return 6 * 60 * 60
        case .hour24: return 24 * 60 * 60
        case .days7:  return 7 * 24 * 60 * 60
        case .days30: return 30 * 24 * 60 * 60
        }
    }
}

/// Playback speed multiplier (true wall-clock time; no idle-gap compression).
public enum TimelinePlaybackSpeed: Double, CaseIterable, Identifiable, Sendable {
    case x1 = 1
    case x10 = 10
    case x60 = 60
    case x300 = 300

    public var id: Double { rawValue }

    public var label: String {
        switch self {
        case .x1: return "1x"
        case .x10: return "10x"
        case .x60: return "60x"
        case .x300: return "300x"
        }
    }
}

/// Controls the active true wall-clock time window and playhead position.
@MainActor
@Observable
public final class TimelinePlayback {
    public var windowStart: Int64
    public var windowEnd: Int64
    public var playhead: Double
    public var isPlaying: Bool = false
    public var speed: TimelinePlaybackSpeed = .x60
    public var preset: TimelineWindowPreset = .hour6

    private var lastTickTime: CFAbsoluteTime?

    public init(windowStart: Int64, windowEnd: Int64) {
        let safeEnd = max(windowEnd, windowStart + 60)
        self.windowStart = windowStart
        self.windowEnd = safeEnd
        self.playhead = Double(windowStart)
    }

    public var duration: Double {
        max(1.0, Double(windowEnd - windowStart))
    }

    /// Normalized playhead position in `[0, 1]`.
    public var normalizedPlayhead: Double {
        get {
            min(max((playhead - Double(windowStart)) / duration, 0.0), 1.0)
        }
        set {
            let clamped = min(max(newValue, 0.0), 1.0)
            playhead = Double(windowStart) + clamped * duration
        }
    }

    public func setWindow(start: Int64, end: Int64) {
        let safeEnd = max(end, start + 60)
        self.windowStart = start
        self.windowEnd = safeEnd
        if playhead < Double(start) || playhead > Double(safeEnd) {
            playhead = Double(start)
        }
    }

    public func applyPreset(_ newPreset: TimelineWindowPreset, anchoredToEnd endTs: Int64) {
        self.preset = newPreset
        let start = endTs - newPreset.durationSeconds
        setWindow(start: start, end: endTs)
        playhead = Double(start)
    }

    public func togglePlay() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func play() {
        if playhead >= Double(windowEnd) {
            playhead = Double(windowStart)
        }
        isPlaying = true
        lastTickTime = CFAbsoluteTimeGetCurrent()
    }

    public func pause() {
        isPlaying = false
        lastTickTime = nil
    }

    public func seek(to timestamp: Double) {
        playhead = min(max(timestamp, Double(windowStart)), Double(windowEnd))
    }

    /// Called once per display frame from the Metal render loop. Advances `playhead` in true wall-clock seconds.
    public func advanceFrame(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Double {
        guard isPlaying else {
            lastTickTime = nil
            return playhead
        }
        if let last = lastTickTime {
            let dt = min(max(now - last, 0.0), 0.1)
            playhead += dt * speed.rawValue
            if playhead >= Double(windowEnd) {
                playhead = Double(windowEnd)
                isPlaying = false
            }
        }
        lastTickTime = now
        return playhead
    }
}
