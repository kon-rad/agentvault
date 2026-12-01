import Foundation
import CryptoKit

public struct RedactionResult: Sendable {
    public let text: String
    public let count: Int
}

public final class Redactor: Sendable {
    private let knownSecrets: [String]
    private let salt: String
    private let redactEmails: Bool

    private static let keyPatterns: [(rule: String, regex: NSRegularExpression)] = {
        let defs: [(String, String)] = [
            ("anthropic_key", #"sk-ant-[A-Za-z0-9\-_]{20,}"#),
            ("openai_key", #"sk-(?:proj-|svcacct-)?[A-Za-z0-9\-_]{20,}"#),
            ("github_token", #"(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}"#),
            ("aws_key", #"AKIA[0-9A-Z]{16}"#),
            ("google_key", #"AIza[0-9A-Za-z\-_]{35}"#),
            ("stripe_key", #"(?:sk|rk)_(?:live|test)_[0-9A-Za-z]{20,}"#),
            ("slack_token", #"xox[baprs]-[0-9A-Za-z\-]{10,}"#),
            ("telegram_token", #"\b[0-9]{8,10}:[A-Za-z0-9_-]{35}\b"#),
            ("jwt", #"eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"#),
            ("private_key", #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#),
            ("bearer_token", #"(?i)Authorization:\s*Bearer\s+[A-Za-z0-9\-._~+/]+=*"#),
            ("url_creds", #"[a-zA-Z][a-zA-Z0-9+.-]*://[^:\s/]+:[^@\s/]+@"#),
            ("hex_privkey", #"\b0x[0-9a-fA-F]{64}\b"#)
        ]
        return defs.compactMap { rule, pattern in
            guard let rx = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (rule, rx)
        }
    }()

    private static let emailRegex = try! NSRegularExpression(
        pattern: #"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b"#
    )

    private static let entropyContextRegex = try! NSRegularExpression(
        pattern: #"(?i)(?:key|token|secret|password|passwd|api_key|apikey)\s*[:=]\s*['"]?([A-Za-z0-9+/=_\-]{32,})['"]?"#
    )

    public init(knownSecrets: [String] = [], salt: String = "agentvault-default-salt", redactEmails: Bool = true) {
        self.knownSecrets = knownSecrets.filter { $0.count >= 8 }.sorted { $0.count > $1.count }
        self.salt = salt
        self.redactEmails = redactEmails
    }

    public static func loadKnownSecrets(fromEnvFiles paths: [String]) -> [String] {
        var secrets: [String] = []
        for path in paths {
            guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            for rawLine in content.split(separator: "\n", omittingEmptySubsequences: true) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("#") { continue }
                let cleaned = line.hasPrefix("export ") ? String(line.dropFirst(7)) : line
                guard let eqIdx = cleaned.firstIndex(of: "=") else { continue }
                var val = String(cleaned[cleaned.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
                if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
                    val = String(val.dropFirst().dropLast())
                }
                if val.count >= 8 {
                    secrets.append(val)
                }
            }
        }
        return Array(Set(secrets))
    }

    public func redact(_ input: String) -> RedactionResult {
        if input.isEmpty { return RedactionResult(text: input, count: 0) }
        var text = input
        var count = 0

        // 1. Known values from .env files
        for secret in knownSecrets where text.contains(secret) {
            let tag = makeTag(rule: "env", value: secret)
            let occurrences = text.components(separatedBy: secret).count - 1
            text = text.replacingOccurrences(of: secret, with: tag)
            count += occurrences
        }

        // 2. Key formats
        for (rule, regex) in Self.keyPatterns {
            let range = NSRange(text.startIndex..., in: text)
            let matches = regex.matches(in: text, range: range)
            if !matches.isEmpty {
                for match in matches.reversed() {
                    if let swiftRange = Range(match.range, in: text) {
                        let matched = String(text[swiftRange])
                        text.replaceSubrange(swiftRange, with: makeTag(rule: rule, value: matched))
                        count += 1
                    }
                }
            }
        }

        // 3. High-entropy values next to secret-like keys
        let entRange = NSRange(text.startIndex..., in: text)
        let entMatches = Self.entropyContextRegex.matches(in: text, range: entRange)
        for match in entMatches.reversed() {
            if match.numberOfRanges > 1, let swiftRange = Range(match.range(at: 1), in: text) {
                let val = String(text[swiftRange])
                if !val.hasPrefix("[REDACTED:") && shannonEntropy(val) >= 3.5 {
                    text.replaceSubrange(swiftRange, with: makeTag(rule: "entropy", value: val))
                    count += 1
                }
            }
        }

        // 4. Emails (if enabled)
        if redactEmails {
            let emailRange = NSRange(text.startIndex..., in: text)
            let emailMatches = Self.emailRegex.matches(in: text, range: emailRange)
            for match in emailMatches.reversed() {
                if let swiftRange = Range(match.range, in: text) {
                    let matched = String(text[swiftRange])
                    text.replaceSubrange(swiftRange, with: makeTag(rule: "email", value: matched))
                    count += 1
                }
            }
        }

        return RedactionResult(text: text, count: count)
    }

    private func makeTag(rule: String, value: String) -> String {
        let data = Data((salt + ":" + value).utf8)
        let digest = SHA256.hash(data: data)
        let hex = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return "[REDACTED:\(rule):\(hex)]"
    }

    private func shannonEntropy(_ s: String) -> Double {
        guard !s.isEmpty else { return 0 }
        var counts: [Character: Int] = [:]
        for c in s { counts[c, default: 0] += 1 }
        let len = Double(s.count)
        return counts.values.reduce(0.0) { acc, c in
            let p = Double(c) / len
            return acc - p * log2(p)
        }
    }
}
