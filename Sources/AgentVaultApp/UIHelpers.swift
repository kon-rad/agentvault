import SwiftUI
import AppKit
import AgentVaultCore

enum UIFormat {
    static func tokens(_ count: Int) -> String {
        if count >= 1_000_000_000 { return String(format: "%.2fB", Double(count) / 1_000_000_000) }
        if count >= 1_000_000 { return String(format: "%.2fM", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.1fK", Double(count) / 1_000) }
        return "\(count)"
    }

    static func duration(start: Int64, end: Int64?) -> String {
        guard let end, end > start else { return "—" }
        let secs = Int(end - start)
        if secs < 60 { return "\(secs)s" }
        let mins = secs / 60
        let remSecs = secs % 60
        if mins < 60 { return "\(mins)m \(remSecs)s" }
        let hrs = mins / 60
        let remMins = mins % 60
        return "\(hrs)h \(remMins)m"
    }

    static func harnessColor(_ harness: String) -> Color {
        switch harness {
        case HarnessKind.claudeCode.rawValue: return Color(red: 0.85, green: 0.45, blue: 0.28)
        case HarnessKind.codex.rawValue: return Color(red: 0.18, green: 0.65, blue: 0.52)
        case HarnessKind.hermes.rawValue: return Color(red: 0.48, green: 0.38, blue: 0.86)
        case HarnessKind.piAgent.rawValue: return Color(red: 0.85, green: 0.62, blue: 0.18)
        case HarnessKind.antigravity.rawValue: return Color(red: 0.22, green: 0.56, blue: 0.94)
        default: return .secondary
        }
    }

    static func harnessDisplayName(_ harness: String) -> String {
        HarnessKind(rawValue: harness)?.displayName ?? harness
    }

    static func prettyJSON(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: pretty, encoding: .utf8) else {
            return raw
        }
        return str
    }

    static func copyToClipboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    static func openInTerminal(directory: String) {
        let url = URL(fileURLWithPath: directory)
        let termURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([url], withApplicationAt: termURL, configuration: config)
    }

    static func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

struct HarnessBadge: View {
    let harness: String

    var body: some View {
        let color = UIFormat.harnessColor(harness)
        Text(UIFormat.harnessDisplayName(harness))
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.16))
            .foregroundStyle(color)
            .overlay(Capsule().stroke(color.opacity(0.35), lineWidth: 0.5))
            .clipShape(Capsule())
    }
}

struct MachineBadge: View {
    let machineId: String
    let displayName: String

    var body: some View {
        Label(displayName, systemImage: "desktopcomputer")
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.secondary.opacity(0.12))
            .foregroundStyle(.secondary)
            .overlay(Capsule().stroke(Color.secondary.opacity(0.25), lineWidth: 0.5))
            .clipShape(Capsule())
            .lineLimit(1)
            .help(displayName == machineId ? "Machine: \(machineId)" : "\(displayName) (id: \(machineId))")
    }
}

/// Renders transcript prose with fenced code blocks, Markdown formatting, and highlighted `[REDACTED:...]` badges.
struct RichTranscriptTextView: View {
    let text: String
    let isMonospace: Bool

    init(text: String, isMonospace: Bool = false) {
        self.text = text
        self.isMonospace = isMonospace
    }

    private enum Block: Identifiable {
        case prose(id: Int, content: String)
        case code(id: Int, language: String?, content: String)

        var id: Int {
            switch self {
            case .prose(let id, _): return id
            case .code(let id, _, _): return id
            }
        }
    }

    var body: some View {
        if isMonospace {
            RedactedAwareText(text: text, font: .system(.caption, design: .monospaced))
                .textSelection(.enabled)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(parseBlocks(text)) { block in
                    switch block {
                    case .prose(_, let content):
                        RedactedAwareText(text: content, font: .body, parseMarkdown: true)
                            .textSelection(.enabled)
                    case .code(_, let lang, let code):
                        VStack(alignment: .leading, spacing: 0) {
                            HStack {
                                Text((lang?.isEmpty == false ? lang! : "code").uppercased())
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    UIFormat.copyToClipboard(code)
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                        .font(.caption2)
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .help("Copy code")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.05))

                            ScrollView(.horizontal, showsIndicators: true) {
                                RedactedAwareText(text: code, font: .system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .padding(10)
                            }
                        }
                        .background(Color(nsColor: .textBackgroundColor).opacity(0.75))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.1), lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
    }

    private func parseBlocks(_ input: String) -> [Block] {
        let lines = input.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [Block] = []
        var proseLines: [String] = []
        var codeLines: [String] = []
        var inCode = false
        var codeLang: String?
        var nextId = 0

        func flushProse() {
            let joined = proseLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                blocks.append(.prose(id: nextId, content: joined))
                nextId += 1
            }
            proseLines.removeAll()
        }

        func flushCode() {
            blocks.append(.code(id: nextId, language: codeLang, content: codeLines.joined(separator: "\n")))
            nextId += 1
            codeLines.removeAll()
            codeLang = nil
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    flushCode()
                    inCode = false
                } else {
                    flushProse()
                    inCode = true
                    let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    codeLang = lang.isEmpty ? nil : lang
                }
            } else if inCode {
                codeLines.append(line)
            } else {
                proseLines.append(line)
            }
        }

        if inCode {
            flushCode()
        } else {
            flushProse()
        }
        return blocks
    }
}

/// Highlights `[REDACTED:rule:hash]` tags visually in amber monospace so they are never mistaken for real values.
struct RedactedAwareText: View {
    let text: String
    let font: Font
    var parseMarkdown: Bool = false

    private static let redactionRegex = try! NSRegularExpression(pattern: #"\[REDACTED:[A-Za-z0-9_\-:]+\]"#)

    var body: some View {
        Text(buildAttributed())
            .font(font)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func buildAttributed() -> AttributedString {
        var result: AttributedString
        if parseMarkdown,
           let md = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
           ) {
            result = md
        } else {
            result = AttributedString(text)
        }

        let plain = String(result.characters)
        let nsRange = NSRange(plain.startIndex..<plain.endIndex, in: plain)
        let matches = Self.redactionRegex.matches(in: plain, range: nsRange)

        for match in matches {
            guard let swiftRange = Range(match.range, in: plain) else { continue }
            let lowerOffset = plain.distance(from: plain.startIndex, to: swiftRange.lowerBound)
            let upperOffset = plain.distance(from: plain.startIndex, to: swiftRange.upperBound)
            let attrStart = result.index(result.startIndex, offsetByCharacters: lowerOffset)
            let attrEnd = result.index(result.startIndex, offsetByCharacters: upperOffset)
            if attrStart < attrEnd {
                result[attrStart..<attrEnd].foregroundColor = .orange
                result[attrStart..<attrEnd].backgroundColor = Color.orange.opacity(0.16)
                result[attrStart..<attrEnd].font = .system(.caption, design: .monospaced).weight(.semibold)
            }
        }
        return result
    }
}
