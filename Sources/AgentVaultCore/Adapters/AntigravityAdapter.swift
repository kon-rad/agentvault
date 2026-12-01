import Foundation

public struct AntigravityAdapter: SourceAdapter {
    public let harness: HarnessKind = .antigravity
    private let brainRootPath: String

    public init(brainRootPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(".gemini/antigravity-cli/brain")) {
        self.brainRootPath = brainRootPath
    }

    public func discover() -> [DiscoveredSource] {
        let fm = FileManager.default
        guard let convIds = try? fm.contentsOfDirectory(atPath: brainRootPath) else { return [] }
        var sources: [DiscoveredSource] = []
        for convId in convIds {
            let logsDir = ((brainRootPath as NSString).appendingPathComponent(convId) as NSString)
                .appendingPathComponent(".system_generated/logs")
            let fullPath = (logsDir as NSString).appendingPathComponent("transcript_full.jsonl")
            let compactPath = (logsDir as NSString).appendingPathComponent("transcript.jsonl")
            let chosen = fm.fileExists(atPath: fullPath) ? fullPath : compactPath
            if fm.fileExists(atPath: chosen) {
                sources.append(DiscoveredSource(
                    harness: .antigravity,
                    path: chosen,
                    fingerprint: AdapterHelpers.fileFingerprint(path: chosen)
                ))
            }
        }
        return sources
    }

    public func read(source: DiscoveredSource, fromCursor: String, machineId: String, redactor: Redactor) throws -> ParsedBatch {
        let offset = Int64(fromCursor) ?? 0
        guard let (lines, newOffset) = AdapterHelpers.readLinesIncremental(path: source.path, fromOffset: offset) else {
            return ParsedBatch(newCursor: fromCursor)
        }
        var batch = ParsedBatch(newCursor: String(newOffset))
        if lines.isEmpty { return batch }

        // Path: .../brain/<uuid>/.system_generated/logs/transcript.jsonl
        let url = URL(fileURLWithPath: source.path)
        let nativeId = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
        let sessionKey = "agy:\(machineId):\(nativeId)"

        var session = SessionRecord(
            key: sessionKey,
            harness: HarnessKind.antigravity.rawValue,
            machine: machineId,
            nativeId: nativeId,
            startedAt: Int64(Date().timeIntervalSince1970)
        )
        var minTs: Int64 = .max
        var maxTs: Int64 = 0
        var seq = 0

        for (lineOffset, rawLine) in lines {
            let redactedRaw = redactor.redact(rawLine)
            guard let data = rawLine.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                batch.events.append(EventRecord(
                    key: "\(sessionKey):err:\(lineOffset)",
                    sessionKey: sessionKey,
                    seq: seq,
                    ts: Int64(Date().timeIntervalSince1970),
                    kind: EventKind.unknown.rawValue,
                    text: redactedRaw.text,
                    redactions: redactedRaw.count,
                    rawJson: redactedRaw.text,
                    nativeType: "parse_error"
                ))
                seq += 1
                continue
            }

            let stepIndex = obj["step_index"] as? Int ?? seq
            let ts = AdapterHelpers.parseISO8601(obj["created_at"] as? String)
            minTs = min(minTs, ts)
            maxTs = max(maxTs, ts)
            let type = obj["type"] as? String ?? "GENERIC"
            let model = obj["model"] as? String
            if session.model == nil, let model { session.model = model }

            let inTok = obj["input_tokens"] as? Int ?? 0
            let outTok = obj["output_tokens"] as? Int ?? 0
            let cacheRead = obj["cache_read_tokens"] as? Int ?? 0
            if inTok > 0 || outTok > 0 || cacheRead > 0 {
                session.inputTokens += inTok
                session.outputTokens += outTok
                session.cacheReadTokens += cacheRead
                batch.usage.append(UsageRecord(
                    key: "\(sessionKey):u:\(stepIndex)",
                    sessionKey: sessionKey,
                    ts: ts,
                    model: model,
                    inputTokens: inTok,
                    outputTokens: outTok,
                    cacheReadTokens: cacheRead
                ))
            }

            if let thinking = obj["thinking"] as? String, !thinking.isEmpty {
                let red = redactor.redact(thinking)
                let (inline, bodyZ) = AdapterHelpers.splitTextAndBody(red.text)
                batch.events.append(EventRecord(
                    key: "\(sessionKey):t:\(stepIndex)",
                    sessionKey: sessionKey,
                    seq: seq,
                    ts: ts,
                    kind: EventKind.thinking.rawValue,
                    model: model,
                    text: inline,
                    bodyZ: bodyZ,
                    redactions: red.count,
                    nativeType: "thinking"
                ))
                seq += 1
            }

            var content = obj["content"] as? String ?? ""
            if type == "USER_INPUT" {
                content = content
                    .replacingOccurrences(of: "<USER_REQUEST>", with: "")
                    .replacingOccurrences(of: "</USER_REQUEST>", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }

            if !content.isEmpty {
                let red = redactor.redact(content)
                let (inline, bodyZ) = AdapterHelpers.splitTextAndBody(red.text)
                let kind: String
                switch type {
                case "USER_INPUT":
                    kind = EventKind.user.rawValue
                    if session.firstPrompt == nil {
                        session.firstPrompt = String(red.text.prefix(200))
                        session.title = String(red.text.prefix(80))
                    }
                case "PLANNER_RESPONSE":
                    kind = EventKind.assistant.rawValue
                default:
                    kind = EventKind.toolResult.rawValue
                }

                batch.events.append(EventRecord(
                    key: "\(sessionKey):\(stepIndex)",
                    sessionKey: sessionKey,
                    seq: seq,
                    ts: ts,
                    kind: kind,
                    model: model,
                    text: inline,
                    bodyZ: bodyZ,
                    redactions: red.count,
                    rawJson: redactedRaw.text,
                    nativeType: type
                ))
                seq += 1
            }
        }

        if minTs < .max { session.startedAt = minTs }
        if maxTs > 0 { session.endedAt = maxTs }
        session.eventCount = batch.events.count
        if !batch.events.isEmpty {
            batch.sessions = [session]
        }
        return batch
    }
}
