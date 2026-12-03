import XCTest
@testable import AgentVaultCore

final class VoicePromptBuilderTests: XCTestCase {
    func testPromptInjectsLiveFacetsAndIsoTimestamp() {
        let ctx = VoiceContextSnapshot(
            currentTimeIso: "2026-12-03T04:15:00+08:00",
            activeTab: "timeline",
            availableHarnesses: ["claude-code", "codex"],
            availableMachines: ["m4"],
            machineDisplayNames: ["m4": "Konrad M4"],
            availableProjects: ["/Users/example/AgentVault"],
            availableModels: ["claude-sonnet-4-5"]
        )

        let prompt = VoicePromptBuilder.buildSystemPrompt(context: ctx)
        XCTAssertTrue(prompt.contains("current_time_iso: 2026-12-03T04:15:00+08:00"))
        XCTAssertTrue(prompt.contains("active_tab: timeline"))
        XCTAssertTrue(prompt.contains("available_harnesses: claude-code, codex"))
        XCTAssertTrue(prompt.contains("m4 (Konrad M4)"))
        XCTAssertTrue(prompt.contains("/Users/example/AgentVault"))
        XCTAssertTrue(prompt.contains("claude-sonnet-4-5"))
        XCTAssertTrue(prompt.contains("timeline_set_custom_range"))
    }
}
