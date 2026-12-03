import ArgoSpeech
import XCTest
@testable import AgentVaultCore

final class VoiceCommandValidatorTests: XCTestCase {
    private let sampleContext = VoiceContextSnapshot(
        currentTimeIso: "2026-12-03T04:00:00Z",
        activeTab: "overview",
        availableHarnesses: ["claude-code", "codex", "hermes", "pi-agent", "agy"],
        availableMachines: ["m4-mac", "m1-max"],
        machineDisplayNames: ["m4-mac": "MacBook Pro", "m1-max": "Studio M1"],
        availableProjects: [
            "/Users/example/Workspace/Projects/agentvault/AgentVault",
            "/Users/example/Workspace/Areas/argo/argo-apps/argo/luminalog-oss"
        ],
        availableModels: ["claude-opus-4-5", "gpt-5.1-codex"]
    )

    func testDecodeStripsMarkdownFencesAndResolvesFuzzyProjectAndMachine() throws {
        let raw = """
        ```json
        {
          "commands": [
            {"op": "navigate_tab", "tab": "sessions"},
            {
              "op": "sessions_set_filters",
              "harness": "clawed",
              "machine": "MacBook Pro",
              "project": "agentvault",
              "errors_only": true,
              "sort": "cost_desc"
            }
          ],
          "summary": "Sessions for AgentVault on MacBook Pro with errors",
          "confidence": 0.94,
          "clarification": null
        }
        ```
        """

        let result = try VoiceCommandValidator.decodeAndValidate(rawJSON: raw, context: sampleContext)
        XCTAssertEqual(result.commands.count, 2)
        XCTAssertEqual(result.commands[0], .navigateTab(tab: .sessions))
        XCTAssertEqual(
            result.commands[1],
            .sessionsSetFilters(
                harness: "claude-code",
                machine: "m4-mac",
                project: "/Users/example/Workspace/Projects/agentvault/AgentVault",
                model: nil,
                range: nil,
                errorsOnly: true,
                includeSubagents: nil,
                sort: "cost_desc"
            )
        )
    }

    func testSwapsInvertedCustomTimelineRangeAndCapsOperations() throws {
        let raw = """
        {
          "commands": [
            {"op": "timeline_set_custom_range", "start_iso": "2026-12-03T00:00:00Z", "end_iso": "2026-11-03T00:00:00Z"},
            {"op": "sync_now"},
            {"op": "sync_now"},
            {"op": "sync_now"},
            {"op": "sync_now"},
            {"op": "sync_now"},
            {"op": "sync_now"},
            {"op": "sync_now"},
            {"op": "sync_now"},
            {"op": "sync_now"}
          ],
          "summary": "Custom range",
          "confidence": 1.2
        }
        """

        let result = try VoiceCommandValidator.decodeAndValidate(rawJSON: raw, context: sampleContext)
        XCTAssertEqual(result.commands.count, VoiceCommandValidator.maxOperationsPerTurn)
        XCTAssertEqual(result.confidence, 1.0)
        if case .timelineSetCustomRange(let startIso, let endIso) = result.commands[0] {
            XCTAssertLessThan(startIso, endIso)
        } else {
            XCTFail("Expected timelineSetCustomRange")
        }
    }

    func testRejectsUnknownOpCleanly() {
        let raw = """
        {"commands":[{"op":"delete_database"}],"summary":"bad","confidence":0.9}
        """
        XCTAssertThrowsError(try VoiceCommandValidator.decodeAndValidate(rawJSON: raw, context: sampleContext)) { err in
            guard case VoiceValidationError.invalidJSON = err else {
                return XCTFail("Expected invalidJSON error, got \(err)")
            }
        }
    }

    func testArgoSpeechContextProfileCorrectsDomainAliases() {
        let profile = VoiceSTTBridge.buildContextProfile(
            locale: "en-US",
            projects: sampleContext.availableProjects,
            machines: sampleContext.availableMachines,
            machineAliases: sampleContext.machineDisplayNames
        )
        let corrected = SpeechCorrector.correct("show only clawed harness and code x sessions", using: profile, locale: "en-US")
        XCTAssertEqual(corrected.correctedText, "show only claude-code and codex sessions")
        XCTAssertEqual(corrected.corrections.count, 2)
    }
}
