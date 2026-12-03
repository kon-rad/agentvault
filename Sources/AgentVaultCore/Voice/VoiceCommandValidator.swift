import Foundation

public enum VoiceValidationError: Error, LocalizedError, Equatable, Sendable {
    case emptyResponse
    case invalidJSON(String)
    case noValidOperations

    public var errorDescription: String? {
        switch self {
        case .emptyResponse:
            return "LLM returned an empty response."
        case .invalidJSON(let detail):
            return "Could not parse voice command JSON: \(detail)"
        case .noValidOperations:
            return "No valid AgentVault operations were produced."
        }
    }
}

public enum VoiceCommandValidator {
    public static let maxOperationsPerTurn = 8

    /// Strips `<think>...</think>` blocks, markdown code fences, and extracts the outermost JSON object.
    public static func sanitizeJSON(_ raw: String) -> String {
        var text = raw
        if let regex = try? NSRegularExpression(pattern: "<think>[\\s\\S]*?</think>", options: [.caseInsensitive]) {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            if let firstNewline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNewline)...])
            }
            if let closingFence = text.range(of: "```", options: .backwards) {
                text = String(text[..<closingFence.lowerBound])
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let firstBrace = text.firstIndex(of: "{"),
           let lastBrace = text.lastIndex(of: "}"),
           firstBrace <= lastBrace {
            return String(text[firstBrace...lastBrace])
        }
        return text
    }

    public static func decodeAndValidate(
        rawJSON: String,
        context: VoiceContextSnapshot
    ) throws -> VoiceCommandResponse {
        let cleaned = sanitizeJSON(rawJSON)
        guard !cleaned.isEmpty else {
            throw VoiceValidationError.emptyResponse
        }
        guard let data = cleaned.data(using: .utf8) else {
            throw VoiceValidationError.invalidJSON("Non-UTF8 payload")
        }

        let decoded: VoiceCommandResponse
        do {
            decoded = try JSONDecoder().decode(VoiceCommandResponse.self, from: data)
        } catch {
            throw VoiceValidationError.invalidJSON(error.localizedDescription)
        }

        let validHarnesses = Set(
            (context.availableHarnesses.isEmpty ? HarnessKind.allCases.map(\.rawValue) : context.availableHarnesses)
                .map { $0.lowercased() }
        )

        var validatedOps: [VoiceOperation] = []
        for op in decoded.commands.prefix(maxOperationsPerTurn) {
            if let sanitized = validateOperation(op, validHarnesses: validHarnesses, context: context) {
                validatedOps.append(sanitized)
            }
        }

        let confidence = min(max(decoded.confidence, 0.0), 1.0)
        let summary = decoded.summary.trimmingCharacters(in: .whitespacesAndNewlines)

        if validatedOps.isEmpty {
            if let clar = decoded.clarification, !clar.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return VoiceCommandResponse(
                    commands: [.noop],
                    summary: summary.isEmpty ? "Clarification needed" : summary,
                    confidence: confidence,
                    clarification: clar
                )
            }
            throw VoiceValidationError.noValidOperations
        }

        return VoiceCommandResponse(
            commands: validatedOps,
            summary: summary.isEmpty ? defaultSummary(for: validatedOps) : summary,
            confidence: confidence,
            clarification: decoded.clarification
        )
    }

    private static func validateOperation(
        _ op: VoiceOperation,
        validHarnesses: Set<String>,
        context: VoiceContextSnapshot
    ) -> VoiceOperation? {
        switch op {
        case .navigateTab, .syncNow, .noop, .timelineSetSubagents, .timelineHandControl:
            return op

        case .setGlobalHarness(let harness):
            let norm = normalizeHarness(harness, validHarnesses: validHarnesses)
            guard let resolved = norm else { return nil }
            return .setGlobalHarness(harness: resolved)

        case .resetFilters(let scope):
            let norm = scope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return .resetFilters(scope: norm == "current_tab" ? "current_tab" : "all")

        case .dashboardSetRange(let range):
            let norm = normalizeRange(range)
            return .dashboardSetRange(range: norm)

        case .timelineSetPreset(let preset):
            let norm = normalizeTimelinePreset(preset)
            return .timelineSetPreset(preset: norm)

        case .timelineSetCustomRange(let startIso, let endIso):
            guard let startDate = parseISO8601(startIso),
                  let endDate = parseISO8601(endIso) else {
                return nil
            }
            let formatter = ISO8601DateFormatter()
            if startDate <= endDate {
                return .timelineSetCustomRange(
                    startIso: formatter.string(from: startDate),
                    endIso: formatter.string(from: endDate)
                )
            } else {
                // Swap inverted bounds gracefully
                return .timelineSetCustomRange(
                    startIso: formatter.string(from: endDate),
                    endIso: formatter.string(from: startDate)
                )
            }

        case .timelineSetHarnesses(let harnesses):
            let resolved = harnesses.compactMap { h -> String? in
                let r = normalizeHarness(h, validHarnesses: validHarnesses)
                return r == "all" ? nil : r
            }
            return .timelineSetHarnesses(harnesses: Array(Set(resolved)).sorted())

        case .timelineSetCategories(let categories):
            let allowed = Set(["tool_call", "error", "user", "assistant", "thinking"])
            let filtered = categories
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_") }
                .filter { allowed.contains($0) }
            return .timelineSetCategories(categories: Array(Set(filtered)).sorted())

        case .timelinePlayback(let action, let speed, let autoSkipIdle):
            let norm = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["play", "pause", "toggle", "reset"].contains(norm) else { return nil }
            let clampedSpeed: Double? = speed.map { s in
                if s <= 2 { return 1 }
                if s <= 25 { return 10 }
                if s <= 150 { return 60 }
                return 300
            }
            return .timelinePlayback(action: norm, speed: clampedSpeed, autoSkipIdle: autoSkipIdle)

        case .timelineCamera(let action):
            let norm = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["reset", "zoom_in", "zoom_out", "focus_latest"].contains(norm) else { return nil }
            return .timelineCamera(action: norm)

        case .sessionsSetFilters(let harness, let machine, let project, let model, let range, let errorsOnly, let includeSubagents, let sort):
            let resolvedHarness = harness.flatMap { normalizeHarness($0, validHarnesses: validHarnesses) }
            let resolvedMachine = machine.flatMap { resolveMachine($0, context: context) }
            let resolvedProject = project.flatMap { resolveFacet($0, candidates: context.availableProjects) }
            let resolvedModel = model.flatMap { resolveFacet($0, candidates: context.availableModels) }
            let resolvedRange = range.map { normalizeRange($0) }
            let resolvedSort = sort.flatMap { normalizeSort($0) }
            return .sessionsSetFilters(
                harness: resolvedHarness,
                machine: resolvedMachine,
                project: resolvedProject,
                model: resolvedModel,
                range: resolvedRange,
                errorsOnly: errorsOnly,
                includeSubagents: includeSubagents,
                sort: resolvedSort
            )

        case .sessionsOpen(let which, let sessionKey):
            let normWhich = which?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let cleanKey = sessionKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            if (normWhich == nil || normWhich!.isEmpty) && (cleanKey == nil || cleanKey!.isEmpty) {
                return nil
            }
            return .sessionsOpen(which: normWhich, sessionKey: cleanKey)

        case .searchRun(let query, let mode, let harness, let project, let kind, let range):
            let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { return nil }
            let resolvedMode = mode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let safeMode = (resolvedMode != nil && ["exact", "semantic", "hybrid"].contains(resolvedMode!)) ? resolvedMode : nil
            let resolvedHarness = harness.flatMap { normalizeHarness($0, validHarnesses: validHarnesses) }
            let resolvedProject = project.flatMap { resolveFacet($0, candidates: context.availableProjects) }
            let resolvedKind = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let safeKind = (resolvedKind != nil && ["all", "user", "assistant", "thinking", "tool_call", "tool_result"].contains(resolvedKind!)) ? resolvedKind : nil
            let resolvedRange = range.map { normalizeRange($0) }
            return .searchRun(
                query: q,
                mode: safeMode,
                harness: resolvedHarness,
                project: resolvedProject,
                kind: safeKind,
                range: resolvedRange
            )

        case .spatialMode(let action):
            let norm = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["enter", "exit", "toggle"].contains(norm) else { return nil }
            return .spatialMode(action: norm)

        case .spatialScene(let scene):
            let norm = scene.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch norm {
            case "timeline", "3d-timeline", "3d timeline":
                return .spatialScene(scene: "timeline")
            case "embedding-space", "embedding_space", "embedding space", "embeddings":
                return .spatialScene(scene: "embedding-space")
            default:
                return nil
            }

        case .spatialTransform(let action):
            let norm = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["bring_closer", "push_back", "scale_up", "scale_down", "reset_room"].contains(norm) else { return nil }
            return .spatialTransform(action: norm)
        }
    }

    // MARK: - Resolution Helpers

    public static func normalizeHarness(_ raw: String, validHarnesses: Set<String>) -> String? {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if norm == "all" || norm == "any" { return "all" }
        if validHarnesses.contains(norm) { return norm }
        switch norm {
        case "claude", "claude code", "clawed", "cloud code": return validHarnesses.contains("claude-code") ? "claude-code" : nil
        case "code x", "openai codex": return validHarnesses.contains("codex") ? "codex" : nil
        case "herms", "hermes agent": return validHarnesses.contains("hermes") ? "hermes" : nil
        case "pi", "pi agent", "pie agent": return validHarnesses.contains("pi-agent") ? "pi-agent" : nil
        case "antigravity", "anti gravity": return validHarnesses.contains("agy") ? "agy" : nil
        default:
            return validHarnesses.first { $0.contains(norm) || norm.contains($0) }
        }
    }

    public static func resolveMachine(_ raw: String, context: VoiceContextSnapshot) -> String? {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if norm == "all" { return "all" }
        if let exact = context.availableMachines.first(where: { $0.lowercased() == norm }) {
            return exact
        }
        // Match against display name aliases
        for (id, alias) in context.machineDisplayNames {
            if alias.lowercased() == norm || alias.lowercased().contains(norm) {
                return id
            }
        }
        return context.availableMachines.first(where: { $0.lowercased().contains(norm) })
    }

    public static func resolveFacet(_ raw: String, candidates: [String]) -> String? {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if norm == "all" { return "all" }
        guard !norm.isEmpty else { return nil }
        if let exact = candidates.first(where: { $0.lowercased() == norm }) {
            return exact
        }
        // Match last path component first (e.g. "agentvault" -> "/Users/.../AgentVault")
        if let byBasename = candidates.first(where: {
            URL(fileURLWithPath: $0).lastPathComponent.lowercased() == norm
        }) {
            return byBasename
        }
        // Fallback: substring match
        return candidates.first(where: { $0.lowercased().contains(norm) })
    }

    private static func normalizeRange(_ raw: String) -> String {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "24h", "1d", "7d", "week", "7 days": return "7d"
        case "30d", "month", "30 days": return "30d"
        case "90d", "quarter", "90 days": return "90d"
        default: return "all"
        }
    }

    private static func normalizeTimelinePreset(_ raw: String) -> String {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "15m", "15min": return "15m"
        case "1h", "60m": return "1h"
        case "6h": return "6h"
        case "24h", "1d": return "24h"
        case "7d", "1w": return "7d"
        case "30d", "1m": return "30d"
        default: return "24h"
        }
    }

    private static func normalizeSort(_ raw: String) -> String? {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "updated_desc", "newest", "recent", "started_desc": return "updated_desc"
        case "tokens_desc", "tokens", "events_desc": return "tokens_desc"
        case "cost_desc", "cost", "expensive": return "cost_desc"
        default: return nil
        }
    }

    public static func parseISO8601(_ str: String) -> Date? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: str) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        if let d = f2.date(from: str) { return d }
        let f3 = DateFormatter()
        f3.locale = Locale(identifier: "en_US_POSIX")
        f3.dateFormat = "yyyy-MM-dd"
        return f3.date(from: str)
    }

    private static func defaultSummary(for ops: [VoiceOperation]) -> String {
        if ops.count == 1 {
            return ops[0].opName.replacingOccurrences(of: "_", with: " ").capitalized
        }
        return "Applied \(ops.count) voice operations"
    }
}
