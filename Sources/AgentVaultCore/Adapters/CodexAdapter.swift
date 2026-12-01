import Foundation

public struct CodexAdapter: SourceAdapter {
    public let harness: HarnessKind = .codex
    private let rootPath: String

    public init(rootPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(".codex/sessions")) {
        self.rootPath = rootPath
    }

    public func discover() -> [DiscoveredSource] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: rootPath) else { return [] }
        var sources: [DiscoveredSource] = []
        while let rel = enumerator.nextObject() as? String {
            if rel.hasSuffix(".jsonl") {
                let full = (rootPath as NSString).appendingPathComponent(rel)
                sources.append(DiscoveredSource(
                    harness: .codex,
                    path: full,
                    fingerprint: AdapterHelpers.fileFingerprint(path: full)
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

        let nativeId = URL(fileURLWithPath: source.path).deletingPathExtension().lastPathComponent
        let sessionKey = "codex:\(machineId):\(nativeId)"
        var session = SessionRecord(
            key: sessionKey,
            harness: HarnessKind.codex.rawValue,
            machine: machineId,
            nativeId: nativeId,
            startedAt: Int64(Date().timeIntervalSince1970)
        )
        var currentModel: String?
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

            let ts = AdapterHelpers.parseISO8601(obj["timestamp"] as? String)
            minTs = min(minTs, ts)
            maxTs = max(maxTs, ts)
            let type = obj["type"] as? String ?? "unknown"
            let payload = obj["payload"] as? [String: Any] ?? [:]

            switch type {
            case "session_meta":
                if let cwd = payload["cwd"] as? String {
                    session.cwd = cwd
                    session.projectRoot = cwd
                }
                if let git = payload["git"] as? [String: Any], let branch = git["branch"] as? String {
                    session.gitBranch = branch
                }
                if let ver = payload["cli_version"] as? String {
                    session.harnessVersion = ver
                }
            case "turn_context":
                if let m = payload["model"] as? String {
                    currentModel = m
                    if session.model == nil { session.model = m }
                }
            case "event_msg":
                let subType = payload["type"] as? String ?? ""
                if subType == "token_count", let info = payload["info"] as? [String: Any],
                   let lastUsage = info["last_token_usage"] as? [String: Any] {
                    let inTok = lastUsage["input_tokens"] as? Int ?? 0
                    let outTok = lastUsage["output_tokens"] as? Int ?? 0
                    let cacheRead = lastUsage["cached_input_tokens"] as? Int ?? 0
                    let reason = lastUsage["reasoning_output_tokens"] as? Int ?? 0
                    session.inputTokens += inTok
                    session.outputTokens += outTok
                    session.cacheReadTokens += cacheRead
                    session.reasoningTokens += reason
                    batch.usage.append(UsageRecord(
                        key: "\(sessionKey):u:\(lineOffset)",
                        sessionKey: sessionKey,
                        ts: ts,
                        model: currentModel,
                        inputTokens: inTok,
                        outputTokens: outTok,
                        cacheReadTokens: cacheRead,
                        reasoningTokens: reason
                    ))
                }
                if let rateLimits = payload["rate_limits"] as? [String: Any] {
                    let planType = rateLimits["plan_type"] as? String
                    for winName in ["primary", "secondary"] {
                        if let win = rateLimits[winName] as? [String: Any] {
                            batch.limitSnapshots.append(LimitSnapshotRecord(
                                observedAt: ts,
                                window: winName,
                                windowMinutes: win["window_minutes"] as? Int,
                                usedPercent: win["used_percent"] as? Double,
                                resetsAt: win["resets_at"] as? Int64,
                                planType: planType
                            ))
                        }
                    }
                }
            case "response_item":
                let itemType = payload["type"] as? String ?? ""
                switch itemType {
                case "message":
                    let role = payload["role"] as? String ?? "assistant"
                    let kind = role == "user" ? EventKind.user.rawValue : EventKind.assistant.rawValue
                    var texts: [String] = []
                    if let content = payload["content"] as? [[String: Any]] {
                        for c in content {
                            if let t = c["text"] as? String { texts.append(t) }
                        }
                    } else if let str = payload["content"] as? String {
                        texts.append(str)
                    }
                    let joined = texts.joined(separator: "\n")
                    let red = redactor.redact(joined)
                    let (inline, bodyZ) = AdapterHelpers.splitTextAndBody(red.text)
                    if kind == EventKind.user.rawValue && session.firstPrompt == nil && !red.text.isEmpty {
                        session.firstPrompt = String(red.text.prefix(200))
                        session.title = String(red.text.prefix(80))
                    }
                    batch.events.append(EventRecord(
                        key: "\(sessionKey):\(lineOffset)",
                        sessionKey: sessionKey,
                        seq: seq,
                        ts: ts,
                        kind: kind,
                        model: currentModel,
                        text: inline,
                        bodyZ: bodyZ,
                        redactions: red.count,
                        rawJson: redactedRaw.text,
                        nativeType: "message"
                    ))
                    seq += 1
                case "reasoning":
                    var summaryTexts: [String] = []
                    if let summary = payload["summary"] as? [[String: Any]] {
                        for s in summary {
                            if let t = s["text"] as? String { summaryTexts.append(t) }
                        }
                    }
                    let red = redactor.redact(summaryTexts.joined(separator: "\n"))
                    if !red.text.isEmpty {
                        batch.events.append(EventRecord(
                            key: "\(sessionKey):\(lineOffset)",
                            sessionKey: sessionKey,
                            seq: seq,
                            ts: ts,
                            kind: EventKind.thinking.rawValue,
                            model: currentModel,
                            text: red.text,
                            redactions: red.count,
                            nativeType: "reasoning"
                        ))
                        seq += 1
                    }
                case "function_call", "custom_tool_call":
                    let name = payload["name"] as? String ?? "tool"
                    let callId = payload["call_id"] as? String
                    let args = payload["arguments"] as? String ?? payload["input"] as? String ?? ""
                    let red = redactor.redact(args)
                    let (inline, bodyZ) = AdapterHelpers.splitTextAndBody(red.text)
                    session.toolCallCount += 1
                    batch.events.append(EventRecord(
                        key: "\(sessionKey):\(lineOffset)",
                        sessionKey: sessionKey,
                        seq: seq,
                        ts: ts,
                        kind: EventKind.toolCall.rawValue,
                        model: currentModel,
                        text: inline,
                        bodyZ: bodyZ,
                        toolName: name,
                        callId: callId,
                        redactions: red.count,
                        nativeType: itemType
                    ))
                    seq += 1
                case "function_call_output", "custom_tool_call_output":
                    let callId = payload["call_id"] as? String
                    let output = payload["output"] as? String ?? ""
                    let red = redactor.redact(output)
                    let (inline, bodyZ) = AdapterHelpers.splitTextAndBody(red.text)
                    batch.events.append(EventRecord(
                        key: "\(sessionKey):\(lineOffset)",
                        sessionKey: sessionKey,
                        seq: seq,
                        ts: ts,
                        kind: EventKind.toolResult.rawValue,
                        model: currentModel,
                        text: inline,
                        bodyZ: bodyZ,
                        callId: callId,
                        isError: 0,
                        redactions: red.count,
                        nativeType: itemType
                    ))
                    seq += 1
                default:
                    break
                }
            default:
                break
            }
        }

        if minTs < .max { session.startedAt = minTs }
        if maxTs > 0 { session.endedAt = maxTs }
        session.eventCount = batch.events.count
        batch.sessions = [session]
        return batch
    }
}
