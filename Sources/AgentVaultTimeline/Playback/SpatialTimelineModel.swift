import Foundation
import Observation
import AgentVaultCore

/// Persistent window/playback state shared by the headset's window and immersive space.
/// Uses the exact desktop store and clock, including segmentation and subagent packing.
@MainActor
@Observable
public final class SpatialTimelineModel {
    public let playback: TimelinePlayback
    public var includeSubagents = true
    public var textViewEnabled = false
    public private(set) var textPanels: [TimelineTextPanel] = []
    public private(set) var textRevision = 0
    public private(set) var textViewStatus: String?
    private var textRequestRevision = 0
    public var enabledCategories = Set(TimelineEventCategory.allCases) {
        didSet { if oldValue != enabledCategories { renderRevision += 1 } }
    }
    public private(set) var availableHarnesses = HarnessKind.allCases.map(\.rawValue)
    public var enabledHarnesses = Set(HarnessKind.allCases.map(\.rawValue)) {
        didSet { if oldValue != enabledHarnesses { renderRevision += 1 } }
    }
    public private(set) var renderRevision = 0
    @ObservationIgnored private var visibleSnapshotCache: TimelineSnapshot?
    @ObservationIgnored private var visibleSnapshotCacheRevision = -1

    public func registerHarnesses(_ harnesses: [String]) {
        let new = Set(harnesses).subtracting(availableHarnesses)
        availableHarnesses.append(contentsOf: new.sorted())
        enabledHarnesses.formUnion(new)
    }
    public private(set) var snapshot: TimelineSnapshot = .empty
    public private(set) var sparkline: [Int] = []
    public private(set) var isLoading = false
    public private(set) var loadError: String?
    public private(set) var revision = 0
    public private(set) var dataMaxTs: Int64
    public private(set) var isCustomWindow = false
    private var initialized = false
    private var requestRevision = 0

    public init(now: Int64 = Int64(Date().timeIntervalSince1970)) {
        dataMaxTs = now
        playback = TimelinePlayback(windowStart: now - 6 * 3600, windowEnd: now)
    }

    public func applyPreset(_ preset: TimelineWindowPreset) {
        isCustomWindow = false
        playback.applyPreset(preset, anchoredToEnd: dataMaxTs)
        initialized = true
    }

    public func setCustomWindow(start: Int64, end: Int64) {
        isCustomWindow = true
        playback.pause()
        playback.setWindow(start: start, end: end)
        playback.seek(to: Double(start))
        initialized = true
    }

    public func focus(session: SessionRecord) {
        let start = session.startedAt
        let end = max(session.endedAt ?? start, start + 60)
        setCustomWindow(start: start - 60, end: end + 60)
    }

    public func reload(db: VaultDatabase, harness: String, remoteClient: VaultRemoteClient? = nil) async {
        requestRevision += 1
        let request = requestRevision
        isLoading = true
        loadError = nil
        textRequestRevision += 1
        textPanels = []
        textRevision += 1
        // Resolve bounds away from the UI actor. Recheck after every suspension.
        let store = TimelineStore(db: db)
        do {
            let bounds = try await Task.detached { try store.fetchTimeBounds() }.value
            guard request == requestRevision else { return }
            if let bounds { dataMaxTs = bounds.maxTs }
            if !initialized, bounds != nil {
                playback.applyPreset(.hour6, anchoredToEnd: dataMaxTs)
                initialized = true
            }
            let start = playback.windowStart
            let end = playback.windowEnd
            let include = includeSubagents
            let result = try await Task.detached {
                let snapshot = try store.fetchSnapshot(start: start, end: end,
                    harness: harness == "all" ? nil : harness, includeSubagents: include)
                let density = try store.fetchDensitySparkline(start: start, end: end,
                    harness: harness == "all" ? nil : harness)
                return (snapshot, density)
            }.value
            guard request == requestRevision else { return }
            snapshot = result.0
            sparkline = result.1
            revision += 1
            renderRevision += 1
            isLoading = false
            await refreshTextPanels(db: db, remoteClient: remoteClient)
        } catch {
            guard request == requestRevision else { return }
            loadError = error.localizedDescription
            isLoading = false
        }
    }

    /// Loads complete text only for the 24 visible events closest to the playhead.
    public func refreshTextPanels(db: VaultDatabase, remoteClient: VaultRemoteClient? = nil) async {
        textRequestRevision += 1
        let request = textRequestRevision
        textPanels = []
        textViewStatus = nil
        textRevision += 1
        guard textViewEnabled else { return }

        let playhead = Int64(playback.playhead)
        let sessions = visibleSnapshot.sessions
        let categories = enabledCategories
        let selected = await Task.detached(priority: .utility) {
            var nearest: [(key: String, event: TimelineEvent, distance: Double)] = []
            for session in sessions {
                for event in session.events where categories.contains(event.category) {
                    let distance = abs(Double(event.ts) - Double(playhead))
                    if nearest.count == 24, distance > nearest[23].distance { continue }
                    let index = nearest.firstIndex {
                        distance < $0.distance || (distance == $0.distance && event.seq < $0.event.seq)
                    } ?? nearest.count
                    nearest.insert((session.key, event, distance), at: index)
                    if nearest.count > 24 { nearest.removeLast() }
                }
            }
            return nearest.map { ($0.key, $0.event) }
        }.value
        guard request == textRequestRevision, textViewEnabled else { return }
        textViewStatus = selected.isEmpty ? "No events in this window" : "Loading text..."
        guard !selected.isEmpty else { return }
        let requests = Dictionary(grouping: selected, by: { $0.0 })
            .mapValues { $0.map { $0.1.seq } }
        let store = TimelineStore(db: db)
        var texts = await Task.detached(priority: .utility) {
            var result: [String: [Int: String]] = [:]
            for (sessionKey, sequences) in requests {
                result[sessionKey] = (try? store.fetchEventTexts(sessionKey: sessionKey, sequences: sequences)) ?? [:]
            }
            return result
        }.value
        guard request == textRequestRevision, textViewEnabled else { return }
        if let remoteClient {
            for (sessionKey, sequences) in requests {
                let missing = sequences.filter { texts[sessionKey]?[$0] == nil }
                guard !missing.isEmpty else { continue }
                do {
                    let events = try await remoteClient.fetchEventTexts(
                        sessionKey: sessionKey, sequences: missing, cacheInto: db)
                    guard request == textRequestRevision, textViewEnabled else { return }
                    for event in events {
                        texts[sessionKey, default: [:]][event.seq] = event.text ?? "[No text content]"
                    }
                } catch {
                    guard request == textRequestRevision, textViewEnabled else { return }
                    // Keep complete cached events visible when the Mac is unavailable.
                }
            }
        }
        textPanels = selected.compactMap { sessionKey, event in
            guard let text = texts[sessionKey]?[event.seq] else { return nil }
            return TimelineTextPanel(sessionKey: sessionKey, seq: event.seq, ts: event.ts,
                                     category: event.category, toolName: event.toolName, text: text)
        }
        let missingCount = selected.count - textPanels.count
        textViewStatus = missingCount > 0 ? "\(missingCount) full-text events unavailable offline" : nil
        textRevision += 1
    }

    /// Return whether the command needs a new data query. Playback never starts a network fetch.
    public func apply(_ command: TimelineVoiceCommand) -> Bool {
        switch command {
        case .setPreset(let preset): applyPreset(preset)
        case .setCustomRange(let start, let end): setCustomWindow(start: start, end: end)
        case .setHarnesses(let harnesses): enabledHarnesses = Set(harnesses); return false
        case .setCategories(let categories): enabledCategories = Set(categories); return false
        case .setSubagents(let include): includeSubagents = include
        case .playback(let action, let speed):
            if let speed { playback.speed = speed }
            switch action {
            case "play", "resume": playback.play()
            case "pause": playback.pause()
            case "toggle": playback.togglePlay()
            case "reset", "restart": playback.pause(); playback.seek(to: Double(playback.windowStart))
            default: break
            }
            return false
        case .resetFilters:
            enabledHarnesses = Set(availableHarnesses)
            enabledCategories = Set(TimelineEventCategory.allCases)
            includeSubagents = true
        case .camera, .setHandControl: return false
        }
        return true
    }

    public struct ViewState {
        let start: Int64
        let end: Int64
        let preset: TimelineWindowPreset
        let custom: Bool
        let playhead: Double
        let playing: Bool
        let speed: TimelinePlaybackSpeed
        let subagents: Bool
        let categories: Set<TimelineEventCategory>
        let harnesses: Set<String>
    }

    public func capture() -> ViewState {
        ViewState(start: playback.windowStart, end: playback.windowEnd, preset: playback.preset,
            custom: isCustomWindow, playhead: playback.playhead, playing: playback.isPlaying,
            speed: playback.speed, subagents: includeSubagents, categories: enabledCategories,
            harnesses: enabledHarnesses)
    }

    public func restore(_ state: ViewState) {
        setCustomWindow(start: state.start, end: state.end)
        isCustomWindow = state.custom
        playback.preset = state.preset
        playback.seek(to: state.playhead)
        playback.speed = state.speed
        if state.playing { playback.play() }
        includeSubagents = state.subagents
        enabledCategories = state.categories
        enabledHarnesses = state.harnesses
    }

    public var visibleSnapshot: TimelineSnapshot {
        let currentRevision = renderRevision
        if visibleSnapshotCacheRevision == currentRevision, let visibleSnapshotCache {
            return visibleSnapshotCache
        }
        let sessions = snapshot.sessions.filter { enabledHarnesses.contains($0.harness) }
        let keys = Set(sessions.map(\.key))
        var totalEvents = 0
        for session in sessions {
            for event in session.events where enabledCategories.contains(event.category) {
                totalEvents += 1
            }
        }
        let visible = TimelineSnapshot(windowStart: snapshot.windowStart, windowEnd: snapshot.windowEnd,
            sessions: sessions,
            tethers: snapshot.tethers.filter { keys.contains($0.parentKey) && keys.contains($0.childKey) },
            totalEvents: totalEvents,
            minZ: snapshot.minZ, maxZ: snapshot.maxZ)
        visibleSnapshotCache = visible
        visibleSnapshotCacheRevision = currentRevision
        return visible
    }
}
