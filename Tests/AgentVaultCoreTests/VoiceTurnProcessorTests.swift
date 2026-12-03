import XCTest
@testable import AgentVaultCore

final class VoiceTurnProcessorTests: XCTestCase {
    func testListeningDoesNotCountAsProcessing() {
        XCTAssertFalse(VoiceSessionPhase.recording(level: 0.2, partial: "hello").isProcessing)
        XCTAssertTrue(VoiceSessionPhase.transcribing.isProcessing)
        XCTAssertTrue(VoiceSessionPhase.thinking(transcript: "hello").isProcessing)
        XCTAssertFalse(VoiceSessionPhase.idle.isProcessing)
    }

    func testNeutralTurnCanUseCommandProcessorWithoutAnAudioOrUIModel() async throws {
        let context = VoiceContextSnapshot(currentTimeIso: "2026-12-03T14:00:00Z", activeTab: "timeline",
            availableHarnesses: [], availableMachines: [], machineDisplayNames: [:], availableProjects: [], availableModels: [])
        let turn = VoiceTurnInput(transcript: "play", context: context)
        let result = try await VoiceCommandTurnProcessor(config: VoiceConfig()).process(turn)
        XCTAssertTrue(result.usedFastPath)
        XCTAssertEqual(result.response.commands, [.timelinePlayback(action: "play", speed: nil, autoSkipIdle: nil)])
        XCTAssertEqual(turn.transcript, "play")
    }
}
