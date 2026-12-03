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

public struct VaultConfig: Sendable, Equatable {
    public var embeddingMode: EmbeddingDeploymentMode
    public var embeddingEndpoint: URL
    public var embeddingModel: String
    public var embeddingOpenAICompatible: Bool
    public var embeddingApiKey: String?

    public init(
        embeddingMode: EmbeddingDeploymentMode = .local,
        embeddingEndpoint: URL = URL(string: "http://127.0.0.1:11434/api/embed")!,
        embeddingModel: String = "intfloat/multilingual-e5-large-instruct:latest",
        embeddingOpenAICompatible: Bool = false,
        embeddingApiKey: String? = nil
    ) {
        self.embeddingMode = embeddingMode
        self.embeddingEndpoint = embeddingEndpoint
        self.embeddingModel = embeddingModel
        self.embeddingOpenAICompatible = embeddingOpenAICompatible
        self.embeddingApiKey = embeddingApiKey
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

        var readEmbeddingKeys = true
        var sawMode = false
        for rawLine in content.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            var val = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            if rawLine.first?.isWhitespace == false {
                // Accept legacy top-level scalar keys and only the embedding mapping.
                readEmbeddingKeys = !val.isEmpty || key == "embedding"
            }
            guard readEmbeddingKeys else { continue }
            if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
                val = String(val.dropFirst().dropLast())
            }
            switch key {
            case "mode":
                if let m = EmbeddingDeploymentMode(rawValue: val.lowercased()) {
                    sawMode = true
                    cfg.embeddingMode = m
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
        }

        // Infer remote mode if endpoint is non-loopback and mode wasn't explicitly set
        if let host = cfg.embeddingEndpoint.host?.lowercased(),
           host != "127.0.0.1" && host != "localhost" && host != "::1" && !sawMode {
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
            let escaped = key.replacingOccurrences(of: "\"", with: "\\\"")
            lines.append("  api_key: \"\(escaped)\"")
        }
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
}
