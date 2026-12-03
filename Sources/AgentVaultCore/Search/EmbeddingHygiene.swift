import Foundation
import CryptoKit

public struct EmbeddingChunk: Sendable {
    public let chunkIndex: Int
    public let textForEmbedding: String
    public let contentHash: String
}

public enum EmbeddingHygiene {
    /// Increment when the eligibility or cleaning rules change to reconsider old skips.
    public static let preparationVersion = 1

    private static let boilerplateSet: Set<String> = [
        "ok", "okay", "k", "kk", "yes", "no", "yep", "nope", "sure", "thanks", "thank you",
        "thx", "ty", "continue", "go ahead", "proceed", "looks good", "lgtm", "sounds good",
        "please proceed", "try again", "done", "got it", "understood", "cool", "great", "nice"
    ]

    private static let fencedCodeRegex = try! NSRegularExpression(
        pattern: #"```([a-zA-Z0-9_+\-]*)\n([\s\S]*?)```"#
    )
    private static let redactionTagRegex = try! NSRegularExpression(
        pattern: #"\[REDACTED:[^\]]+\]"#
    )

    public static func prepare(event: EventRecord, session: SessionRecord, model: String) -> [EmbeddingChunk] {
        // 1. Kind gate: only active user/assistant prose on active branch
        guard event.kind == EventKind.user.rawValue || event.kind == EventKind.assistant.rawValue,
              event.onActiveBranch == 1,
              event.active == 1,
              let rawText = event.text, !rawText.isEmpty else {
            return []
        }

        // 2. Clean noise: strip large fenced code blocks (>12 lines), stack traces, redaction tags
        var cleaned = stripLargeCodeBlocks(rawText)
        cleaned = stripStackTracesAndDiffs(cleaned)
        cleaned = redactionTagRegex.stringByReplacingMatches(
            in: cleaned,
            range: NSRange(cleaned.startIndex..., in: cleaned),
            withTemplate: ""
        )
        cleaned = cleaned
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 3. Boilerplate & minimum-substance gate
        if isBoilerplateOrJunk(cleaned) {
            return []
        }

        // 4. Context-prefixed chunking (~350 words, 50-word overlap)
        let projectName = session.projectRoot.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "unknown"
        let title = session.displayTitle
        let prefix = "Project: \(projectName) | Harness: \(session.harness) | Session: \(title)\nRole: \(event.kind)\n\n"

        let wordChunks = chunkWords(cleaned, maxWords: 350, overlap: 50)
        return wordChunks.enumerated().map { idx, chunkText in
            let full = prefix + chunkText
            let hash = sha256Hex(model + "\0" + full)
            return EmbeddingChunk(chunkIndex: idx, textForEmbedding: full, contentHash: hash)
        }
    }

    public static func isBoilerplateOrJunk(_ text: String) -> Bool {
        let lower = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if lower.count < 20 { return true }
        let words = lower.split(whereSeparator: { $0.isWhitespace })
        if words.count < 4 { return true }

        let strippedPunct = lower.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        if boilerplateSet.contains(strippedPunct) { return true }

        // Pure slash command with no prose
        if lower.hasPrefix("/") && words.count <= 2 { return true }
        return false
    }

    private static func stripLargeCodeBlocks(_ text: String) -> String {
        let ns = text as NSString
        let matches = fencedCodeRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return text }

        var result = text
        for match in matches.reversed() {
            guard match.numberOfRanges >= 3,
                  let fullRange = Range(match.range, in: result),
                  let bodyRange = Range(match.range(at: 2), in: result) else { continue }
            let body = String(result[bodyRange])
            let lineCount = body.split(separator: "\n", omittingEmptySubsequences: false).count
            if lineCount > 12 {
                let lang = Range(match.range(at: 1), in: result).map { String(result[$0]) } ?? ""
                let placeholder = lang.isEmpty ? "[code block]" : "[code block: \(lang)]"
                result.replaceSubrange(fullRange, with: placeholder)
            }
        }
        return result
    }

    private static func stripStackTracesAndDiffs(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        var kept: [String] = []
        var traceRun = 0
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let isTraceOrDiff = trimmed.hasPrefix("at ") ||
                trimmed.hasPrefix("File \"") ||
                trimmed.hasPrefix("@@ ") ||
                (trimmed.hasPrefix("+") && !trimmed.hasPrefix("+++")) ||
                (trimmed.hasPrefix("-") && !trimmed.hasPrefix("---"))
            if isTraceOrDiff {
                traceRun += 1
                if traceRun <= 3 { kept.append(line) }
            } else {
                traceRun = 0
                kept.append(line)
            }
        }
        return kept.joined(separator: "\n")
    }

    private static func chunkWords(_ text: String, maxWords: Int, overlap: Int) -> [String] {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if words.count <= maxWords { return [text] }
        var chunks: [String] = []
        var start = 0
        while start < words.count {
            let end = min(start + maxWords, words.count)
            chunks.append(words[start..<end].joined(separator: " "))
            if end == words.count { break }
            start = max(0, end - overlap)
        }
        return chunks
    }

    private static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
