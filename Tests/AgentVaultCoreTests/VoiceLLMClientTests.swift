import Foundation
import XCTest
@testable import AgentVaultCore

private final class MockVoiceURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class VoiceLLMClientTests: XCTestCase {
    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockVoiceURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private let context = VoiceContextSnapshot(
        currentTimeIso: "2026-12-03T04:00:00Z",
        activeTab: "overview",
        availableHarnesses: ["claude-code", "codex", "hermes"]
    )

    func testFastPathMatchesTrivialCommands() {
        let res = VoiceFastPath.match(transcript: "Go to timeline!", activeTab: "overview")
        XCTAssertEqual(res?.commands, [.navigateTab(tab: .timeline)])

        let playRes = VoiceFastPath.match(transcript: "play", activeTab: "timeline")
        XCTAssertEqual(playRes?.commands, [.timelinePlayback(action: "play", speed: nil, autoSkipIdle: nil)])
    }

    func testOllamaRequestAndResponse() async throws {
        MockVoiceURLProtocol.handler = { req in
            XCTAssertEqual(req.url?.absoluteString, "http://127.0.0.1:11434/api/chat")
            let responseObj: [String: Any] = [
                "message": [
                    "role": "assistant",
                    "content": "{\"commands\":[{\"op\":\"navigate_tab\",\"tab\":\"timeline\"}],\"summary\":\"Opened Timeline\",\"confidence\":0.95}"
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: responseObj)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, data)
        }

        let cfg = VoiceConfig(llmProvider: .ollama, llmEndpoint: URL(string: "http://127.0.0.1:11434/api/chat")!, llmModel: "qwen2.5:7b-instruct")
        let client = VoiceLLMClient(config: cfg, session: makeMockSession())
        let res = try await client.translate(transcript: "switch to timeline", context: context, allowFastPath: false)
        XCTAssertEqual(res.response.commands, [.navigateTab(tab: .timeline)])
        XCTAssertFalse(res.usedFastPath)
    }

    func testOllamaRetriesWithoutFormatJSONOn501StructuredOutputUnavailable() async throws {
        var attempts = 0
        MockVoiceURLProtocol.handler = { req in
            attempts += 1
            if attempts == 1 {
                let errData = Data("{\"error\":\"structured output is unavailable\"}".utf8)
                let resp = HTTPURLResponse(url: req.url!, statusCode: 501, httpVersion: nil, headerFields: nil)!
                return (resp, errData)
            }
            let responseObj: [String: Any] = [
                "message": [
                    "role": "assistant",
                    "content": "<think>switching tab</think>{\"commands\":[{\"op\":\"navigate_tab\",\"tab\":\"timeline\"}],\"summary\":\"Opened Timeline\",\"confidence\":0.95}"
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: responseObj)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, data)
        }

        let cfg = VoiceConfig(llmProvider: .ollama, llmEndpoint: URL(string: "http://127.0.0.1:11434/api/chat")!, llmModel: "qwen3.8:27b")
        let client = VoiceLLMClient(config: cfg, session: makeMockSession())
        let res = try await client.translate(transcript: "switch to timeline", context: context, allowFastPath: false)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(res.response.commands, [.navigateTab(tab: .timeline)])
    }

    func testOpenAIMLXRequestAndResponse() async throws {
        MockVoiceURLProtocol.handler = { req in
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
            let responseObj: [String: Any] = [
                "choices": [[
                    "message": [
                        "content": "{\"commands\":[{\"op\":\"search_run\",\"query\":\"sqlite\",\"mode\":\"hybrid\"}],\"summary\":\"Hybrid search sqlite\",\"confidence\":0.9}"
                    ]
                ]]
            ]
            let data = try JSONSerialization.data(withJSONObject: responseObj)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, data)
        }

        let cfg = VoiceConfig(
            llmMode: .remote,
            llmProvider: .openAI,
            llmEndpoint: URL(string: "https://api.openai.com/v1/chat/completions")!,
            llmModel: "gpt-4o-mini",
            llmApiKey: "test-key"
        )
        let client = VoiceLLMClient(config: cfg, session: makeMockSession())
        let res = try await client.translate(transcript: "search sqlite", context: context, allowFastPath: false)
        XCTAssertEqual(res.response.commands, [.searchRun(query: "sqlite", mode: "hybrid", harness: nil, project: nil, kind: nil, range: nil)])
    }

    func testAnthropicPrefillBraceReassembly() async throws {
        MockVoiceURLProtocol.handler = { req in
            XCTAssertEqual(req.value(forHTTPHeaderField: "x-api-key"), "ant-key")
            XCTAssertEqual(req.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
            // Anthropic continues after assistant prefill "{"
            let responseObj: [String: Any] = [
                "content": [[
                    "type": "text",
                    "text": "\"commands\":[{\"op\":\"sync_now\"}],\"summary\":\"Syncing\",\"confidence\":0.99}"
                ]]
            ]
            let data = try JSONSerialization.data(withJSONObject: responseObj)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, data)
        }

        let cfg = VoiceConfig(
            llmMode: .remote,
            llmProvider: .anthropic,
            llmEndpoint: URL(string: "https://api.anthropic.com/v1/messages")!,
            llmModel: "claude-haiku-4-5",
            llmApiKey: "ant-key"
        )
        let client = VoiceLLMClient(config: cfg, session: makeMockSession())
        let res = try await client.translate(transcript: "sync everything", context: context, allowFastPath: false)
        XCTAssertEqual(res.response.commands, [.syncNow])
    }

    func testGeminiRequestAndResponse() async throws {
        MockVoiceURLProtocol.handler = { req in
            XCTAssertTrue(req.url?.absoluteString.contains("gemini-2.5-flash:generateContent") == true)
            XCTAssertTrue(req.url?.absoluteString.contains("key=gem-key") == true)
            let responseObj: [String: Any] = [
                "candidates": [[
                    "content": [
                        "parts": [[
                            "text": "{\"commands\":[{\"op\":\"dashboard_set_range\",\"range\":\"7d\"}],\"summary\":\"Overview 7D\",\"confidence\":0.92}"
                        ]]
                    ]
                ]]
            ]
            let data = try JSONSerialization.data(withJSONObject: responseObj)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, data)
        }

        let cfg = VoiceConfig(
            llmMode: .remote,
            llmProvider: .gemini,
            llmEndpoint: URL(string: "https://generativelanguage.googleapis.com/v1beta/models")!,
            llmModel: "gemini-2.5-flash",
            llmApiKey: "gem-key"
        )
        let client = VoiceLLMClient(config: cfg, session: makeMockSession())
        let res = try await client.translate(transcript: "show last week on overview", context: context, allowFastPath: false)
        XCTAssertEqual(res.response.commands, [.dashboardSetRange(range: "7d")])
    }

    func testLocalModelDiscoveryForOllamaAndMLX() async throws {
        MockVoiceURLProtocol.handler = { req in
            if req.url?.path == "/api/tags" {
                let obj: [String: Any] = [
                    "models": [
                        ["name": "qwen2.5:7b-instruct", "size": 4_700_000_000],
                        ["name": "llama3.2:3b", "size": 2_000_000_000]
                    ]
                ]
                let data = try JSONSerialization.data(withJSONObject: obj)
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            } else {
                let obj: [String: Any] = [
                    "data": [
                        ["id": "mlx-community/Qwen2.5-7B-Instruct-4bit"]
                    ]
                ]
                let data = try JSONSerialization.data(withJSONObject: obj)
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
        }

        let session = makeMockSession()
        let ollamaModels = try await VoiceLLMClient.discoverLocalModels(
            provider: .ollama,
            endpoint: URL(string: "http://127.0.0.1:11434/api/chat")!,
            session: session
        )
        XCTAssertEqual(ollamaModels.count, 2)
        XCTAssertEqual(ollamaModels[0].name, "llama3.2:3b")
        XCTAssertEqual(ollamaModels[1].name, "qwen2.5:7b-instruct")

        let mlxModels = try await VoiceLLMClient.discoverLocalModels(
            provider: .mlxOpenAICompat,
            endpoint: URL(string: "http://127.0.0.1:8080/v1/chat/completions")!,
            session: session
        )
        XCTAssertEqual(mlxModels.map(\.name), ["mlx-community/Qwen2.5-7B-Instruct-4bit"])
    }
}
