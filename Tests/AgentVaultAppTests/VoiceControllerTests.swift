import XCTest
import ArgoSpeech
import AgentVaultCore
@testable import AgentVaultApp

/// Used only on the main actor; callbacks simulate the real audio thread's events.
private final class TestMicrophone: VoiceCaptureDevice, @unchecked Sendable {
    var starts = 0
    var noAudioCaptured = false
    var cancels = 0
    var onSilence: (@Sendable () -> Void)?
    var autoStops: [Bool] = []
    var onPCM: (@Sendable ([Float], Int) -> Void)?
    var recognizedSpeechCount = 0
    func recognizeSpeech() { recognizedSpeechCount += 1 }
    func start(autoStopOnSilence: Bool, silenceTimeoutSeconds: Double,
               onLevel: @escaping @Sendable (Float) -> Void,
               onPCMChunk: (@Sendable ([Float], Int) -> Void)?,
               onSilenceAutoStop: @escaping @Sendable () -> Void) throws {
        starts += 1
        autoStops.append(autoStopOnSilence)
        onSilence = onSilenceAutoStop
        onPCM = onPCMChunk
    }
    func stop() throws -> RecordedAudioCapture {
        if noAudioCaptured { throw VoiceAudioRecorderError.noAudioCaptured }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try Data().write(to: url)
        return RecordedAudioCapture(wavURL: url, durationMs: 1000, sampleCount: 16000)
    }
    func cancel() { cancels += 1 }
}

@MainActor
final class VoiceControllerTests: XCTestCase {
    private func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(predicate(), file: file, line: line)
    }

    private func transcript() -> VoiceTranscriptionResult {
        VoiceTranscriptionResult(rawText: "timeline", correctedText: "timeline", engineId: "test", modelName: nil, latencyMs: 0)
    }

    func testTwoCommandsRearmWithoutAnotherToggleAndPreserveUndo() async throws {
        let state = AppState(database: try .inMemory(), automaticallySync: false)
        let mic = TestMicrophone()
        var turn = 0
        let controller = VoiceController(appState: state, recorder: mic, microphonePermission: { true }, liveStreamEnabled: false,
            transcribe: { _, _, _ in self.transcript() },
            translate: { _, _, _ in
                turn += 1
                return VoiceLLMTranslationResult(response: .init(commands: [.navigateTab(tab: turn == 1 ? .timeline : .search)], summary: "Done"), rawJSON: "{}", latencyMs: 0)
            })
        defer { controller.cancelRecording() }
        controller.toggleRecording()
        try await waitUntil { mic.starts == 1 }
        let oldSilenceCallback = mic.onSilence
        mic.onSilence?()
        try await waitUntil { mic.starts == 2 }
        oldSilenceCallback?()
        await Task.yield()
        XCTAssertEqual(mic.starts, 2)
        XCTAssertTrue(controller.phase.isRecording)
        XCTAssertTrue(controller.isVoiceEnabled)
        XCTAssertEqual(state.selectedTab, .timeline)
        XCTAssertEqual(controller.recentInteractions.count, 1)
        XCTAssertTrue(controller.canUndo)
        guard case .applied = controller.displayPhase else { return XCTFail("Result must remain visible while listening resumes") }
        controller.undoLastCommand()
        XCTAssertTrue(controller.phase.isRecording)
        XCTAssertTrue(controller.isVoiceEnabled)
        mic.onSilence?()
        try await waitUntil { mic.starts == 3 }
        XCTAssertEqual(state.selectedTab, .search)
        XCTAssertEqual(controller.recentInteractions.count, 2)
        XCTAssertEqual(mic.autoStops, [true, true, true])
        controller.toggleRecording()
        XCTAssertFalse(controller.isVoiceEnabled)
        XCTAssertEqual(controller.phase, .idle)
    }

    func testSTTFailureRearmsInsteadOfTurningVoiceOff() async throws {
        let state = AppState(database: try .inMemory(), automaticallySync: false)
        let mic = TestMicrophone()
        let controller = VoiceController(appState: state, recorder: mic, microphonePermission: { true }, liveStreamEnabled: false,
            transcribe: { _, _, _ in throw VoiceSTTError.emptyTranscript })
        defer { controller.cancelRecording() }
        controller.toggleRecording()
        try await waitUntil { mic.starts == 1 }
        mic.onSilence?()
        try await waitUntil { mic.starts == 2 }
        XCTAssertTrue(controller.isVoiceEnabled)
        XCTAssertEqual(controller.recentInteractions.first?.executionStatus, VoiceInteractionStatus.sttError.rawValue)
    }

    func testClarificationAndLLMFailureBothRearm() async throws {
        let state = AppState(database: try .inMemory(), automaticallySync: false)
        let mic = TestMicrophone()
        var turn = 0
        let controller = VoiceController(appState: state, recorder: mic, microphonePermission: { true }, liveStreamEnabled: false,
            transcribe: { _, _, _ in self.transcript() }, translate: { _, _, _ in
                turn += 1
                if turn == 2 { throw VoiceLLMError.emptyContent }
                return VoiceLLMTranslationResult(response: .init(commands: [.noop], summary: "Clarify", clarification: "Which view?"), rawJSON: "{}", latencyMs: 0)
            })
        defer { controller.cancelRecording() }
        controller.toggleRecording()
        try await waitUntil { mic.starts == 1 }
        mic.onSilence?()
        try await waitUntil { mic.starts == 2 }
        XCTAssertEqual(controller.recentInteractions.first?.executionStatus, VoiceInteractionStatus.clarification.rawValue)
        mic.onSilence?()
        try await waitUntil { mic.starts == 3 }
        XCTAssertTrue(controller.isVoiceEnabled)
        XCTAssertTrue(controller.recentInteractions.contains { $0.executionStatus == VoiceInteractionStatus.llmError.rawValue })
    }

    func testTurningOffDuringPermissionRequestNeverStartsMicrophone() async throws {
        let state = AppState(database: try .inMemory(), automaticallySync: false)
        let mic = TestMicrophone()
        var permission: CheckedContinuation<Bool, Never>?
        let controller = VoiceController(appState: state, recorder: mic, microphonePermission: {
            await withCheckedContinuation { permission = $0 }
        }, liveStreamEnabled: false)
        controller.toggleRecording()
        try await waitUntil { permission != nil }
        controller.toggleRecording()
        permission?.resume(returning: true)
        await Task.yield()
        XCTAssertFalse(controller.isVoiceEnabled)
        XCTAssertFalse(controller.isStartingRecording)
        XCTAssertEqual(mic.starts, 0)
    }

    func testTurningOffDuringTranslationPreventsLateCommandAndRestart() async throws {
        let state = AppState(database: try .inMemory(), automaticallySync: false)
        let before = state.selectedTab
        let mic = TestMicrophone()
        var pending: CheckedContinuation<VoiceLLMTranslationResult, Never>?
        let controller = VoiceController(appState: state, recorder: mic, microphonePermission: { true }, liveStreamEnabled: false,
            transcribe: { _, _, _ in self.transcript() }, translate: { _, _, _ in
                await withCheckedContinuation { pending = $0 }
            })
        controller.toggleRecording()
        try await waitUntil { mic.starts == 1 }
        mic.onSilence?()
        try await waitUntil { pending != nil }
        controller.toggleRecording()
        pending?.resume(returning: VoiceLLMTranslationResult(response: .init(commands: [.navigateTab(tab: .search)], summary: "Search"), rawJSON: "{}", latencyMs: 0))
        await Task.yield()
        XCTAssertEqual(state.selectedTab, before)
        XCTAssertFalse(controller.isVoiceEnabled)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertEqual(mic.starts, 1)
        XCTAssertTrue(controller.recentInteractions.isEmpty)
    }

    func testDeniedPermissionTurnsSwitchOffWithoutRetryLoop() async throws {
        let state = AppState(database: try .inMemory(), automaticallySync: false)
        let mic = TestMicrophone()
        let controller = VoiceController(appState: state, recorder: mic, microphonePermission: { false }, liveStreamEnabled: false)
        controller.toggleRecording()
        try await waitUntil { !controller.isStartingRecording }
        XCTAssertFalse(controller.isVoiceEnabled)
        XCTAssertEqual(mic.starts, 0)
        guard case .failed = controller.phase else { return XCTFail("Expected permission error") }
    }

    func testPushToTalkRemainsOneShot() async throws {
        let state = AppState(database: try .inMemory(), automaticallySync: false)
        let mic = TestMicrophone()
        let controller = VoiceController(appState: state, recorder: mic, microphonePermission: { true }, liveStreamEnabled: false,
            transcribe: { _, _, _ in self.transcript() }, translate: { _, _, _ in
                VoiceLLMTranslationResult(response: .init(commands: [.navigateTab(tab: .timeline)], summary: "Timeline"), rawJSON: "{}", latencyMs: 0)
            })
        defer { controller.cancelRecording() }
        controller.startRecording(autoStopOnSilence: false)
        try await waitUntil { mic.starts == 1 }
        controller.stopAndProcess()
        try await waitUntil { !controller.recentInteractions.isEmpty }
        XCTAssertFalse(controller.isVoiceEnabled)
        XCTAssertEqual(mic.starts, 1)
        XCTAssertEqual(mic.autoStops, [false])
    }
}

private actor ControlledPauseClock {
    private var pending: [UUID: CheckedContinuation<Void, Error>] = [:]
    private(set) var requested = 0
    private(set) var delays: [Duration] = []
    var hasReplacementPause: Bool { requested == 2 && pending.count == 1 }

    func sleep(for delay: Duration? = nil) async throws {
        if let delay { delays.append(delay) }
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                requested += 1
                pending[id] = continuation
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }
    private func cancel(_ id: UUID) { pending.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
    func fire() {
        let callbacks = Array(pending.values)
        pending.removeAll()
        for callback in callbacks { callback.resume() }
    }
}

private actor PreviewSpeechStream: SpeechStream {
    nonisolated let results: AsyncThrowingStream<SpeechResult, Error>
    nonisolated let output: AsyncThrowingStream<SpeechResult, Error>.Continuation
    var received: [Float] = []
    init() {
        let channel = AsyncThrowingStream<SpeechResult, Error>.makeStream()
        results = channel.stream
        output = channel.continuation
    }
    func feed(samples: [Float], sampleRate: Int) async throws { received += samples }
    func finish() async throws { output.finish() }
    nonisolated func words(_ text: String) {
        output.yield(SpeechResult(rawText: text, correctedText: text, engineID: "preview", modelRevision: "test"))
    }
}

extension VoiceControllerTests {
    func testDefaultLongerPausePreservesFullInputForProcessing() async throws {
        let state = AppState(database: try .inMemory(), automaticallySync: false)
        state.vaultConfig.voice = VoiceConfig()
        let mic = TestMicrophone()
        let stream = PreviewSpeechStream()
        let clock = ControlledPauseClock()
        let fullText = "Show the timeline for the last thirty days and include every session from the current project with all harnesses visible"
        var submitted = ""
        let controller = VoiceController(appState: state, recorder: mic, microphonePermission: { true },
            pauseSleep: { delay in try await clock.sleep(for: delay) }, streamFactory: { _, _ in stream },
            translate: { text, _, _ in
                submitted = text
                return VoiceLLMTranslationResult(response: .init(commands: [.noop], summary: "Checked"), rawJSON: "{}", latencyMs: 0)
            })
        defer { controller.cancelRecording(); Task { await clock.fire() } }
        controller.toggleRecording()
        try await waitUntil { mic.starts == 1 }
        stream.words(fullText)
        try await waitUntil { controller.liveTranscript == fullText }
        try await waitUntilAsync { await clock.requested == 1 }
        let delays = await clock.delays
        XCTAssertEqual(delays, [.seconds(3)])
        XCTAssertTrue(submitted.isEmpty)
        await clock.fire()
        try await waitUntil { mic.starts == 2 }
        XCTAssertEqual(submitted, fullText)
        XCTAssertEqual(controller.lastSubmittedTranscript, fullText)
    }

    private func waitUntilAsync(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await predicate()) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let satisfied = await predicate()
        XCTAssertTrue(satisfied)
    }

    func testLiveWordsAppearBeforeModelAndPauseSendsExactlyOnce() async throws {
        let state = AppState(database: try .inMemory(), automaticallySync: false)
        let mic = TestMicrophone()
        let stream = PreviewSpeechStream()
        let clock = ControlledPauseClock()
        var sent: [String] = []
        let controller = VoiceController(appState: state, recorder: mic, microphonePermission: { true },
            pauseTimeout: .milliseconds(180), pauseSleep: { _ in try await clock.sleep() },
            streamFactory: { _, _ in stream },
            transcribe: { _, _, _ in XCTFail("Recognized words should not require batch STT"); return self.transcript() },
            translate: { text, _, _ in
                sent.append(text)
                return VoiceLLMTranslationResult(response: .init(commands: [.navigateTab(tab: .timeline)], summary: "Timeline"), rawJSON: "{}", latencyMs: 0)
            })
        defer { controller.cancelRecording(); Task { await clock.fire() } }
        controller.toggleRecording()
        try await waitUntil { mic.starts == 1 }
        mic.onSilence?()
        await clock.fire()
        XCTAssertTrue(sent.isEmpty)
        for value in [Float(0.001), 0.002, 0.003] { mic.onPCM?([value], 16_000) }
        try await waitUntilAsync { await stream.received.count == 3 }
        let received = await stream.received
        XCTAssertEqual(received, [0.001, 0.002, 0.003])
        stream.words("show")
        try await waitUntil { controller.liveTranscript == "show" }
        try await waitUntilAsync { await clock.requested == 1 }
        XCTAssertTrue(sent.isEmpty)
        stream.words("show the timeline")
        try await waitUntil { controller.liveTranscript == "show the timeline" }
        try await waitUntilAsync { await clock.hasReplacementPause }
        XCTAssertTrue(sent.isEmpty, "New words replace the pending pause, without sending")
        await clock.fire()
        try await waitUntil { mic.starts == 2 }
        XCTAssertEqual(sent, ["show the timeline"])
        XCTAssertEqual(controller.lastSubmittedTranscript, "show the timeline")
        XCTAssertEqual(state.selectedTab, .timeline)
        XCTAssertTrue(controller.isVoiceEnabled)
        XCTAssertGreaterThan(mic.recognizedSpeechCount, 0)
    }

    func testRecognizedWordsSubmitEvenWhenQuietWAVCaptureIsEmpty() async throws {
        let state = AppState(database: try .inMemory(), automaticallySync: false)
        let mic = TestMicrophone()
        mic.noAudioCaptured = true
        let stream = PreviewSpeechStream()
        var sent: [String] = []
        let controller = VoiceController(appState: state, recorder: mic, microphonePermission: { true },
            pauseTimeout: .milliseconds(50), streamFactory: { _, _ in stream },
            translate: { text, _, _ in
                sent.append(text)
                return VoiceLLMTranslationResult(response: .init(commands: [.navigateTab(tab: .search)], summary: "Search"), rawJSON: "{}", latencyMs: 0)
            })
        defer { controller.cancelRecording() }
        controller.toggleRecording()
        try await waitUntil { mic.starts == 1 }
        stream.words("search")
        try await waitUntil { mic.starts == 2 }
        XCTAssertEqual(sent, ["search"])
        XCTAssertEqual(state.selectedTab, .search)
    }

    func testTurningOffCancelsPendingTranscriptPause() async throws {
        let state = AppState(database: try .inMemory(), automaticallySync: false)
        let mic = TestMicrophone()
        let stream = PreviewSpeechStream()
        let clock = ControlledPauseClock()
        var sent = 0
        let controller = VoiceController(appState: state, recorder: mic, microphonePermission: { true },
            pauseSleep: { _ in try await clock.sleep() }, streamFactory: { _, _ in stream },
            translate: { _, _, _ in sent += 1; throw VoiceLLMError.emptyContent })
        defer { controller.cancelRecording(); Task { await clock.fire() } }
        controller.toggleRecording()
        try await waitUntil { mic.starts == 1 }
        stream.words("search")
        try await waitUntil { controller.liveTranscript == "search" }
        try await waitUntilAsync { await clock.requested == 1 }
        controller.cancelRecording()
        await clock.fire()
        await Task.yield()
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(controller.phase, .idle)
    }

    func testLiveRecognitionFailureIsVisibleAndStopsInsteadOfPretendingToListen() async throws {
        let state = AppState(database: try .inMemory(), automaticallySync: false)
        let mic = TestMicrophone()
        let stream = PreviewSpeechStream()
        let controller = VoiceController(appState: state, recorder: mic, microphonePermission: { true }, streamFactory: { _, _ in stream })
        controller.toggleRecording()
        try await waitUntil { mic.starts == 1 }
        stream.output.finish(throwing: VoiceSTTError.speechRecognizerUnavailable)
        try await waitUntil { !controller.isVoiceEnabled }
        guard case .failed(let error) = controller.phase else { return XCTFail("Expected visible recognition failure") }
        XCTAssertTrue(error.contains("Speech recognition failed"))
    }
}
