import Foundation
import SwiftUI
import Speech
import ArgoSpeech
import AgentVaultCore
import AgentVaultTimeline

/// On-device `ArgoSpeech` + `m1max` Ollama/MLX voice command controller for Apple Vision Pro.
@MainActor
public final class VisionVoiceController: ObservableObject {
    @Published public private(set) var isRecording = false
    @Published public private(set) var isProcessing = false
    @Published public private(set) var audioLevel: Float = 0
    @Published public private(set) var liveTranscript: String = ""
    @Published public private(set) var bannerText: String?
    @Published public private(set) var canUndo = false

    private let recorder = VoiceAudioRecorder()
    private weak var appState: VisionAppState?
    private var activeSpeechStream: (any SpeechStream)?
    private var streamTask: Task<Void, Never>?
    private var latestStreamedText: String = ""
    @Published public private(set) var isStarting = false
    private struct PCMChunk: Sendable { let samples: [Float]; let rate: Int }
    private var audioContinuation: AsyncStream<PCMChunk>.Continuation?
    private var audioFeedTask: Task<Void, Never>?
    private var undoState: UndoSnapshot?

    private struct UndoSnapshot {
        let tab: VisionTab
        let harnessFilter: String
        let dashboardRange: DashboardRange
        let isImmersiveOpen: Bool
        let activeSpatialScene: SpatialSceneMode
        let spatialScale: Float
        let spatialOffset: SIMD3<Float>
        let timeline: SpatialTimelineModel.ViewState
    }

    public init(appState: VisionAppState) {
        self.appState = appState
    }

    public func toggleRecording() {
        if isRecording {
            stopAndProcess()
        } else {
            startRecording()
        }
    }

    public func startRecording() {
        guard !isRecording, !isProcessing, !isStarting, let state = appState else { return }
        isStarting = true
        liveTranscript = ""
        latestStreamedText = ""
        bannerText = "Listening..."

        Task { [self] in
            defer { isStarting = false }
            let granted = await VoiceAudioRecorder.requestMicrophonePermission()
            guard granted else {
                bannerText = "Microphone permission required"
                return
            }
            if state.vaultConfig.voice.sttEngine == .appleOnDevice {
                if #unavailable(visionOS 26) {
                    let status = await withCheckedContinuation { continuation in
                        SFSpeechRecognizer.requestAuthorization { status in
                            continuation.resume(returning: status)
                        }
                    }
                    guard status == .authorized else {
                        bannerText = "Speech recognition permission required"
                        return
                    }
                }
            }

            // Start on-device ArgoSpeech streaming if supported (visionOS 26+)
            let profile = VoiceSTTBridge.buildContextProfile(
                locale: state.vaultConfig.voice.sttLocale,
                projects: [],
                machines: [],
                machineAliases: state.vaultConfig.machines
            )
            if let stream = await VoiceSTTBridge.startLiveStreamIfSupported(
                config: state.vaultConfig.voice,
                profile: profile
            ) {
                self.activeSpeechStream = stream
                self.streamTask = Task { [weak self] in
                    do {
                        for try await result in stream.results {
                            guard let self else { break }
                            let text = result.correctedText
                            if !text.isEmpty {
                                self.latestStreamedText = text
                                self.liveTranscript = text
                                self.bannerText = text
                            }
                        }
                    } catch {
                        self?.latestStreamedText = ""
                        self?.bannerText = "Live captions unavailable. Finish speaking to transcribe the recording."
                    }
                }
            }

            let pcmHandler: (@Sendable ([Float], Int) -> Void)?
            if let stream = activeSpeechStream {
                let channel = AsyncStream<PCMChunk>.makeStream(bufferingPolicy: .bufferingNewest(256))
                audioContinuation = channel.continuation
                audioFeedTask = Task { [weak self] in
                    do {
                        for await frame in channel.stream {
                            try await stream.feed(samples: frame.samples, sampleRate: frame.rate)
                        }
                    } catch {
                        self?.latestStreamedText = ""
                        self?.bannerText = "Live captions interrupted. Finish speaking to use recorded audio."
                    }
                }
                pcmHandler = { samples, rate in
                    channel.continuation.yield(PCMChunk(samples: samples, rate: rate))
                }
            } else {
                pcmHandler = nil
                bannerText = "Live captions unavailable. Words appear after you finish speaking."
            }

            do {
                try recorder.start(
                    autoStopOnSilence: state.vaultConfig.voice.autoStopOnSilence,
                    silenceTimeoutSeconds: state.vaultConfig.voice.silenceTimeoutSeconds,
                    onLevel: { [weak self] lvl in
                        Task { @MainActor [weak self] in
                            self?.audioLevel = lvl
                        }
                    },
                    onPCMChunk: pcmHandler,
                    onSilenceAutoStop: { [weak self] in
                        Task { @MainActor [weak self] in
                            self?.stopAndProcess()
                        }
                    }
                )
                isRecording = true
            } catch {
                audioContinuation?.finish()
                audioFeedTask?.cancel()
                audioContinuation = nil
                audioFeedTask = nil
                if let stream = activeSpeechStream {
                    try? await stream.finish()
                }
                streamTask?.cancel()
                streamTask = nil
                activeSpeechStream = nil
                bannerText = "Mic error: \(error.localizedDescription)"
                isRecording = false
            }
        }
    }

    public func stopAndProcess() {
        guard isRecording, let state = appState else { return }
        isRecording = false
        isProcessing = true
        let captured = try? recorder.stop()

        Task {
            defer { isProcessing = false }
            let sttStart = Date()
            var transcript = latestStreamedText.trimmingCharacters(in: .whitespacesAndNewlines)

            audioContinuation?.finish()
            await audioFeedTask?.value
            audioContinuation = nil
            audioFeedTask = nil
            if let stream = activeSpeechStream {
                do {
                    try await stream.finish()
                    await streamTask?.value
                } catch {
                    // A failed stream falls back to the captured WAV below.
                    latestStreamedText = ""
                    transcript = ""
                }
                streamTask?.cancel()
                streamTask = nil
                activeSpeechStream = nil
                if !latestStreamedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    transcript = latestStreamedText.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }

            // Batch transcription fallback (Apple On-Device / SFSpeechRecognizer / Remote Whisper)
            if transcript.isEmpty, let captured {
                let profile = VoiceSTTBridge.buildContextProfile(
                    locale: state.vaultConfig.voice.sttLocale,
                    projects: [],
                    machines: [],
                    machineAliases: state.vaultConfig.machines
                )
                if let res = try? await VoiceSTTBridge.transcribe(
                    wavURL: captured.wavURL,
                    config: state.vaultConfig.voice,
                    profile: profile
                ) {
                    transcript = res.correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }

            let sttMs = Int(Date().timeIntervalSince(sttStart) * 1000)
            guard !transcript.isEmpty else {
                bannerText = "No speech detected"
                return
            }

            liveTranscript = transcript
            bannerText = "“\(transcript)”"
            await executeTranscript(transcript, audioDurationMs: captured?.durationMs ?? 0, sttLatencyMs: sttMs)
        }
    }

    public func executeTranscript(_ transcript: String, audioDurationMs: Int = 0, sttLatencyMs: Int = 0) async {
        guard let state = appState else { return }
        let context = VoiceContextSnapshot(
            activeTab: state.isImmersiveOpen && state.activeSpatialScene == .timeline ? "timeline" : state.selectedTab.rawValue.lowercased(),
            availableHarnesses: state.availableHarnesses,
            availableMachines: [],
            machineDisplayNames: state.vaultConfig.machines,
            availableProjects: [],
            availableModels: []
        )

        do {
            let translation = try await state.translateVoice(transcript: transcript, context: context)
            let appliedCount = apply(commands: translation.response.commands, to: state)
            let summary = translation.response.summary.isEmpty
                ? "Applied \(appliedCount) command(s)"
                : translation.response.summary
            bannerText = summary

            let record = VoiceInteractionRecord(
                activeTab: context.activeTab,
                audioDurationMs: audioDurationMs,
                sttEngine: state.vaultConfig.voice.sttEngine.rawValue,
                sttLatencyMs: sttLatencyMs,
                rawTranscript: transcript,
                correctedTranscript: transcript,
                llmProvider: state.vaultConfig.voice.llmProvider.rawValue,
                llmModel: state.vaultConfig.voice.llmModel,
                llmEndpoint: state.vaultConfig.voice.llmEndpoint.absoluteString,
                llmLatencyMs: translation.latencyMs,
                rawLlmJson: translation.rawJSON,
                executionStatus: appliedCount > 0 ? .applied : .clarification,
                appliedSummary: summary
            )
            state.postVoiceInteraction(record)
        } catch {
            bannerText = "Voice error: \(error.localizedDescription)"
        }
    }

    public func undoLastCommand() {
        guard let snap = undoState, let state = appState else { return }
        state.selectedTab = snap.tab
        state.harnessFilter = snap.harnessFilter
        state.dashboardRange = snap.dashboardRange
        state.activeSpatialScene = snap.activeSpatialScene
        state.spatialScale = snap.spatialScale
        state.spatialOffset = snap.spatialOffset
        state.timeline.restore(snap.timeline)
        state.reloadTimeline()
        if snap.isImmersiveOpen != state.isImmersiveOpen {
            state.pendingImmersiveTransition = snap.isImmersiveOpen
        }
        state.reloadLocalState()
        undoState = nil
        canUndo = false
        bannerText = "Undid last voice command"
    }

    private func apply(commands: [VoiceOperation], to state: VisionAppState) -> Int {
        undoState = UndoSnapshot(
            tab: state.selectedTab,
            harnessFilter: state.harnessFilter,
            dashboardRange: state.dashboardRange,
            isImmersiveOpen: state.isImmersiveOpen,
            activeSpatialScene: state.activeSpatialScene,
            spatialScale: state.spatialScale,
            spatialOffset: state.spatialOffset,
            timeline: state.timeline.capture()
        )
        canUndo = true

        var applied = 0
        for op in commands {
            switch op {
            case .spatialMode(let action):
                if action == "enter" {
                    state.pendingImmersiveTransition = true
                } else if action == "exit" {
                    state.pendingImmersiveTransition = false
                } else if action == "toggle" {
                    state.pendingImmersiveTransition = !state.isImmersiveOpen
                }
                applied += 1

            case .spatialScene(let scene):
                state.activeSpatialScene = (scene == "embedding-space") ? .embeddingSpace : .timeline
                if !state.isImmersiveOpen {
                    state.pendingImmersiveTransition = true
                }
                applied += 1

            case .spatialTransform(let action):
                switch action {
                case "bring_closer": state.bringCloser()
                case "push_back": state.pushBack()
                case "scale_up": state.applySpatialScale(factor: 1.25)
                case "scale_down": state.applySpatialScale(factor: 0.8)
                case "reset_room": state.resetSpatialTransform()
                default: break
                }
                applied += 1

            case .navigateTab(let tab):
                switch tab {
                case .overview: state.selectedTab = .overview
                case .timeline: state.selectedTab = .timeline
                case .embeddingSpace: state.selectedTab = .embeddingSpace
                case .sessions: state.selectedTab = .sessions
                case .transcripts: state.selectedTab = .transcripts
                case .search: state.selectedTab = .search
                case .settings: state.selectedTab = .settings
                }
                applied += 1

            case .setGlobalHarness(let harness):
                state.harnessFilter = harness
                state.timeline.enabledHarnesses = harness == "all" ? Set(state.timeline.availableHarnesses) : [harness]
                state.reloadLocalState()
                applied += 1

            case .syncNow:
                Task { await state.syncWithMac(fullReset: false) }
                applied += 1

            case .resetFilters:
                state.harnessFilter = "all"
                state.timelineBus.send(.resetFilters)
                state.reloadLocalState()
                applied += 1

            case .dashboardSetRange(let range):
                switch range.lowercased() {
                case "7d", "24h": state.dashboardRange = .d7
                case "30d": state.dashboardRange = .d30
                case "90d": state.dashboardRange = .d90
                default: state.dashboardRange = .all
                }
                state.refreshDashboard()
                applied += 1

            case .timelineSetPreset(let raw):
                if let preset = TimelineWindowPreset(rawValue: raw) { state.timelineBus.send(.setPreset(preset)) }
                applied += 1
            case .timelineSetCustomRange(let start, let end):
                if let start = VoiceCommandValidator.parseISO8601(start), let end = VoiceCommandValidator.parseISO8601(end) {
                    state.timelineBus.send(.setCustomRange(startTs: Int64(start.timeIntervalSince1970), endTs: Int64(end.timeIntervalSince1970)))
                }
                applied += 1
            case .timelineSetHarnesses(let harnesses):
                state.timelineBus.send(.setHarnesses(harnesses))
                applied += 1
            case .timelineSetCategories(let categories):
                let mapping: [String: TimelineEventCategory] = ["tool_call": .toolCall, "error": .error,
                    "user": .user, "assistant": .assistant, "thinking": .thinking, "other": .other]
                state.timelineBus.send(.setCategories(categories.compactMap { mapping[$0] }))
                applied += 1
            case .timelineSetSubagents(let enabled):
                state.timelineBus.send(.setSubagents(enabled))
                applied += 1
            case .timelineCamera(let action):
                state.timelineBus.send(.camera(action: action))
                applied += 1
            case .timelinePlayback(let action, let speed, _):
                state.timelineBus.send(.playback(action: action, speed: speed.flatMap(TimelinePlaybackSpeed.init(rawValue:))))
                applied += 1

            case .searchRun(let query, let mode, _, _, _, _):
                state.searchQuery = query
                if let mode, let sm = SearchMode(rawValue: mode) {
                    state.searchMode = sm
                }
                state.selectedTab = .search
                Task { await state.performSearch() }
                applied += 1

            default:
                break
            }
        }
        state.drainTimelineCommands()
        return applied
    }
}
