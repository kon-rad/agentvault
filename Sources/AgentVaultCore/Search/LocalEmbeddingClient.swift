import Foundation
import Accelerate

public struct EmbeddingConfig: Sendable, Equatable {
    public var endpointURL: URL
    public var model: String
    public var isOpenAICompatible: Bool
    public var apiKey: String?

    public init(
        endpointURL: URL = URL(string: "http://127.0.0.1:11434/api/embed")!,
        model: String = "nomic-embed-text",
        isOpenAICompatible: Bool = false,
        apiKey: String? = nil
    ) {
        self.endpointURL = endpointURL
        self.model = model
        self.isOpenAICompatible = isOpenAICompatible
        self.apiKey = apiKey
    }
}

public protocol EmbeddingProvider: Sendable {
    var modelName: String { get }
    func embed(texts: [String]) async throws -> [[Float]]
}

public final class LocalEmbeddingClient: EmbeddingProvider, Sendable {
    public let config: EmbeddingConfig
    private let requestTimeout: TimeInterval
    public var modelName: String { config.model }

    public static func forIndexing(config: EmbeddingConfig = VaultConfig.load().embeddingConfig) -> LocalEmbeddingClient {
        LocalEmbeddingClient(config: config, requestTimeout: 120)
    }

    public convenience init(config: EmbeddingConfig = VaultConfig.load().embeddingConfig) {
        self.init(config: config, requestTimeout: 15)
    }

    private init(config: EmbeddingConfig, requestTimeout: TimeInterval) {
        self.config = config
        self.requestTimeout = requestTimeout
    }

    public func embed(texts: [String]) async throws -> [[Float]] {
        guard !texts.isEmpty else { return [] }
        var request = URLRequest(url: config.endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = config.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }

        let payload: [String: Any] = ["model": config.model, "input": texts]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let bodySnippet = String(data: data.prefix(200), encoding: .utf8) ?? ""
            throw NSError(
                domain: "AgentVault.Embedding",
                code: status,
                userInfo: [NSLocalizedDescriptionKey: "Embedding server returned HTTP \(status)\(bodySnippet.isEmpty ? "" : ": \(bodySnippet)")"]
            )
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "AgentVault.Embedding", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON from embedding server"])
        }

        if let embeddings = json["embeddings"] as? [[Double]] {
            return embeddings.map { Self.l2Normalize($0.map(Float.init)) }
        } else if let dataArr = json["data"] as? [[String: Any]] {
            let sorted = dataArr.sorted { ($0["index"] as? Int ?? -1) < ($1["index"] as? Int ?? -1) }
            guard sorted.count == texts.count else { throw URLError(.cannotParseResponse) }
            return try sorted.enumerated().map { index, item in
                guard item["index"] as? Int == index, let vector = item["embedding"] as? [Double] else {
                    throw URLError(.cannotParseResponse)
                }
                return Self.l2Normalize(vector.map(Float.init))
            }
        }
        throw NSError(domain: "AgentVault.Embedding", code: 3, userInfo: [NSLocalizedDescriptionKey: "Unrecognized embedding response"])
    }

    public static func l2Normalize(_ vec: [Float]) -> [Float] {
        guard !vec.isEmpty else { return [] }
        var normSq: Float = 0
        vDSP_dotpr(vec, 1, vec, 1, &normSq, vDSP_Length(vec.count))
        let norm = sqrt(normSq)
        guard norm > 1e-8 else { return vec }
        var out = [Float](repeating: 0, count: vec.count)
        var divisor = norm
        vDSP_vsdiv(vec, 1, &divisor, &out, 1, vDSP_Length(vec.count))
        return out
    }

    public static func packFloat16(_ vec: [Float]) -> Data {
        var f16 = vec.map { Float16($0) }
        return Data(bytes: &f16, count: f16.count * MemoryLayout<Float16>.size)
    }

    public static func unpackFloat16(_ data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float16>.size
        return data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Float16.self)
            return (0..<count).map { Float(ptr[$0]) }
        }
    }

    /// Decode a stored Float16 payload and exclude malformed or non-finite vectors.
    static func unitVector(_ data: Data, dims: Int) -> [Float]? {
        guard dims > 0, data.count.isMultiple(of: 2), data.count / 2 == dims else { return nil }
        let vector = unpackFloat16(data)
        let norm = sqrt(cosineSimilarity(vector, vector))
        guard norm.isFinite, norm > 0 else { return nil }
        return vDSP.divide(vector, norm)
    }

    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return dot
    }
}
