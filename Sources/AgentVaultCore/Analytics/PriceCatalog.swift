import Foundation

public struct ModelPrice: Codable, Sendable, Hashable {
    public var inputPerMillion: Double
    public var outputPerMillion: Double
    public var cacheReadPerMillion: Double
    public var cacheWritePerMillion: Double
    public var reasoningPerMillion: Double?

    enum CodingKeys: String, CodingKey {
        case inputPerMillion = "input_per_million"
        case outputPerMillion = "output_per_million"
        case cacheReadPerMillion = "cache_read_per_million"
        case cacheWritePerMillion = "cache_write_per_million"
        case reasoningPerMillion = "reasoning_per_million"
    }

    public init(
        inputPerMillion: Double,
        outputPerMillion: Double,
        cacheReadPerMillion: Double = 0,
        cacheWritePerMillion: Double = 0,
        reasoningPerMillion: Double? = nil
    ) {
        self.inputPerMillion = inputPerMillion
        self.outputPerMillion = outputPerMillion
        self.cacheReadPerMillion = cacheReadPerMillion
        self.cacheWritePerMillion = cacheWritePerMillion
        self.reasoningPerMillion = reasoningPerMillion
    }

    public func cost(
        input: Int,
        output: Int,
        cacheRead: Int,
        cacheWrite: Int,
        reasoning: Int
    ) -> Double {
        let m = 1_000_000.0
        let reasoningRate = reasoningPerMillion ?? outputPerMillion
        return (Double(input) / m) * inputPerMillion
            + (Double(output) / m) * outputPerMillion
            + (Double(cacheRead) / m) * cacheReadPerMillion
            + (Double(cacheWrite) / m) * cacheWritePerMillion
            + (Double(reasoning) / m) * reasoningRate
    }
}

public struct CostBreakdown: Sendable, Equatable {
    public var pricedUsd: Double
    public var unpricedTokens: Int
    public var unpricedModels: [String]

    public var isIncomplete: Bool { unpricedTokens > 0 }

    public init(pricedUsd: Double = 0, unpricedTokens: Int = 0, unpricedModels: [String] = []) {
        self.pricedUsd = pricedUsd
        self.unpricedTokens = unpricedTokens
        self.unpricedModels = unpricedModels
    }

    public var formattedPrimary: String {
        if isIncomplete && pricedUsd == 0 {
            return "incomplete"
        }
        return String(format: "$%.2f", pricedUsd)
    }

    public var formattedCompact: String {
        if isIncomplete {
            let unpricedStr = Self.compactTokens(unpricedTokens)
            if pricedUsd == 0 {
                return "incomplete (\(unpricedStr) unpriced)"
            }
            return String(format: "$%.2f + incomplete (%@ unpriced)", pricedUsd, unpricedStr)
        }
        return String(format: "$%.2f", pricedUsd)
    }

    private static func compactTokens(_ n: Int) -> String {
        if n >= 1_000_000_000 { return String(format: "%.1fB", Double(n) / 1_000_000_000) }
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }
}

public struct PriceCatalog: Sendable {
    public let models: [String: ModelPrice]

    public init(models: [String: ModelPrice]) {
        self.models = models
    }

    public static func defaultPricesURL() -> URL {
        VaultDatabase.defaultDirectoryURL().appendingPathComponent("prices.json")
    }

    public static func defaultModels() -> [String: ModelPrice] {
        [
            // Anthropic Claude
            "claude-opus-4": ModelPrice(inputPerMillion: 15.0, outputPerMillion: 75.0, cacheReadPerMillion: 1.5, cacheWritePerMillion: 18.75),
            "claude-opus-4.5": ModelPrice(inputPerMillion: 15.0, outputPerMillion: 75.0, cacheReadPerMillion: 1.5, cacheWritePerMillion: 18.75),
            "claude-opus-4.6": ModelPrice(inputPerMillion: 15.0, outputPerMillion: 75.0, cacheReadPerMillion: 1.5, cacheWritePerMillion: 18.75),
            "claude-sonnet-4": ModelPrice(inputPerMillion: 3.0, outputPerMillion: 15.0, cacheReadPerMillion: 0.3, cacheWritePerMillion: 3.75),
            "claude-sonnet-4.5": ModelPrice(inputPerMillion: 3.0, outputPerMillion: 15.0, cacheReadPerMillion: 0.3, cacheWritePerMillion: 3.75),
            "claude-sonnet-4.6": ModelPrice(inputPerMillion: 3.0, outputPerMillion: 15.0, cacheReadPerMillion: 0.3, cacheWritePerMillion: 3.75),
            "claude-3-7-sonnet": ModelPrice(inputPerMillion: 3.0, outputPerMillion: 15.0, cacheReadPerMillion: 0.3, cacheWritePerMillion: 3.75),
            "claude-3-5-sonnet": ModelPrice(inputPerMillion: 3.0, outputPerMillion: 15.0, cacheReadPerMillion: 0.3, cacheWritePerMillion: 3.75),
            "claude-3-5-haiku": ModelPrice(inputPerMillion: 0.8, outputPerMillion: 4.0, cacheReadPerMillion: 0.08, cacheWritePerMillion: 1.0),
            "claude-haiku-4.5": ModelPrice(inputPerMillion: 1.0, outputPerMillion: 5.0, cacheReadPerMillion: 0.1, cacheWritePerMillion: 1.25),
            // OpenAI / Codex
            "gpt-5": ModelPrice(inputPerMillion: 1.25, outputPerMillion: 10.0, cacheReadPerMillion: 0.125, cacheWritePerMillion: 0),
            "gpt-5.1": ModelPrice(inputPerMillion: 1.25, outputPerMillion: 10.0, cacheReadPerMillion: 0.125, cacheWritePerMillion: 0),
            "gpt-5.2": ModelPrice(inputPerMillion: 1.75, outputPerMillion: 14.0, cacheReadPerMillion: 0.175, cacheWritePerMillion: 0),
            "gpt-5-codex": ModelPrice(inputPerMillion: 1.25, outputPerMillion: 10.0, cacheReadPerMillion: 0.125, cacheWritePerMillion: 0),
            "gpt-4.1": ModelPrice(inputPerMillion: 2.0, outputPerMillion: 8.0, cacheReadPerMillion: 0.5, cacheWritePerMillion: 0),
            "gpt-4o": ModelPrice(inputPerMillion: 2.5, outputPerMillion: 10.0, cacheReadPerMillion: 1.25, cacheWritePerMillion: 0),
            "o3": ModelPrice(inputPerMillion: 2.0, outputPerMillion: 8.0, cacheReadPerMillion: 0.5, cacheWritePerMillion: 0),
            "o4-mini": ModelPrice(inputPerMillion: 1.1, outputPerMillion: 4.4, cacheReadPerMillion: 0.275, cacheWritePerMillion: 0),
            // Google Gemini
            "gemini-2.5-pro": ModelPrice(inputPerMillion: 1.25, outputPerMillion: 10.0, cacheReadPerMillion: 0.31, cacheWritePerMillion: 0),
            "gemini-2.5-flash": ModelPrice(inputPerMillion: 0.15, outputPerMillion: 0.6, cacheReadPerMillion: 0.0375, cacheWritePerMillion: 0),
            // DeepSeek
            "deepseek-chat": ModelPrice(inputPerMillion: 0.27, outputPerMillion: 1.1, cacheReadPerMillion: 0.07, cacheWritePerMillion: 0),
            "deepseek-reasoner": ModelPrice(inputPerMillion: 0.55, outputPerMillion: 2.19, cacheReadPerMillion: 0.14, cacheWritePerMillion: 0)
        ]
    }

    public static func load(from url: URL = defaultPricesURL()) -> PriceCatalog {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let defaults = defaultModels()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(defaults) {
                try? data.write(to: url, options: .atomic)
            }
            return PriceCatalog(models: defaults)
        }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: ModelPrice].self, from: data) else {
            return PriceCatalog(models: defaultModels())
        }
        return PriceCatalog(models: decoded)
    }

    public func price(for rawModel: String?) -> ModelPrice? {
        guard let rawModel = rawModel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawModel.isEmpty else {
            return nil
        }
        let lower = rawModel.lowercased()
        // Strip provider prefix like "anthropic/" or "openai/"
        let normalized: String
        if let slash = lower.lastIndex(of: "/") {
            normalized = String(lower[lower.index(after: slash)...])
        } else {
            normalized = lower
        }
        // Exact match
        if let direct = models[lower] ?? models[normalized] {
            return direct
        }
        // Normalize dots vs hyphens (e.g. claude-opus-4-6 vs claude-opus-4.6)
        let dotNormalized = normalized.replacingOccurrences(of: "-", with: ".")
        var bestMatch: (len: Int, price: ModelPrice)?
        for (key, value) in models {
            let k = key.lowercased()
            let kDot = k.replacingOccurrences(of: "-", with: ".")
            if normalized == k || dotNormalized == kDot || normalized.hasPrefix(k) || dotNormalized.hasPrefix(kDot) {
                if bestMatch == nil || k.count > bestMatch!.len {
                    bestMatch = (k.count, value)
                }
            }
        }
        return bestMatch?.price
    }

    public func calculate(
        model: String?,
        input: Int,
        output: Int,
        cacheRead: Int,
        cacheWrite: Int,
        reasoning: Int
    ) -> (usd: Double?, totalTokens: Int) {
        let total = input + output + cacheRead + cacheWrite + reasoning
        guard total > 0 else { return (0.0, 0) }
        guard let p = price(for: model) else {
            return (nil, total)
        }
        return (p.cost(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite, reasoning: reasoning), total)
    }
}
