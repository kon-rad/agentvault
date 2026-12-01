import Foundation

public struct PiAgentAdapter: SourceAdapter {
    public let harness: HarnessKind = .piAgent
    private let rootPath: String

    public init(rootPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(".pi/agent/sessions")) {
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
                    harness: .piAgent,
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
        let sessionKey = "pi-agent:\(machineId):\(nativeId)"
        var session = SessionRecord(
            key: sessionKey,
            harness: HarnessKind.piAgent.rawValue,
            machine: machineId,
            nativeId: nativeId,
            startedAt: Int64(Date().timeIntervalSince1970)
        )
        var seq = 0

        for (lineOffset, rawLine) in lines {
            let redactedRaw = redactor.redact(rawLine)
            guard let data = rawLine.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            if let version = obj["version"] as? Int, version < 3 {
                batch.issues.append(IngestIssueRecord(
                    harness: HarnessKind.piAgent.rawValue,
                    harnessVersion: "v\(version)",
                    kind: "unsupported_version",
                    nativeType: "header",
                    count: 1,
                    lastSeen: Int64(Date().timeIntervalSince1970)
                ))
                return batch
            }
            let ts = AdapterHelpers.parseISO8601(obj["timestamp"] as? String)
            let role = obj["role"] as? String ?? "assistant"
            let content = obj["content"] as? String ?? ""
            let red = redactor.redact(content)
            let (inline, bodyZ) = AdapterHelpers.splitTextAndBody(red.text)
            let kind = role == "user" ? EventKind.user.rawValue : EventKind.assistant.rawValue
            if kind == EventKind.user.rawValue && session.firstPrompt == nil && !red.text.isEmpty {
                session.firstPrompt = String(red.text.prefix(200))
                session.title = String(red.text.prefix(80))
            }
            batch.events.append(EventRecord(
                key: "\(sessionKey):\(lineOffset)",
                sessionKey: sessionKey,
                parentKey: obj["parentId"] as? String,
                seq: seq,
                ts: ts,
                kind: kind,
                model: obj["model"] as? String,
                text: inline,
                bodyZ: bodyZ,
                redactions: red.count,
                rawJson: redactedRaw.text,
                nativeType: role
            ))
            seq += 1
        }
        session.eventCount = batch.events.count
        if !batch.events.isEmpty {
            batch.sessions = [session]
        }
        return batch
    }
}
