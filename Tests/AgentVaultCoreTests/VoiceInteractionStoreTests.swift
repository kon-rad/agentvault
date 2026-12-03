import Foundation
import XCTest
@testable import AgentVaultCore

final class VoiceInteractionStoreTests: XCTestCase {
    func testVoiceInteractionInsertRecentAndMarkUndone() throws {
        let db = try VaultDatabase.inMemory()
        let store = VoiceInteractionStore(db: db)

        let rec = VoiceInteractionRecord(
            id: "turn-1",
            createdAt: 1_764_730_000,
            activeTab: "timeline",
            audioDurationMs: 2150,
            sttEngine: "apple-dictation",
            sttModel: "Apple SpeechAnalyzer (en-US)",
            sttLatencyMs: 120,
            rawTranscript: "show clawed harness",
            correctedTranscript: "show claude-code",
            llmProvider: "ollama",
            llmModel: "qwen2.5:7b-instruct",
            llmEndpoint: "http://127.0.0.1:11434/api/chat",
            llmLatencyMs: 340,
            rawLlmJson: "{\"commands\":[{\"op\":\"timeline_set_harnesses\",\"harnesses\":[\"claude-code\"]}]}",
            parsedCommandsJson: "[{\"op\":\"timeline_set_harnesses\",\"harnesses\":[\"claude-code\"]}]",
            executionStatus: .applied,
            appliedSummary: "Timeline: Claude Code only"
        )

        try store.insert(rec)
        let recent = try store.recent(limit: 10)
        XCTAssertEqual(recent.count, 1)
        XCTAssertEqual(recent[0], rec)

        try store.markUndone(id: "turn-1")
        let fetched = try store.fetch(id: "turn-1")
        XCTAssertEqual(fetched?.executionStatus, VoiceInteractionStatus.undone.rawValue)
    }

    func testVaultConfigVoiceYamlRoundTripAndLegacyCompatibility() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentvault-cfg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Legacy config without voice_stt / voice_llm loads cleanly with defaults
        let legacyURL = tempDir.appendingPathComponent("legacy.yaml")
        let legacyYAML = """
        embedding:
          mode: local
          endpoint: http://127.0.0.1:11434/api/embed
          model: nomic-embed-text
          openai_compatible: false
        """
        try legacyYAML.write(to: legacyURL, atomically: true, encoding: .utf8)
        let legacyLoaded = VaultConfig.load(from: legacyURL)
        XCTAssertEqual(legacyLoaded.embeddingModel, "nomic-embed-text")
        XCTAssertEqual(legacyLoaded.voice.sttEngine, .appleOnDevice)
        XCTAssertEqual(legacyLoaded.voice.silenceTimeoutSeconds, 3.0)
        XCTAssertEqual(legacyLoaded.voice.llmProvider, .ollama)

        // 2. Full round-trip with voice_stt and voice_llm
        let fullURL = tempDir.appendingPathComponent("full.yaml")
        var cfg = VaultConfig.default()
        cfg.voice = VoiceConfig(
            sttEngine: .parakeetLocal,
            sttLocale: "en-GB",
            sttModelPath: "/Users/example/models/parakeet.gguf",
            autoStopOnSilence: false,
            silenceTimeoutSeconds: 2.1,
            llmMode: .remote,
            llmProvider: .anthropic,
            llmEndpoint: URL(string: "https://api.anthropic.com/v1/messages")!,
            llmModel: "claude-haiku-4-5",
            llmApiKey: "sk-ant-test-123",
            llmTemperature: 0.0,
            llmTimeoutSeconds: 20.0
        )
        try cfg.save(to: fullURL)
        let loaded = VaultConfig.load(from: fullURL)
        XCTAssertEqual(loaded.voice, cfg.voice)
    }
}
