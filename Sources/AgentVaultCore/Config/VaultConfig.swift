import Foundation

public struct VaultConfig: Sendable {
    public var embeddingEndpoint: URL
    public var embeddingModel: String
    public var embeddingOpenAICompatible: Bool

    public static func defaultConfigURL() -> URL {
        VaultDatabase.defaultDirectoryURL().appendingPathComponent("config.yaml")
    }

    public static func `default`() -> VaultConfig {
        VaultConfig(
            embeddingEndpoint: URL(string: "http://127.0.0.1:11434/api/embed")!,
            embeddingModel: "intfloat/multilingual-e5-large-instruct:latest",
            embeddingOpenAICompatible: false
        )
    }

    public static func load(from url: URL = defaultConfigURL()) -> VaultConfig {
        var cfg = VaultConfig.default()
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let defaultYAML = """
            # AgentVault configuration
            embedding:
              endpoint: http://127.0.0.1:11434/api/embed
              model: intfloat/multilingual-e5-large-instruct:latest
              openai_compatible: false
            """
            try? defaultYAML.write(to: url, atomically: true, encoding: .utf8)
            return cfg
        }

        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            return cfg
        }

        for rawLine in content.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            var val = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
                val = String(val.dropFirst().dropLast())
            }
            switch key {
            case "endpoint":
                if let u = URL(string: val) { cfg.embeddingEndpoint = u }
            case "model":
                if !val.isEmpty { cfg.embeddingModel = val }
            case "openai_compatible":
                cfg.embeddingOpenAICompatible = (val.lowercased() == "true")
            default:
                break
            }
        }
        return cfg
    }

    public var embeddingConfig: EmbeddingConfig {
        EmbeddingConfig(
            endpointURL: embeddingEndpoint,
            model: embeddingModel,
            isOpenAICompatible: embeddingOpenAICompatible
        )
    }
}
