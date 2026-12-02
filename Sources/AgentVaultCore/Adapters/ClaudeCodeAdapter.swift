import Foundation

public struct ClaudeCodeAdapter: SourceAdapter {
    public let harness: HarnessKind = .claudeCode
    private let rootPath: String

    public init(rootPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(".claude/projects")) {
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
                    harness: .claudeCode,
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

        let fileURL = URL(fileURLWithPath: source.path)
        let nativeId = fileURL.deletingPathExtension().lastPathComponent
        let isSubagent = source.path.contains("/subagents/")
        let sessionKey = "claude-code:\(machineId):\(nativeId)"

        var session = SessionRecord(
            key: sessionKey,
            harness: HarnessKind.claudeCode.rawValue,
            machine: machineId,
            nativeId: nativeId,
            parentKind: isSubagent ? "subagent" : nil,
            startedAt: Int64(Date().timeIntervalSince1970)
        )
        var minTs: Int64 = .max
        var maxTs: Int64 = 0
        var lastKnownTs: Int64? = nil
        let fileMtime: Int64 = {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: source.path),
               let mdate = attrs[.modificationDate] as? Date {
                return Int64(mdate.timeIntervalSince1970)
            }
            return Int64(Date().timeIntervalSince1970)
        }()
        var seq = 0
        var seenMessageUsage = Set<String>()

        for (lineOffset, rawLine) in lines {
            let redactedRaw = redactor.redact(rawLine)
            guard let data = rawLine.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                let ts = Int64(Date().timeIntervalSince1970)
                batch.events.append(EventRecord(
                    key: "\(sessionKey):err:\(lineOffset)",
                    sessionKey: sessionKey,
                    seq: seq,
                    ts: ts,
                    kind: EventKind.unknown.rawValue,
                    text: redactedRaw.text,
                    redactions: redactedRaw.count,
                    rawJson: redactedRaw.text,
                    nativeType: "parse_error"
                ))
                seq += 1
                continue
            }

            let nativeType = obj["type"] as? String ?? "unknown"
            let parsedTs = AdapterHelpers.parseISO8601Optional(obj["timestamp"] as? String)
            let ts: Int64
            if let parsedTs {
                ts = parsedTs
                lastKnownTs = parsedTs
            } else {
                // Inherit the previous event's timestamp (or file mtime) instead of fabricating sync-time Date().
                ts = lastKnownTs ?? fileMtime
            }
            minTs = min(minTs, ts)
            maxTs = max(maxTs, ts)

            if session.cwd == nil, let cwd = obj["cwd"] as? String {
                session.cwd = cwd
                session.projectRoot = cwd
            }
            if session.gitBranch == nil, let branch = obj["gitBranch"] as? String {
                session.gitBranch = branch
            }
            if session.harnessVersion == nil, let ver = obj["version"] as? String {
                session.harnessVersion = ver
            }

            let uuid = obj["uuid"] as? String ?? AdapterHelpers.stableHash("\(source.path):\(lineOffset)")
            let parentUuid = obj["parentUuid"] as? String

            if let message = obj["message"] as? [String: Any] {
                let model = message["model"] as? String
                if session.model == nil, let model { session.model = model }

                if let msgId = message["id"] as? String,
                   let usage = message["usage"] as? [String: Any],
                   !seenMessageUsage.contains(msgId) {
                    seenMessageUsage.insert(msgId)
                    let inTok = usage["input_tokens"] as? Int ?? 0
                    let outTok = usage["output_tokens"] as? Int ?? 0
                    let cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
                    let cacheWrite = usage["cache_creation_input_tokens"] as? Int ?? 0
                    session.inputTokens += inTok
                    session.outputTokens += outTok
                    session.cacheReadTokens += cacheRead
                    session.cacheWriteTokens += cacheWrite
                    batch.usage.append(UsageRecord(
                        key: "\(sessionKey):\(msgId)",
                        sessionKey: sessionKey,
                        ts: ts,
                        model: model,
                        inputTokens: inTok,
                        outputTokens: outTok,
                        cacheReadTokens: cacheRead,
                        cacheWriteTokens: cacheWrite
                    ))
                }

                let role = message["role"] as? String ?? nativeType
                if let contentStr = message["content"] as? String {
                    let red = redactor.redact(contentStr)
                    let (inline, bodyZ) = AdapterHelpers.splitTextAndBody(red.text)
                    let kind = role == "user" ? EventKind.user.rawValue : EventKind.assistant.rawValue
                    if kind == EventKind.user.rawValue && session.firstPrompt == nil {
                        session.firstPrompt = String(red.text.prefix(200))
                        session.title = String(red.text.prefix(80))
                    }
                    batch.events.append(EventRecord(
                        key: "\(sessionKey):\(uuid):0",
                        sessionKey: sessionKey,
                        parentKey: parentUuid,
                        seq: seq,
                        ts: ts,
                        kind: kind,
                        model: model,
                        text: inline,
                        bodyZ: bodyZ,
                        redactions: red.count + redactedRaw.count,
                        rawJson: redactedRaw.text,
                        nativeType: nativeType
                    ))
                    seq += 1
                } else if let blocks = message["content"] as? [[String: Any]] {
                    for (idx, block) in blocks.enumerated() {
                        let bType = block["type"] as? String ?? "text"
                        switch bType {
                        case "text":
                            let txt = block["text"] as? String ?? ""
                            let red = redactor.redact(txt)
                            let (inline, bodyZ) = AdapterHelpers.splitTextAndBody(red.text)
                            let kind = role == "user" ? EventKind.user.rawValue : EventKind.assistant.rawValue
                            if kind == EventKind.user.rawValue && session.firstPrompt == nil && !red.text.isEmpty {
                                session.firstPrompt = String(red.text.prefix(200))
                                session.title = String(red.text.prefix(80))
                            }
                            batch.events.append(EventRecord(
                                key: "\(sessionKey):\(uuid):\(idx)",
                                sessionKey: sessionKey,
                                parentKey: parentUuid,
                                seq: seq,
                                ts: ts,
                                kind: kind,
                                model: model,
                                text: inline,
                                bodyZ: bodyZ,
                                redactions: red.count,
                                rawJson: idx == 0 ? redactedRaw.text : nil,
                                nativeType: nativeType
                            ))
                            seq += 1
                        case "thinking":
                            let txt = block["thinking"] as? String ?? ""
                            let red = redactor.redact(txt)
                            let (inline, bodyZ) = AdapterHelpers.splitTextAndBody(red.text)
                            batch.events.append(EventRecord(
                                key: "\(sessionKey):\(uuid):\(idx)",
                                sessionKey: sessionKey,
                                parentKey: parentUuid,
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
                        case "tool_use":
                            let name = block["name"] as? String ?? "tool"
                            let callId = block["id"] as? String
                            let inputData = (try? JSONSerialization.data(withJSONObject: block["input"] ?? [:])) ?? Data()
                            let inputStr = String(data: inputData, encoding: .utf8) ?? "{}"
                            let red = redactor.redact(inputStr)
                            let (inline, bodyZ) = AdapterHelpers.splitTextAndBody(red.text)
                            session.toolCallCount += 1
                            batch.events.append(EventRecord(
                                key: "\(sessionKey):\(uuid):\(idx)",
                                sessionKey: sessionKey,
                                parentKey: parentUuid,
                                seq: seq,
                                ts: ts,
                                kind: EventKind.toolCall.rawValue,
                                model: model,
                                text: inline,
                                bodyZ: bodyZ,
                                toolName: name,
                                callId: callId,
                                redactions: red.count,
                                nativeType: "tool_use"
                            ))
                            seq += 1
                        case "tool_result":
                            let callId = block["tool_use_id"] as? String
                            let isErr = (block["is_error"] as? Bool ?? false) ? 1 : 0
                            if isErr == 1 { session.toolErrorCount += 1 }
                            let rawContent = block["content"] as? String ?? ""
                            let red = redactor.redact(rawContent)
                            let (inline, bodyZ) = AdapterHelpers.splitTextAndBody(red.text)
                            batch.events.append(EventRecord(
                                key: "\(sessionKey):\(uuid):\(idx)",
                                sessionKey: sessionKey,
                                parentKey: parentUuid,
                                seq: seq,
                                ts: ts,
                                kind: EventKind.toolResult.rawValue,
                                model: model,
                                text: inline,
                                bodyZ: bodyZ,
                                callId: callId,
                                isError: isErr,
                                redactions: red.count,
                                nativeType: "tool_result"
                            ))
                            seq += 1
                        default:
                            break
                        }
                    }
                }
            }
        }

        if minTs < .max { session.startedAt = minTs }
        if maxTs > 0 { session.endedAt = maxTs }
        session.eventCount = batch.events.count
        batch.sessions = [session]
        return batch
    }
}
