import XCTest
import AgentVaultCore
@testable import AgentVaultApp

/// Used only on the main actor; callbacks simulate the real audio thread's events.
private final class TestMicrophone: VoiceCaptureDevice, @unchecked Sendable {
    var starts = 0
    var cancels = 0
    var onSilence: (@Sendable () -> Void)?
    var autoStops: [Bool] = []
    func start(autoStopOnSilence: Bool, silenceTimeoutSeconds: Double,
               onLevel: @escaping @Sendable (Float) -> Void,
               onPCMChunk: (@Sendable ([Float], Int) -> Void)?,
               onSilenceAutoStop: @escaping @Sendable () -> Void) throws {
        starts += 1
        autoStops.append(autoStopOnSilence)
        onSilence = onSilenceAutoStop
    }
    func stop() throws -> RecordedAudioCapture {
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
