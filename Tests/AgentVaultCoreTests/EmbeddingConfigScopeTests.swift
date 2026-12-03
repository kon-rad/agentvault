import AgentVaultCore
import XCTest

final class EmbeddingConfigScopeTests: XCTestCase {
    func testVoiceSectionCannotOverrideEmbeddingDestination() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try """
        embedding:
          mode: local
          endpoint: http://127.0.0.1:11434/api/embed
          model: passage-model
        voice_llm:
          mode: remote
          endpoint: https://voice.invalid/api/chat
          model: voice-model
          api_key: dummy
        """.write(to: url, atomically: true, encoding: .utf8)
        let config = VaultConfig.load(from: url)
        XCTAssertEqual(config.embeddingMode, .local)
        XCTAssertEqual(config.embeddingEndpoint.absoluteString, "http://127.0.0.1:11434/api/embed")
        XCTAssertEqual(config.embeddingModel, "passage-model")
        XCTAssertNil(config.embeddingApiKey)
    }
}
