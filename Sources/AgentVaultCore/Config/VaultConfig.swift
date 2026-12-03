import Foundation

public enum EmbeddingDeploymentMode: String, CaseIterable, Identifiable, Sendable {
    case local = "local"
    case remote = "remote"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .local: return "Local"
        case .remote: return "Remote"
        }
    }
}

public struct ExternalSourceConfig: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public var name: String
    public var command: String
    public var args: [String]
    public var enabled: Bool
    public var intervalSeconds: Int

    public init(
        name: String,
        command: String,
        args: [String] = [],
        enabled: Bool = true,
        intervalSeconds: Int = 900
    ) {
        self.name = name
        self.command = command
        self.args = args
        self.enabled = enabled
        self.intervalSeconds = max(30, intervalSeconds)
    }
}

public enum VoiceLLMProviderKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case ollama
    case mlxOpenAICompat = "mlx_openai_compat"
    case openAI = "openai"
    case anthropic
    case gemini
    case openRouter = "openrouter"
    case customOpenAI = "custom_openai"

    public var id: String { rawValue }

    public var isLocal: Bool {
        self == .ollama || self == .mlxOpenAICompat
    }

    public var displayName: String {
        switch self {
        case .ollama: return "Ollama (Local)"
        case .mlxOpenAICompat: return "MLX / LM Studio (Local)"
        case .openAI: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .gemini: return "Google Gemini"
        case .openRouter: return "OpenRouter"
        case .customOpenAI: return "Custom OpenAI-Compatible"
        }
    }

    public var defaultEndpoint: URL {
        switch self {
        case .ollama: return URL(string: "http://127.0.0.1:11434/api/chat")!
        case .mlxOpenAICompat: return URL(string: "http://127.0.0.1:8080/v1/chat/completions")!
        case .openAI: return URL(string: "https://api.openai.com/v1/chat/completions")!
        case .anthropic: return URL(string: "https://api.anthropic.com/v1/messages")!
        case .gemini: return URL(string: "https://generativelanguage.googleapis.com/v1beta/models")!
        case .openRouter: return URL(string: "https://openrouter.ai/api/v1/chat/completions")!
        case .customOpenAI: return URL(string: "https://api.openai.com/v1/chat/completions")!
        }
    }

    public var defaultModel: String {
        switch self {
        case .ollama: return "qwen2.5:7b-instruct"
        case .mlxOpenAICompat: return "mlx-community/Qwen2.5-7B-Instruct-4bit"
        case .openAI: return "gpt-4o-mini"
        case .anthropic: return "claude-haiku-4-5"
        case .gemini: return "gemini-2.5-flash"
        case .openRouter: return "openai/gpt-4o-mini"
        case .customOpenAI: return "gpt-4o-mini"
        }
    }
}

public enum VoiceSTTEngineKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case appleOnDevice = "apple_on_device"
    case parakeetLocal = "parakeet_local"
    case remoteWhisper = "remote_whisper"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleOnDevice: return "Apple On-Device (ArgoSpeech)"
        case .parakeetLocal: return "Parakeet Local GGUF (ArgoSpeech)"
        case .remoteWhisper: return "Remote Whisper API"
        }
    }
}

public struct VoiceConfig: Equatable, Sendable {
    public static let defaultSilenceTimeoutSeconds: Double = 3.0
    public var sttEngine: VoiceSTTEngineKind
    public var sttLocale: String
    /// Optional path to a user-selected local GGUF/STT model file on disk.
    public var sttModelPath: String?
    public var sttRemoteEndpoint: URL
    public var sttRemoteModel: String
    public var sttRemoteApiKey: String?
    public var autoStopOnSilence: Bool
    public var silenceTimeoutSeconds: Double

    public var llmMode: EmbeddingDeploymentMode
    public var llmProvider: VoiceLLMProviderKind
    public var llmEndpoint: URL
    public var llmModel: String
    public var llmApiKey: String?
    public var llmTemperature: Double
    public var llmTimeoutSeconds: Double

    public init(
        sttEngine: VoiceSTTEngineKind = .appleOnDevice,
        sttLocale: String = "en-US",
        sttModelPath: String? = nil,
        sttRemoteEndpoint: URL = URL(string: "https://api.openai.com/v1/audio/transcriptions")!,
        sttRemoteModel: String = "whisper-1",
        sttRemoteApiKey: String? = nil,
        autoStopOnSilence: Bool = true,
        silenceTimeoutSeconds: Double = VoiceConfig.defaultSilenceTimeoutSeconds,
        llmMode: EmbeddingDeploymentMode = .local,
        llmProvider: VoiceLLMProviderKind = .ollama,
        llmEndpoint: URL = URL(string: "http://127.0.0.1:11434/api/chat")!,
        llmModel: String = "qwen2.5:7b-instruct",
        llmApiKey: String? = nil,
        llmTemperature: Double = 0.0,
        llmTimeoutSeconds: Double = 15.0
    ) {
        self.sttEngine = sttEngine
        self.sttLocale = sttLocale
        self.sttModelPath = sttModelPath
        self.sttRemoteEndpoint = sttRemoteEndpoint
        self.sttRemoteModel = sttRemoteModel
        self.sttRemoteApiKey = sttRemoteApiKey
        self.autoStopOnSilence = autoStopOnSilence
        self.silenceTimeoutSeconds = min(max(silenceTimeoutSeconds, 0.5), 5.0)
        self.llmMode = llmMode
        self.llmProvider = llmProvider
        self.llmEndpoint = llmEndpoint
        self.llmModel = llmModel
        self.llmApiKey = llmApiKey
        self.llmTemperature = llmTemperature
        self.llmTimeoutSeconds = min(max(llmTimeoutSeconds, 3.0), 120.0)
    }
}

public struct VaultConfig: Sendable, Equatable {
    public var embeddingMode: EmbeddingDeploymentMode
    public var embeddingEndpoint: URL
    public var embeddingModel: String
    public var embeddingOpenAICompatible: Bool
    public var embeddingApiKey: String?
    /// Configurable display names keyed by raw `sessions.machine` ID (e.g. `mac` -> `"MacBook Pro"`).
    public var machines: [String: String]
    /// User-configured external sync commands executed natively by `SyncEngine` and `av sync`.
    public var externalSources: [ExternalSourceConfig]
    /// Voice control STT and command-translation LLM configuration.
    public var voice: VoiceConfig

    public init(
        embeddingMode: EmbeddingDeploymentMode = .local,
        embeddingEndpoint: URL = URL(string: "http://127.0.0.1:11434/api/embed")!,
        embeddingModel: String = "intfloat/multilingual-e5-large-instruct:latest",
        embeddingOpenAICompatible: Bool = false,
        embeddingApiKey: String? = nil,
        machines: [String: String] = [:],
        externalSources: [ExternalSourceConfig] = [],
        voice: VoiceConfig = VoiceConfig()
    ) {
        self.embeddingMode = embeddingMode
        self.embeddingEndpoint = embeddingEndpoint
        self.embeddingModel = embeddingModel
        self.embeddingOpenAICompatible = embeddingOpenAICompatible
        self.embeddingApiKey = embeddingApiKey
        self.machines = machines
        self.externalSources = externalSources
        self.voice = voice
    }

    public func machineDisplayName(for machineId: String) -> String {
        if let configured = machines[machineId]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty {
            return configured
        }
        return machineId
    }

    public static func defaultConfigURL() -> URL {
        VaultDatabase.defaultDirectoryURL().appendingPathComponent("config.yaml")
    }

    public static func `default`() -> VaultConfig {
        VaultConfig()
    }

    public static func load(from url: URL = defaultConfigURL()) -> VaultConfig {
        var cfg = VaultConfig.default()
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? cfg.save(to: url)
            return cfg
        }

        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            return cfg
        }

        enum Section { case root, embedding, machines, externalSources, voiceSTT, voiceLLM }
        var section: Section = .root
        var currentExternal: ExternalSourceConfig?
        var inArgsList = false
        var sawEmbeddingMode = false

        func flushCurrentExternal() {
            if let ext = currentExternal, !ext.name.isEmpty, !ext.command.isEmpty {
                cfg.externalSources.append(ext)
            }
            currentExternal = nil
            inArgsList = false
        }

        for rawSub in content.split(separator: "\n", omittingEmptySubsequences: false) {
            let rawLine = String(rawSub)
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            let indent = rawLine.prefix { $0 == " " }.count

            // Top-level section headers
            if indent == 0 {
                flushCurrentExternal()
                if trimmed == "embedding:" {
                    section = .embedding
                    continue
                } else if trimmed == "machines:" {
                    section = .machines
                    continue
                } else if trimmed == "external_sources:" {
                    section = .externalSources
                    continue
                } else if trimmed == "voice_stt:" {
                    section = .voiceSTT
                    continue
                } else if trimmed == "voice_llm:" {
                    section = .voiceLLM
                    continue
                } else {
                    section = .root
                }
            }

            switch section {
            case .root, .embedding:
                guard let (key, val) = parseKeyValue(trimmed) else { continue }
                switch key {
                case "mode":
                    if let m = EmbeddingDeploymentMode(rawValue: val.lowercased()) {
                        cfg.embeddingMode = m
                        sawEmbeddingMode = true
                    }
                case "endpoint":
                    if let u = URL(string: val) { cfg.embeddingEndpoint = u }
                case "model":
                    if !val.isEmpty { cfg.embeddingModel = val }
                case "openai_compatible":
                    cfg.embeddingOpenAICompatible = (val.lowercased() == "true")
                case "api_key":
                    cfg.embeddingApiKey = val.isEmpty ? nil : val
                default:
                    break
                }

            case .machines:
                guard let (key, val) = parseKeyValue(trimmed) else { continue }
                if !key.isEmpty && !val.isEmpty {
                    cfg.machines[key] = val
                }

            case .externalSources:
                if trimmed.hasPrefix("- ") && indent <= 4 && !inArgsList {
                    flushCurrentExternal()
                    currentExternal = ExternalSourceConfig(name: "", command: "")
                    let rest = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                    if let (k, v) = parseKeyValue(rest) {
                        applyExternalField(k, v, to: &currentExternal!, inArgsList: &inArgsList)
                    }
                } else if inArgsList && trimmed.hasPrefix("- ") {
                    let argVal = unquote(String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
                    currentExternal?.args.append(argVal)
                } else if let (k, v) = parseKeyValue(trimmed) {
                    inArgsList = false
                    if currentExternal == nil {
                        currentExternal = ExternalSourceConfig(name: "", command: "")
                    }
                    applyExternalField(k, v, to: &currentExternal!, inArgsList: &inArgsList)
                }

            case .voiceSTT:
                guard let (key, val) = parseKeyValue(trimmed) else { continue }
                switch key {
                case "engine":
                    if let e = VoiceSTTEngineKind(rawValue: val.lowercased()) {
                        cfg.voice.sttEngine = e
                    }
                case "locale":
                    if !val.isEmpty { cfg.voice.sttLocale = val }
                case "model_path":
                    cfg.voice.sttModelPath = val.isEmpty ? nil : val
                case "remote_endpoint":
                    if let u = URL(string: val) { cfg.voice.sttRemoteEndpoint = u }
                case "remote_model":
                    if !val.isEmpty { cfg.voice.sttRemoteModel = val }
                case "remote_api_key":
                    cfg.voice.sttRemoteApiKey = val.isEmpty ? nil : val
                case "auto_stop_on_silence":
                    cfg.voice.autoStopOnSilence = (val.lowercased() != "false")
                case "silence_timeout_seconds":
                    if let d = Double(val) { cfg.voice.silenceTimeoutSeconds = min(max(d, 0.5), 5.0) }
                default:
                    break
                }

            case .voiceLLM:
                guard let (key, val) = parseKeyValue(trimmed) else { continue }
                switch key {
                case "mode":
                    if let m = EmbeddingDeploymentMode(rawValue: val.lowercased()) {
                        cfg.voice.llmMode = m
                    }
                case "provider":
                    if let p = VoiceLLMProviderKind(rawValue: val.lowercased()) {
                        cfg.voice.llmProvider = p
                    }
                case "endpoint":
                    if let u = URL(string: val) { cfg.voice.llmEndpoint = u }
                case "model":
                    if !val.isEmpty { cfg.voice.llmModel = val }
                case "api_key":
                    cfg.voice.llmApiKey = val.isEmpty ? nil : val
                case "temperature":
                    if let d = Double(val) { cfg.voice.llmTemperature = d }
                case "timeout_seconds":
                    if let d = Double(val) { cfg.voice.llmTimeoutSeconds = min(max(d, 3.0), 120.0) }
                default:
                    break
                }
            }
        }
        flushCurrentExternal()

        // Infer remote mode if endpoint is non-loopback and mode wasn't explicitly set
        if let host = cfg.embeddingEndpoint.host?.lowercased(),
           host != "127.0.0.1" && host != "localhost" && host != "::1" && !sawEmbeddingMode {
            cfg.embeddingMode = .remote
        }

        return cfg
    }

    public func save(to url: URL = defaultConfigURL()) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o700
        ])

        var lines = [
            "# AgentVault configuration",
            "embedding:",
            "  mode: \(embeddingMode.rawValue)",
            "  endpoint: \(embeddingEndpoint.absoluteString)",
            "  model: \(embeddingModel)",
            "  openai_compatible: \(embeddingOpenAICompatible ? "true" : "false")"
        ]
        if let key = embeddingApiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            lines.append("  api_key: \(Self.yamlQuote(key))")
        }

        let cleanMachines = machines
            .mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.value.isEmpty }
        if !cleanMachines.isEmpty {
            lines.append("")
            lines.append("machines:")
            for key in cleanMachines.keys.sorted() {
                if let val = cleanMachines[key] {
                    lines.append("  \(key): \(Self.yamlQuote(val))")
                }
            }
        }

        if !externalSources.isEmpty {
            lines.append("")
            lines.append("external_sources:")
            for src in externalSources {
                lines.append("  - name: \(Self.yamlQuote(src.name))")
                lines.append("    command: \(Self.yamlQuote(src.command))")
                if !src.args.isEmpty {
                    let rendered = src.args.map { Self.yamlQuote($0) }.joined(separator: ", ")
                    lines.append("    args: [\(rendered)]")
                }
                lines.append("    enabled: \(src.enabled ? "true" : "false")")
                lines.append("    interval_seconds: \(src.intervalSeconds)")
            }
        }

        lines.append("")
        lines.append("voice_stt:")
        lines.append("  engine: \(voice.sttEngine.rawValue)")
        lines.append("  locale: \(Self.yamlQuote(voice.sttLocale))")
        if let modelPath = voice.sttModelPath?.trimmingCharacters(in: .whitespacesAndNewlines), !modelPath.isEmpty {
            lines.append("  model_path: \(Self.yamlQuote(modelPath))")
        }
        lines.append("  remote_endpoint: \(voice.sttRemoteEndpoint.absoluteString)")
        lines.append("  remote_model: \(Self.yamlQuote(voice.sttRemoteModel))")
        if let sttKey = voice.sttRemoteApiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !sttKey.isEmpty {
            lines.append("  remote_api_key: \(Self.yamlQuote(sttKey))")
        }
        lines.append("  auto_stop_on_silence: \(voice.autoStopOnSilence ? "true" : "false")")
        lines.append(String(format: "  silence_timeout_seconds: %.2f", voice.silenceTimeoutSeconds))

        lines.append("")
        lines.append("voice_llm:")
        lines.append("  mode: \(voice.llmMode.rawValue)")
        lines.append("  provider: \(voice.llmProvider.rawValue)")
        lines.append("  endpoint: \(voice.llmEndpoint.absoluteString)")
        lines.append("  model: \(Self.yamlQuote(voice.llmModel))")
        if let llmKey = voice.llmApiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !llmKey.isEmpty {
            lines.append("  api_key: \(Self.yamlQuote(llmKey))")
        }
        lines.append(String(format: "  temperature: %.2f", voice.llmTemperature))
        lines.append(String(format: "  timeout_seconds: %.1f", voice.llmTimeoutSeconds))

        let yaml = lines.joined(separator: "\n") + "\n"
        try yaml.write(to: url, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public var embeddingConfig: EmbeddingConfig {
        EmbeddingConfig(
            endpointURL: embeddingEndpoint,
            model: embeddingModel,
            isOpenAICompatible: embeddingOpenAICompatible,
            apiKey: embeddingApiKey
        )
    }

    // MARK: - Minimal YAML helpers

    private static func parseKeyValue(_ line: String) -> (String, String)? {
        guard let colonIdx = line.firstIndex(of: ":") else { return nil }
        let key = unquote(String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces))
        let rawVal = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
        return (key, unquote(rawVal))
    }

    private static func unquote(_ val: String) -> String {
        if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
            guard val.count >= 2 else { return "" }
            return String(val.dropFirst().dropLast())
                .replacingOccurrences(of: "\\\"", with: "\"")
        }
        return val
    }

    private static func yamlQuote(_ val: String) -> String {
        let escaped = val.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func applyExternalField(
        _ key: String,
        _ rawVal: String,
        to ext: inout ExternalSourceConfig,
        inArgsList: inout Bool
    ) {
        switch key {
        case "name":
            ext.name = rawVal
        case "command":
            ext.command = rawVal
        case "enabled":
            ext.enabled = (rawVal.lowercased() != "false")
        case "interval_seconds":
            if let secs = Int(rawVal) { ext.intervalSeconds = max(30, secs) }
        case "args":
            if rawVal.isEmpty {
                inArgsList = true
            } else if rawVal.hasPrefix("[") && rawVal.hasSuffix("]") {
                let inner = String(rawVal.dropFirst().dropLast())
                ext.args = parseInlineList(inner)
            }
        default:
            break
        }
    }

    private static func parseInlineList(_ inner: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuote: Character? = nil
        var escaped = false
        for ch in inner {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuote != nil {
                escaped = true
                continue
            }
            if let q = inQuote {
                if ch == q {
                    inQuote = nil
                } else {
                    current.append(ch)
                }
            } else if ch == "\"" || ch == "'" {
                inQuote = ch
            } else if ch == "," {
                let item = current.trimmingCharacters(in: .whitespaces)
                if !item.isEmpty { result.append(item) }
                current = ""
            } else {
                current.append(ch)
            }
        }
        let tail = current.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { result.append(tail) }
        return result
    }
}
