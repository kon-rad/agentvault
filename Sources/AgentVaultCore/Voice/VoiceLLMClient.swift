import Foundation

public enum VoiceLLMError: Error, LocalizedError, Sendable {
    case invalidEndpoint(String)
    case missingApiKey(VoiceLLMProviderKind)
    case httpError(Int, String)
    case emptyContent
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let msg): return "Invalid LLM endpoint: \(msg)"
        case .missingApiKey(let provider): return "API key required for \(provider.displayName). Add it in Settings."
        case .httpError(let code, let body):
            let snippet = body.prefix(240)
            return "LLM HTTP \(code): \(snippet)"
        case .emptyContent: return "LLM returned an empty message."
        case .networkError(let msg): return msg
        }
    }
}

public struct VoiceLLMTranslationResult: Codable, Equatable, Sendable {
    public var response: VoiceCommandResponse
    public var rawJSON: String
    public var latencyMs: Int
    public var usedFastPath: Bool

    public init(response: VoiceCommandResponse, rawJSON: String, latencyMs: Int, usedFastPath: Bool = false) {
        self.response = response
        self.rawJSON = rawJSON
        self.latencyMs = latencyMs
        self.usedFastPath = usedFastPath
    }
}

/// Deterministic ~1ms fast-path for trivial single-phrase transport & navigation commands.
public enum VoiceFastPath {
    public static func match(transcript: String, activeTab: String) -> VoiceCommandResponse? {
        let norm = transcript
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters)
        guard !norm.isEmpty else { return nil }

        switch norm {
        case "play", "resume", "start playback":
            if activeTab == "timeline" {
                return VoiceCommandResponse(commands: [.timelinePlayback(action: "play", speed: nil, autoSkipIdle: nil)], summary: "Timeline: play")
            }
        case "pause", "stop playback":
            if activeTab == "timeline" {
                return VoiceCommandResponse(commands: [.timelinePlayback(action: "pause", speed: nil, autoSkipIdle: nil)], summary: "Timeline: pause")
            }
        case "reset view", "reset camera":
            if activeTab == "timeline" {
                return VoiceCommandResponse(commands: [.timelineCamera(action: "reset")], summary: "Timeline: reset camera")
            }
        case "sync", "sync now", "refresh":
            return VoiceCommandResponse(commands: [.syncNow], summary: "Syncing sessions now")
        case "reset filters", "clear filters":
            return VoiceCommandResponse(commands: [.resetFilters(scope: "all")], summary: "Reset all filters")
        case "go to overview", "open overview", "overview", "dashboard":
            return VoiceCommandResponse(commands: [.navigateTab(tab: .overview)], summary: "Opened Overview")
        case "go to timeline", "open timeline", "timeline":
            return VoiceCommandResponse(commands: [.navigateTab(tab: .timeline)], summary: "Opened Timeline")
        case "go to embedding space", "open embedding space", "embedding space":
            return VoiceCommandResponse(commands: [.navigateTab(tab: .embeddingSpace)], summary: "Opened Embedding Space")
        case "go to sessions", "open sessions", "sessions":
            return VoiceCommandResponse(commands: [.navigateTab(tab: .sessions)], summary: "Opened Sessions")
        case "go to transcripts", "open transcripts", "transcripts":
            return VoiceCommandResponse(commands: [.navigateTab(tab: .transcripts)], summary: "Opened Transcripts")
        case "go to search", "open search", "search":
            return VoiceCommandResponse(commands: [.navigateTab(tab: .search)], summary: "Opened Search")
        case "go to settings", "open settings", "settings":
            return VoiceCommandResponse(commands: [.navigateTab(tab: .settings)], summary: "Opened Settings")
        case "enter immersive space", "go immersive", "open 3d space", "enter immersive":
            return VoiceCommandResponse(commands: [.spatialMode(action: "enter")], summary: "Entering Immersive Space")
        case "exit immersive", "exit immersive space", "back to 2d", "close immersive space":
            return VoiceCommandResponse(commands: [.spatialMode(action: "exit")], summary: "Exiting Immersive Space")
        case "switch to embedding space", "show embedding space in 3d", "3d embedding space":
            return VoiceCommandResponse(commands: [.spatialScene(scene: "embedding-space")], summary: "Switched to 3D Embedding Space")
        case "switch to timeline", "show timeline in 3d", "3d timeline":
            return VoiceCommandResponse(commands: [.spatialScene(scene: "timeline")], summary: "Switched to 3D Timeline")
        case "bring closer", "pull closer":
            return VoiceCommandResponse(commands: [.spatialTransform(action: "bring_closer")], summary: "Brought 3D scene closer")
        case "push back", "move back":
            return VoiceCommandResponse(commands: [.spatialTransform(action: "push_back")], summary: "Moved 3D scene further back")
        case "scale up", "make bigger", "zoom in":
            return VoiceCommandResponse(commands: [.spatialTransform(action: "scale_up")], summary: "Scaled 3D scene up")
        case "scale down", "make smaller", "zoom out":
            return VoiceCommandResponse(commands: [.spatialTransform(action: "scale_down")], summary: "Scaled 3D scene down")
        case "reset room", "reset space":
            return VoiceCommandResponse(commands: [.spatialTransform(action: "reset_room")], summary: "Reset 3D room position")
        default:
            break
        }
        return nil
    }
}

public final class VoiceLLMClient: Sendable {
    private let config: VoiceConfig
    private let session: URLSession

    public init(config: VoiceConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    public func translate(
        transcript: String,
        context: VoiceContextSnapshot,
        allowFastPath: Bool = true
    ) async throws -> VoiceLLMTranslationResult {
        let start = Date()
        if allowFastPath, let fast = VoiceFastPath.match(transcript: transcript, activeTab: context.activeTab) {
            let encoded = (try? JSONEncoder().encode(fast)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            let ms = max(1, Int(Date().timeIntervalSince(start) * 1000))
            return VoiceLLMTranslationResult(response: fast, rawJSON: encoded, latencyMs: ms, usedFastPath: true)
        }

        let systemPrompt = VoicePromptBuilder.buildSystemPrompt(context: context)
        let rawText = try await sendCompletionRequest(systemPrompt: systemPrompt, userPrompt: transcript)
        let latencyMs = Int(Date().timeIntervalSince(start) * 1000)
        let validated = try VoiceCommandValidator.decodeAndValidate(rawJSON: rawText, context: context)
        return VoiceLLMTranslationResult(response: validated, rawJSON: rawText, latencyMs: latencyMs, usedFastPath: false)
    }

    // MARK: - Provider Dispatch

    private func sendCompletionRequest(systemPrompt: String, userPrompt: String) async throws -> String {
        switch config.llmProvider {
        case .ollama:
            return try await callOllama(systemPrompt: systemPrompt, userPrompt: userPrompt)
        case .mlxOpenAICompat, .openAI, .openRouter, .customOpenAI:
            return try await callOpenAICompatible(systemPrompt: systemPrompt, userPrompt: userPrompt)
        case .anthropic:
            return try await callAnthropic(systemPrompt: systemPrompt, userPrompt: userPrompt)
        case .gemini:
            return try await callGemini(systemPrompt: systemPrompt, userPrompt: userPrompt)
        }
    }

    private func callOllama(systemPrompt: String, userPrompt: String) async throws -> String {
        do {
            return try await sendOllamaRequest(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                includeFormatJSON: true,
                includeThinkFalse: true
            )
        } catch VoiceLLMError.httpError(let code, let body) where code == 501 || code == 400 {
            let lower = body.lowercased()
            let structuredUnavailable = lower.contains("structured output") || lower.contains("format")
            let thinkUnsupported = lower.contains("think")
            if structuredUnavailable || thinkUnsupported || code == 501 {
                return try await sendOllamaRequest(
                    systemPrompt: systemPrompt,
                    userPrompt: userPrompt,
                    includeFormatJSON: !structuredUnavailable && code != 501,
                    includeThinkFalse: !thinkUnsupported
                )
            }
            throw VoiceLLMError.httpError(code, body)
        }
    }

    private func sendOllamaRequest(
        systemPrompt: String,
        userPrompt: String,
        includeFormatJSON: Bool,
        includeThinkFalse: Bool
    ) async throws -> String {
        var req = URLRequest(url: config.llmEndpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = config.llmTimeoutSeconds
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var payload: [String: Any] = [
            "model": config.llmModel,
            "stream": false,
            "options": [
                "temperature": config.llmTemperature
            ],
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ]
        ]
        if includeFormatJSON {
            payload["format"] = "json"
        }
        if includeThinkFalse {
            payload["think"] = false
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data = try await performRequest(req)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msg = obj["message"] as? [String: Any],
              let content = msg["content"] as? String,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VoiceLLMError.emptyContent
        }
        return content
    }

    private func callOpenAICompatible(systemPrompt: String, userPrompt: String) async throws -> String {
        if !config.llmProvider.isLocal && config.llmProvider != .customOpenAI {
            guard let key = config.llmApiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
                throw VoiceLLMError.missingApiKey(config.llmProvider)
            }
        }

        do {
            return try await sendOpenAICompatibleRequest(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                includeResponseFormat: true
            )
        } catch VoiceLLMError.httpError(let code, let body) where code == 400 || code == 501 {
            let lower = body.lowercased()
            if lower.contains("response_format") || lower.contains("structured") || code == 501 {
                return try await sendOpenAICompatibleRequest(
                    systemPrompt: systemPrompt,
                    userPrompt: userPrompt,
                    includeResponseFormat: false
                )
            }
            throw VoiceLLMError.httpError(code, body)
        }
    }

    private func sendOpenAICompatibleRequest(
        systemPrompt: String,
        userPrompt: String,
        includeResponseFormat: Bool
    ) async throws -> String {
        var req = URLRequest(url: config.llmEndpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = config.llmTimeoutSeconds
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = config.llmApiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }

        var payload: [String: Any] = [
            "model": config.llmModel,
            "temperature": config.llmTemperature,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ]
        ]
        if includeResponseFormat {
            payload["response_format"] = ["type": "json_object"]
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data = try await performRequest(req)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VoiceLLMError.emptyContent
        }
        return content
    }

    private func callAnthropic(systemPrompt: String, userPrompt: String) async throws -> String {
        guard let key = config.llmApiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            throw VoiceLLMError.missingApiKey(.anthropic)
        }

        var req = URLRequest(url: config.llmEndpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = config.llmTimeoutSeconds
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let payload: [String: Any] = [
            "model": config.llmModel,
            "max_tokens": 1024,
            "temperature": config.llmTemperature,
            "system": systemPrompt,
            "messages": [
                ["role": "user", "content": userPrompt],
                ["role": "assistant", "content": "{"]
            ]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data = try await performRequest(req)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let blocks = obj["content"] as? [[String: Any]],
              let text = blocks.compactMap({ $0["text"] as? String }).first else {
            throw VoiceLLMError.emptyContent
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("{") ? trimmed : "{" + trimmed
    }

    private func callGemini(systemPrompt: String, userPrompt: String) async throws -> String {
        guard let key = config.llmApiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            throw VoiceLLMError.missingApiKey(.gemini)
        }

        let endpointStr = config.llmEndpoint.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fullURLString: String
        if endpointStr.contains(":generateContent") {
            fullURLString = endpointStr
        } else {
            fullURLString = "\(endpointStr)/\(config.llmModel):generateContent"
        }
        guard var comps = URLComponents(string: fullURLString) else {
            throw VoiceLLMError.invalidEndpoint(fullURLString)
        }
        var items = comps.queryItems ?? []
        if !items.contains(where: { $0.name == "key" }) {
            items.append(URLQueryItem(name: "key", value: key))
        }
        comps.queryItems = items
        guard let finalURL = comps.url else {
            throw VoiceLLMError.invalidEndpoint(fullURLString)
        }

        var req = URLRequest(url: finalURL)
        req.httpMethod = "POST"
        req.timeoutInterval = config.llmTimeoutSeconds
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let payload: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": systemPrompt]]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [["text": userPrompt]]
                ]
            ],
            "generationConfig": [
                "responseMimeType": "application/json",
                "temperature": config.llmTemperature
            ]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data = try await performRequest(req)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = obj["candidates"] as? [[String: Any]],
              let first = candidates.first,
              let content = first["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]],
              let text = parts.compactMap({ $0["text"] as? String }).first,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VoiceLLMError.emptyContent
        }
        return text
    }

    private func performRequest(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            let host = request.url?.host ?? "endpoint"
            let port = request.url?.port.map { ":\($0)" } ?? ""
            throw VoiceLLMError.networkError("Unreachable at \(host)\(port): \(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw VoiceLLMError.networkError("Invalid HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw VoiceLLMError.httpError(http.statusCode, body)
        }
        return data
    }

    // MARK: - On-Device Local Model Auto-Discovery

    /// Queries Ollama (`GET /api/tags`) or MLX / LM Studio (`GET /v1/models`) for models installed on this Mac.
    public static func discoverLocalModels(
        provider: VoiceLLMProviderKind,
        endpoint: URL,
        session: URLSession = .shared
    ) async throws -> [DiscoveredLLMModel] {
        guard let scheme = endpoint.scheme, let host = endpoint.host else {
            throw VoiceLLMError.invalidEndpoint(endpoint.absoluteString)
        }
        let portSuffix = endpoint.port.map { ":\($0)" } ?? ""
        let base = "\(scheme)://\(host)\(portSuffix)"

        switch provider {
        case .ollama:
            guard let url = URL(string: "\(base)/api/tags") else {
                throw VoiceLLMError.invalidEndpoint(base)
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 4.0
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw VoiceLLMError.networkError("Ollama did not respond at \(base)/api/tags")
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = obj["models"] as? [[String: Any]] else {
                return []
            }
            return models.compactMap { entry -> DiscoveredLLMModel? in
                guard let name = entry["name"] as? String, !name.isEmpty else { return nil }
                let size = (entry["size"] as? NSNumber)?.int64Value
                return DiscoveredLLMModel(id: name, name: name, sizeBytes: size, provider: .ollama)
            }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        case .mlxOpenAICompat, .customOpenAI:
            guard let url = URL(string: "\(base)/v1/models") else {
                throw VoiceLLMError.invalidEndpoint(base)
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 4.0
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw VoiceLLMError.networkError("Local OpenAI-compatible server did not respond at \(base)/v1/models")
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = obj["data"] as? [[String: Any]] else {
                return []
            }
            return list.compactMap { entry -> DiscoveredLLMModel? in
                guard let id = entry["id"] as? String, !id.isEmpty else { return nil }
                return DiscoveredLLMModel(id: id, name: id, sizeBytes: nil, provider: provider)
            }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        default:
            return []
        }
    }
}
