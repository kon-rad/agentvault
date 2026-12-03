import AppKit
import ArgoSpeech
import Foundation
import SwiftUI
import AgentVaultCore
import AgentVaultTimeline

struct AppStateUndoSnapshot {
    let selectedTab: AppTab
    let dashboardRange: DashboardRange
    let harnessFilter: String
    let machineFilter: String
    let projectFilter: String
    let modelFilter: String
    let listDateRange: DashboardRange
    let hasErrorsOnly: Bool
    let includeSubagents: Bool
    let listSortOrder: SessionSortOrder
    let searchQuery: String
    let searchMode: SearchMode
    let searchProjectFilter: String
    let searchKindFilter: String
    let searchDateRange: DashboardRange
    let selectedSessionKey: String?
}

@MainActor
enum VoiceCommandDispatcher {
    static func captureSnapshot(from state: AppState) -> AppStateUndoSnapshot {
        AppStateUndoSnapshot(
            selectedTab: state.selectedTab,
            dashboardRange: state.dashboardRange,
            harnessFilter: state.harnessFilter,
            machineFilter: state.machineFilter,
            projectFilter: state.projectFilter,
            modelFilter: state.modelFilter,
            listDateRange: state.listDateRange,
            hasErrorsOnly: state.hasErrorsOnly,
            includeSubagents: state.includeSubagents,
            listSortOrder: state.listSortOrder,
            searchQuery: state.searchQuery,
            searchMode: state.searchMode,
            searchProjectFilter: state.searchProjectFilter,
            searchKindFilter: state.searchKindFilter,
            searchDateRange: state.searchDateRange,
            selectedSessionKey: state.selectedSessionKey
        )
    }

    static func restore(_ snapshot: AppStateUndoSnapshot, to state: AppState) {
        state.selectedTab = snapshot.selectedTab
        state.dashboardRange = snapshot.dashboardRange
        state.harnessFilter = snapshot.harnessFilter
        state.machineFilter = snapshot.machineFilter
        state.projectFilter = snapshot.projectFilter
        state.modelFilter = snapshot.modelFilter
        state.listDateRange = snapshot.listDateRange
        state.hasErrorsOnly = snapshot.hasErrorsOnly
        state.includeSubagents = snapshot.includeSubagents
        state.listSortOrder = snapshot.listSortOrder
        state.searchQuery = snapshot.searchQuery
        state.searchMode = snapshot.searchMode
        state.searchProjectFilter = snapshot.searchProjectFilter
        state.searchKindFilter = snapshot.searchKindFilter
        state.searchDateRange = snapshot.searchDateRange
        state.selectedSessionKey = snapshot.selectedSessionKey
        state.loadSessions()
        if !snapshot.searchQuery.isEmpty && snapshot.selectedTab == .search {
            Task { await state.runSearch() }
        }
    }

    static func apply(operations: [VoiceOperation], to state: AppState) -> Int {
        var appliedCount = 0
        var needsSessionReload = false

        for op in operations {
            switch op {
            case .navigateTab(let tab):
                state.selectedTab = mapTab(tab)
                appliedCount += 1

            case .setGlobalHarness(let harness):
                state.harnessFilter = harness
                needsSessionReload = true
                Task { await state.runSearch() }
                appliedCount += 1

            case .syncNow:
                Task { await state.syncNow(forceExternal: true) }
                appliedCount += 1

            case .resetFilters(let scope):
                if scope == "current_tab" {
                    switch state.selectedTab {
                    case .timeline:
                        state.timelineBus.send(.resetFilters)
                    case .dashboard:
                        state.dashboardRange = .d30
                    case .search:
                        state.searchProjectFilter = "all"
                        state.searchKindFilter = "all"
                        state.searchDateRange = .all
                        Task { await state.runSearch() }
                    default:
                        state.resetListFilters()
                    }
                } else {
                    state.resetListFilters()
                    state.dashboardRange = .d30
                    state.searchProjectFilter = "all"
                    state.searchKindFilter = "all"
                    state.searchDateRange = .all
                    state.timelineBus.send(.resetFilters)
                }
                appliedCount += 1

            case .dashboardSetRange(let range):
                state.dashboardRange = parseDashboardRange(range)
                appliedCount += 1

            case .timelineSetPreset(let preset):
                if let p = TimelineWindowPreset(rawValue: preset) {
                    state.timelineBus.send(.setPreset(p))
                    appliedCount += 1
                }

            case .timelineSetCustomRange(let startIso, let endIso):
                if let start = VoiceCommandValidator.parseISO8601(startIso),
                   let end = VoiceCommandValidator.parseISO8601(endIso) {
                    state.timelineBus.send(.setCustomRange(
                        startTs: Int64(start.timeIntervalSince1970),
                        endTs: Int64(end.timeIntervalSince1970)
                    ))
                    appliedCount += 1
                }

            case .timelineSetHarnesses(let harnesses):
                state.timelineBus.send(.setHarnesses(harnesses))
                appliedCount += 1

            case .timelineSetCategories(let categories):
                let mapped = categories.compactMap { parseTimelineCategory($0) }
                state.timelineBus.send(.setCategories(mapped))
                appliedCount += 1

            case .timelineSetSubagents(let enabled):
                state.timelineBus.send(.setSubagents(enabled))
                appliedCount += 1

            case .timelinePlayback(let action, let speed, _):
                let mappedSpeed = speed.flatMap { TimelinePlaybackSpeed(rawValue: $0) }
                state.timelineBus.send(.playback(action: action, speed: mappedSpeed))
                appliedCount += 1

            case .timelineCamera(let action):
                state.timelineBus.send(.camera(action: action))
                appliedCount += 1

            case .timelineHandControl(let enabled):
                state.timelineBus.send(.setHandControl(enabled))
                appliedCount += 1

            case .sessionsSetFilters(let harness, let machine, let project, let model, let range, let errorsOnly, let includeSubagents, let sort):
                if let harness { state.harnessFilter = harness }
                if let machine { state.machineFilter = machine }
                if let project { state.projectFilter = project }
                if let model { state.modelFilter = model }
                if let range { state.listDateRange = parseDashboardRange(range) }
                if let errorsOnly { state.hasErrorsOnly = errorsOnly }
                if let includeSubagents { state.includeSubagents = includeSubagents }
                if let sort {
                    switch sort {
                    case "tokens_desc": state.listSortOrder = .tokensDesc
                    case "cost_desc": state.listSortOrder = .costDesc
                    default: state.listSortOrder = .updatedDesc
                    }
                }
                needsSessionReload = true
                appliedCount += 1

            case .sessionsOpen(let which, let sessionKey):
                if let key = sessionKey, !key.isEmpty {
                    state.openChat(sessionKey: key)
                    appliedCount += 1
                } else if which == "first_error" {
                    if let match = state.sessions.first(where: { $0.toolErrorCount > 0 }) {
                        state.openChat(sessionKey: match.key)
                        appliedCount += 1
                    }
                } else if which == "latest" {
                    if let first = state.sessions.first {
                        state.openChat(sessionKey: first.key)
                        appliedCount += 1
                    }
                }

            case .searchRun(let query, let mode, let harness, let project, let kind, let range):
                state.searchQuery = query
                if let mode, let sm = SearchMode(rawValue: mode) {
                    state.searchMode = sm
                }
                if let harness { state.harnessFilter = harness }
                if let project { state.searchProjectFilter = project }
                if let kind { state.searchKindFilter = kind }
                if let range { state.searchDateRange = parseDashboardRange(range) }
                state.selectedTab = .search
                Task { await state.runSearch() }
                appliedCount += 1

            case .spatialMode, .spatialScene, .spatialTransform:
                // VisionOS-only spatial operations; safely ignored on macOS.
                break

            case .noop:
                break
            }
        }

        if needsSessionReload {
            state.loadSessions()
        }
        return appliedCount
    }

    static func tabIdentifier(for tab: AppTab) -> String {
        switch tab {
        case .dashboard: return "overview"
        case .timeline: return "timeline"
        case .embeddingSpace: return "embedding-space"
        case .list: return "sessions"
        case .chat: return "transcripts"
        case .search: return "search"
        case .settings: return "settings"
        }
    }

    private static func mapTab(_ tab: VoiceTabTarget) -> AppTab {
        switch tab {
        case .overview: return .dashboard
        case .timeline: return .timeline
        case .embeddingSpace: return .embeddingSpace
        case .sessions: return .list
        case .transcripts: return .chat
        case .search: return .search
        case .settings: return .settings
        }
    }

    private static func parseDashboardRange(_ raw: String) -> DashboardRange {
        switch raw.lowercased() {
        case "24h", "7d": return .d7
        case "30d": return .d30
        case "90d": return .d90
        default: return .all
        }
    }

    private static func parseTimelineCategory(_ raw: String) -> TimelineEventCategory? {
        switch raw.lowercased() {
        case "tool_call": return .toolCall
        case "error": return .error
        case "user": return .user
        case "assistant": return .assistant
        case "thinking": return .thinking
        default: return nil
        }
    }
}

// MARK: - App-Wide Voice Controller

/// Injectable microphone boundary so lifecycle tests never open a real input device.
protocol VoiceCaptureDevice: Sendable {
    func start(autoStopOnSilence: Bool, silenceTimeoutSeconds: Double,
               onLevel: @escaping @Sendable (Float) -> Void,
               onPCMChunk: (@Sendable ([Float], Int) -> Void)?,
               onSilenceAutoStop: @escaping @Sendable () -> Void) throws
    func stop() throws -> RecordedAudioCapture
    func cancel()
}
extension VoiceAudioRecorder: VoiceCaptureDevice {}


@MainActor
final class VoiceController: ObservableObject {
    @Published var phase: VoiceSessionPhase = .idle
    @Published private(set) var isVoiceEnabled = false
    @Published private(set) var isStartingRecording = false
    @Published private(set) var feedback: VoiceSessionPhase?
    @Published var recentInteractions: [VoiceInteractionRecord] = []

    private let recorder: any VoiceCaptureDevice
    private let microphonePermission: () async -> Bool
    private let liveStreamEnabled: Bool
    private let transcribe: (URL, VoiceConfig, SpeechContextProfile) async throws -> VoiceTranscriptionResult
    private let translate: (String, VoiceConfig, VoiceContextSnapshot) async throws -> VoiceLLMTranslationResult
    private var recordingTask: Task<Void, Never>?
    private var commandTask: Task<Void, Never>?
    private var generation = UUID()
    private let interactionStore: VoiceInteractionStore
    private weak var appState: AppState?

    private var lastUndoSnapshot: AppStateUndoSnapshot?
    private var lastUndoInteractionId: String?
    private var autoDismissTask: Task<Void, Never>?

    private var activeSpeechStream: (any SpeechStream)?
    private var streamListenerTask: Task<Void, Never>?
    private var latestStreamedResult: SpeechResult?

    // Hotkey monitors (⌥Space push-to-talk + ⌘⇧V toggle)
    nonisolated(unsafe) private var keyDownMonitor: Any?
    nonisolated(unsafe) private var keyUpMonitor: Any?
    private var isPushToTalkActive = false

    init(appState: AppState,
         recorder: any VoiceCaptureDevice = VoiceAudioRecorder(),
         microphonePermission: @escaping () async -> Bool = { await VoiceAudioRecorder.requestMicrophonePermission() },
         liveStreamEnabled: Bool = true,
         transcribe: @escaping (URL, VoiceConfig, SpeechContextProfile) async throws -> VoiceTranscriptionResult = {
             try await VoiceSTTBridge.transcribe(wavURL: $0, config: $1, profile: $2)
         },
         translate: @escaping (String, VoiceConfig, VoiceContextSnapshot) async throws -> VoiceLLMTranslationResult = {
             try await VoiceLLMClient(config: $1).translate(transcript: $0, context: $2)
         }) {
        self.recorder = recorder
        self.microphonePermission = microphonePermission
        self.liveStreamEnabled = liveStreamEnabled
        self.transcribe = transcribe
        self.translate = translate
        self.appState = appState
        self.interactionStore = VoiceInteractionStore(db: appState.db)
        refreshHistory()
        installHotkeys()
    }

    deinit {
        recorder.cancel()
        recordingTask?.cancel()
        commandTask?.cancel()
        streamListenerTask?.cancel()
        autoDismissTask?.cancel()
        if let m = keyDownMonitor { NSEvent.removeMonitor(m) }
        if let m = keyUpMonitor { NSEvent.removeMonitor(m) }
    }

    func refreshHistory() {
        recentInteractions = (try? interactionStore.recent(limit: 40)) ?? []
    }

    func toggleRecording() {
        if isVoiceEnabled || isStartingRecording || phase.isRecording || phase.isBusy {
            cancelRecording()
        } else {
            feedback = nil
            isVoiceEnabled = true
            startRecording(autoStopOnSilence: true)
        }
    }

    func startRecording(autoStopOnSilence: Bool) {
        guard let state = appState, !isStartingRecording, !phase.isRecording else { return }
        generation = UUID()
        let turn = generation
        isStartingRecording = true
        latestStreamedResult = nil

        recordingTask = Task { [weak self] in
            guard let self else { return }
            let granted = await self.microphonePermission()
            guard self.generation == turn, !Task.isCancelled else { return }
            guard granted else {
                self.isStartingRecording = false
                self.isVoiceEnabled = false
                self.phase = .failed(error: VoiceAudioRecorderError.permissionDenied.localizedDescription)
                return
            }

            let voiceCfg = state.vaultConfig.voice
            let profile = VoiceSTTBridge.buildContextProfile(
                locale: voiceCfg.sttLocale,
                projects: state.availableProjects,
                machines: state.availableMachines,
                machineAliases: state.vaultConfig.machines
            )

            // Optionally start Apple On-Device live streaming for partial captions in the HUD
            let stream = self.liveStreamEnabled
                ? await VoiceSTTBridge.startLiveStreamIfSupported(config: voiceCfg, profile: profile) : nil
            guard self.generation == turn, !Task.isCancelled else {
                try? await stream?.finish()
                return
            }
            self.activeSpeechStream = stream
            if let stream {
                self.streamListenerTask = Task { [weak self] in
                    do {
                        for try await partial in stream.results {
                            await MainActor.run {
                                guard let self, self.generation == turn else { return }
                                self.latestStreamedResult = partial
                                if case .recording(let lvl, _) = self.phase {
                                    self.phase = .recording(level: lvl, partial: partial.correctedText)
                                }
                            }
                        }
                    } catch {
                        // Fall back cleanly to batch transcription on finish
                    }
                }
            }

            let pcmHandler: (@Sendable ([Float], Int) -> Void)?
            if let stream {
                pcmHandler = { samples, rate in
                    Task {
                        try? await stream.feed(samples: samples, sampleRate: rate)
                    }
                }
            } else {
                pcmHandler = nil
            }

            do {
                self.isStartingRecording = false
                self.phase = .recording(level: 0.0, partial: "")
                try self.recorder.start(
                    autoStopOnSilence: autoStopOnSilence,
                    silenceTimeoutSeconds: voiceCfg.silenceTimeoutSeconds,
                    onLevel: { [weak self] level in
                        Task { @MainActor in
                            guard let self, self.generation == turn,
                                  case .recording(_, let partial) = self.phase else { return }
                            if level > 0.21 { self.feedback = nil }
                            self.phase = .recording(level: level, partial: partial)
                        }
                    },
                    onPCMChunk: pcmHandler,
                    onSilenceAutoStop: { [weak self] in
                        Task { @MainActor in
                            guard let self, self.generation == turn, self.phase.isRecording,
                                  !self.isPushToTalkActive else { return }
                            self.stopAndProcess()
                        }
                    }
                )
            } catch {
                self.cleanupStream()
                self.isStartingRecording = false
                self.isVoiceEnabled = false
                self.phase = .failed(error: error.localizedDescription)
            }
        }
    }

    func cancelRecording() {
        generation = UUID()
        isVoiceEnabled = false
        isStartingRecording = false
        isPushToTalkActive = false
        recordingTask?.cancel()
        commandTask?.cancel()
        autoDismissTask?.cancel()
        recorder.cancel()
        let stream = activeSpeechStream
        cleanupStream()
        Task { try? await stream?.finish() }
        feedback = nil
        phase = .idle
    }

    func stopAndProcess() {
        guard let state = appState, phase.isRecording else { return }
        let turn = generation
        isPushToTalkActive = false
        feedback = nil

        let capture: RecordedAudioCapture
        do {
            capture = try recorder.stop()
        } catch {
            let stream = activeSpeechStream
            cleanupStream()
            Task { try? await stream?.finish() }
            phase = .failed(error: error.localizedDescription)
            finishTurn(turn)
            return
        }

        phase = .transcribing
        let voiceCfg = state.vaultConfig.voice
        let activeTabName = VoiceCommandDispatcher.tabIdentifier(for: state.selectedTab)
        let context = VoiceContextSnapshot(
            currentTimeIso: ISO8601DateFormatter().string(from: Date()),
            activeTab: activeTabName,
            availableHarnesses: state.availableHarnesses,
            availableMachines: state.availableMachines,
            machineDisplayNames: state.vaultConfig.machines,
            availableProjects: state.availableProjects,
            availableModels: state.availableModels
        )
        let profile = VoiceSTTBridge.buildContextProfile(
            locale: voiceCfg.sttLocale,
            projects: state.availableProjects,
            machines: state.availableMachines,
            machineAliases: state.vaultConfig.machines
        )

        commandTask = Task {
            defer {
                try? FileManager.default.removeItem(at: capture.wavURL)
                finishTurn(turn)
            }

            // 1. Speech-to-Text
            let sttStart = Date()
            let sttResult: VoiceTranscriptionResult
            do {
                if let stream = activeSpeechStream {
                    try? await stream.finish()
                    try? await Task.sleep(for: .milliseconds(80))
                }
                guard generation == turn, !Task.isCancelled else { return }
                let streamed = latestStreamedResult
                cleanupStream()

                if let streamed, !streamed.correctedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let ms = Int(Date().timeIntervalSince(sttStart) * 1000)
                    sttResult = VoiceTranscriptionResult(
                        rawText: streamed.rawText,
                        correctedText: streamed.correctedText.trimmingCharacters(in: .whitespacesAndNewlines),
                        engineId: streamed.engineID,
                        modelName: "Apple SpeechAnalyzer (\(voiceCfg.sttLocale))",
                        latencyMs: ms
                    )
                } else {
                    sttResult = try await transcribe(capture.wavURL, voiceCfg, profile)
                }
            } catch {
                guard generation == turn, !Task.isCancelled else { return }
                cleanupStream()
                let rec = VoiceInteractionRecord(
                    activeTab: activeTabName,
                    audioDurationMs: capture.durationMs,
                    sttEngine: voiceCfg.sttEngine.rawValue,
                    sttModel: voiceCfg.sttModelPath,
                    sttLatencyMs: Int(Date().timeIntervalSince(sttStart) * 1000),
                    rawTranscript: "",
                    correctedTranscript: "",
                    llmProvider: voiceCfg.llmProvider.rawValue,
                    llmModel: voiceCfg.llmModel,
                    llmEndpoint: voiceCfg.llmEndpoint.absoluteString,
                    executionStatus: .sttError,
                    errorMessage: error.localizedDescription
                )
                try? interactionStore.insert(rec)
                refreshHistory()
                phase = .failed(error: error.localizedDescription)
                return
            }

            guard generation == turn, !Task.isCancelled else { return }
            // 2. LLM Command Translation
            phase = .thinking(transcript: sttResult.correctedText)
            do {
                let translation = try await translate(sttResult.correctedText, voiceCfg, context)
                guard generation == turn, !Task.isCancelled else { return }
                let response = translation.response
                let commandsJSON = (try? JSONEncoder().encode(response.commands))
                    .flatMap { String(data: $0, encoding: .utf8) }

                if let clar = response.clarification,
                   !clar.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   response.commands.allSatisfy({ $0 == .noop }) {
                    let rec = VoiceInteractionRecord(
                        activeTab: activeTabName,
                        audioDurationMs: capture.durationMs,
                        sttEngine: sttResult.engineId,
                        sttModel: sttResult.modelName,
                        sttLatencyMs: sttResult.latencyMs,
                        rawTranscript: sttResult.rawText,
                        correctedTranscript: sttResult.correctedText,
                        llmProvider: voiceCfg.llmProvider.rawValue,
                        llmModel: voiceCfg.llmModel,
                        llmEndpoint: voiceCfg.llmEndpoint.absoluteString,
                        llmLatencyMs: translation.latencyMs,
                        rawLlmJson: translation.rawJSON,
                        parsedCommandsJson: commandsJSON,
                        executionStatus: .clarification,
                        appliedSummary: response.summary
                    )
                    try? interactionStore.insert(rec)
                    refreshHistory()
                    phase = .clarification(message: clar, transcript: sttResult.correctedText)
                    return
                }

                // 3. Capture Undo snapshot & Dispatch UI mutations
                let snapshot = VoiceCommandDispatcher.captureSnapshot(from: state)
                let opsApplied = VoiceCommandDispatcher.apply(operations: response.commands, to: state)
                let interactionId = UUID().uuidString

                if opsApplied > 0 {
                    lastUndoSnapshot = snapshot
                    lastUndoInteractionId = interactionId
                }

                let rec = VoiceInteractionRecord(
                    id: interactionId,
                    activeTab: activeTabName,
                    audioDurationMs: capture.durationMs,
                    sttEngine: sttResult.engineId,
                    sttModel: sttResult.modelName,
                    sttLatencyMs: sttResult.latencyMs,
                    rawTranscript: sttResult.rawText,
                    correctedTranscript: sttResult.correctedText,
                    llmProvider: voiceCfg.llmProvider.rawValue,
                    llmModel: voiceCfg.llmModel,
                    llmEndpoint: voiceCfg.llmEndpoint.absoluteString,
                    llmLatencyMs: translation.latencyMs,
                    rawLlmJson: translation.rawJSON,
                    parsedCommandsJson: commandsJSON,
                    executionStatus: opsApplied > 0 ? .applied : .noOp,
                    appliedSummary: response.summary
                )
                try? interactionStore.insert(rec)
                refreshHistory()

                phase = .applied(
                    summary: response.summary,
                    opsCount: opsApplied,
                    interactionId: interactionId,
                    rawJson: translation.rawJSON
                )
            } catch {
                guard generation == turn, !Task.isCancelled else { return }
                let status: VoiceInteractionStatus = (error is VoiceValidationError) ? .parseError : .llmError
                let rec = VoiceInteractionRecord(
                    activeTab: activeTabName,
                    audioDurationMs: capture.durationMs,
                    sttEngine: sttResult.engineId,
                    sttModel: sttResult.modelName,
                    sttLatencyMs: sttResult.latencyMs,
                    rawTranscript: sttResult.rawText,
                    correctedTranscript: sttResult.correctedText,
                    llmProvider: voiceCfg.llmProvider.rawValue,
                    llmModel: voiceCfg.llmModel,
                    llmEndpoint: voiceCfg.llmEndpoint.absoluteString,
                    executionStatus: status,
                    errorMessage: error.localizedDescription
                )
                try? interactionStore.insert(rec)
                refreshHistory()
                phase = .failed(error: error.localizedDescription)
            }
        }
    }

    func undoLastCommand() {
        guard let state = appState, let snapshot = lastUndoSnapshot else { return }
        VoiceCommandDispatcher.restore(snapshot, to: state)
        if let id = lastUndoInteractionId {
            try? interactionStore.markUndone(id: id)
            refreshHistory()
        }
        lastUndoSnapshot = nil
        lastUndoInteractionId = nil
        dismissBanner()
    }

    func dismissBanner() {
        autoDismissTask?.cancel()
        feedback = nil
        if !phase.isBusy && !phase.isRecording && !isStartingRecording {
            phase = .idle
        }
    }

    /// Retain the result while the next utterance is armed, without delaying capture.
    private func finishTurn(_ turn: UUID) {
        guard generation == turn else { return }
        feedback = phase
        scheduleAutoDismiss()
        if isVoiceEnabled {
            startRecording(autoStopOnSilence: true)
        }
    }

    var displayPhase: VoiceSessionPhase {
        if case .recording(_, let partial) = phase, partial.isEmpty, let feedback { return feedback }
        return phase
    }

    var canUndo: Bool {
        lastUndoSnapshot != nil
    }

    private func scheduleAutoDismiss() {
        autoDismissTask?.cancel()
        autoDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4.5))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.feedback = nil
                if case .applied = self?.phase { self?.phase = .idle }
            }
        }
    }

    private func cleanupStream() {
        streamListenerTask?.cancel()
        streamListenerTask = nil
        activeSpeechStream = nil
    }

    // MARK: - In-App Hotkeys (⌥Space Push-to-Talk & ⌘⇧V Toggle)

    private func installHotkeys() {
        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            // ⌥Space -> Push-to-Talk (hold to record, release to process)
            if event.keyCode == 49 && mods == [.option] {
                if !event.isARepeat && !self.isVoiceEnabled && !self.isStartingRecording && !self.phase.isBusy && !self.phase.isRecording {
                    self.isPushToTalkActive = true
                    self.startRecording(autoStopOnSilence: false)
                }
                return nil
            }

            // ⌘⇧V -> Click-to-toggle with silence auto-stop
            if event.charactersIgnoringModifiers?.lowercased() == "v" && mods == [.command, .shift] {
                self.toggleRecording()
                return nil
            }

            // Escape cancels active recording
            if event.keyCode == 53 && (self.isVoiceEnabled || self.isStartingRecording || self.phase.isRecording || self.phase.isBusy) {
                self.cancelRecording()
                return nil
            }

            return event
        }

        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 49 && self.isPushToTalkActive {
                self.isPushToTalkActive = false
                if self.phase.isRecording {
                    self.stopAndProcess()
                } else if self.isStartingRecording {
                    self.cancelRecording()
                }
                return nil
            }
            return event
        }
    }
}
