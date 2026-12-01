import Foundation
import GRDB

public enum DashboardRange: String, CaseIterable, Identifiable, Sendable {
    case d7 = "7D"
    case d30 = "30D"
    case d90 = "90D"
    case all = "All"

    public var id: String { rawValue }

    public var days: Int? {
        switch self {
        case .d7: return 7
        case .d30: return 30
        case .d90: return 90
        case .all: return nil
        }
    }

    public func sinceTimestamp(now: Date = Date()) -> Int64? {
        guard let d = days else { return nil }
        return Int64(now.timeIntervalSince1970) - Int64(d * 86_400)
    }
}

public struct DailySparklinePoint: Identifiable, Sendable {
    public var id: Date { date }
    public let date: Date
    public let sessions: Int
    public let activeProjects: Int
    public let tokens: Int
    public let costUsd: Double
    public let toolCalls: Int
    public let toolErrorRate: Double
}

public struct DailyHarnessPoint: Identifiable, Sendable {
    public var id: String { "\(date.timeIntervalSince1970)-\(harness)" }
    public let date: Date
    public let harness: String
    public let sessions: Int
}

public enum TokenSeriesKind: String, CaseIterable, Sendable {
    case input = "Input"
    case output = "Output"
    case cacheRead = "Cache Read"
    case cacheWrite = "Cache Write"
    case reasoning = "Reasoning"
}

public struct DailyTokenPoint: Identifiable, Sendable {
    public var id: String { "\(date.timeIntervalSince1970)-\(kind.rawValue)" }
    public let date: Date
    public let kind: TokenSeriesKind
    public let tokens: Int
}

public struct DailyModelCostPoint: Identifiable, Sendable {
    public var id: String { "\(date.timeIntervalSince1970)-\(model)" }
    public let date: Date
    public let model: String
    public let costUsd: Double
}

public struct DailyReportedCostPoint: Identifiable, Sendable {
    public var id: Date { date }
    public let date: Date
    public let reportedUsd: Double
}

public struct ProjectStat: Identifiable, Sendable {
    public var id: String { projectRoot }
    public let projectRoot: String
    public let displayName: String
    public let totalTokens: Int
    public let sessionCount: Int
}

public struct ModelShareStat: Identifiable, Sendable {
    public var id: String { model }
    public let model: String
    public let totalTokens: Int
    public let sharePercent: Double
    public let sessionCount: Int
}

public struct ToolStat: Identifiable, Sendable {
    public var id: String { toolName }
    public let toolName: String
    public let callCount: Int
    public let errorCount: Int
    public var errorRate: Double {
        callCount > 0 ? Double(errorCount) / Double(callCount) : 0
    }
}

public struct HeatmapCell: Identifiable, Sendable {
    public var id: String { "\(weekday)-\(hour)" }
    /// 1 = Mon ... 7 = Sun
    public let weekday: Int
    /// 0 ... 23
    public let hour: Int
    public let count: Int
}

public struct CalendarDayActivity: Identifiable, Sendable {
    public var id: Date { date }
    public let date: Date
    public let sessions: Int
    public let tokens: Int
}

public struct LimitWindowLatest: Identifiable, Sendable {
    public var id: String { window }
    public let window: String
    public let windowMinutes: Int?
    public let usedPercent: Double
    public let resetsAt: Int64?
    public let planType: String?
    public let observedAt: Int64
}

public struct LimitBurnPoint: Identifiable, Sendable {
    public var id: String { "\(window)-\(date.timeIntervalSince1970)" }
    public let window: String
    public let date: Date
    public let usedPercent: Double
}

public struct HarnessSourceHealth: Identifiable, Sendable {
    public var id: String { harness }
    public let harness: String
    public let sourceCount: Int
    public let errorCount: Int
    public let lastIngestedAt: Int64?
}

public struct EmbeddingHealth: Sendable {
    public let embeddedEvents: Int
    public let eligibleEvents: Int
    public let totalChunks: Int
    public let modelName: String
    public let serverOnline: Bool

    public var coverageRatio: Double {
        eligibleEvents > 0 ? Double(embeddedEvents) / Double(eligibleEvents) : 0
    }
}

public struct DashboardSnapshot: Sendable {
    public let range: DashboardRange
    public let generatedAt: Date

    // KPIs
    public let totalSessions: Int
    public let activeProjects: Int
    public let totalTokens: Int
    public let cost: CostBreakdown
    public let reportedCostUsd: Double
    public let totalToolCalls: Int
    public let totalToolErrors: Int
    public var toolErrorRate: Double {
        totalToolCalls > 0 ? Double(totalToolErrors) / Double(totalToolCalls) : 0
    }
    public let sparkline30D: [DailySparklinePoint]

    // Charts
    public let activityByHarness: [DailyHarnessPoint]
    public let tokensByType: [DailyTokenPoint]
    public let costByModel: [DailyModelCostPoint]
    public let reportedCostByDay: [DailyReportedCostPoint]
    public let topProjects: [ProjectStat]
    public let modelShares: [ModelShareStat]
    public let topTools: [ToolStat]
    public let heatmap: [HeatmapCell]
    public let calendarActivity: [CalendarDayActivity]
    public let latestLimits: [LimitWindowLatest]
    public let limitBurnHistory: [LimitBurnPoint]
    public let sourceHealth: [HarnessSourceHealth]
    public let ingestIssues: [IngestIssueRecord]
    public let embeddingHealth: EmbeddingHealth
}

public final class AnalyticsEngine: Sendable {
    private let db: VaultDatabase
    private let prices: PriceCatalog
    private let config: VaultConfig

    public init(
        db: VaultDatabase,
        prices: PriceCatalog = PriceCatalog.load(),
        config: VaultConfig = VaultConfig.load()
    ) {
        self.db = db
        self.prices = prices
        self.config = config
    }

    public func loadDashboard(range: DashboardRange, checkEmbeddingServer: Bool = true) async throws -> DashboardSnapshot {
        let now = Date()
        let since = range.sinceTimestamp(now: now)
        let sparkSince = Int64(now.timeIntervalSince1970) - Int64(30 * 86_400)
        let prices = self.prices
        let modelName = self.config.embeddingModel

        let serverOnline: Bool
        if checkEmbeddingServer {
            serverOnline = await Self.probeEmbeddingServer(url: config.embeddingEndpoint)
        } else {
            serverOnline = false
        }

        return try await db.dbPool.read { db in
            let cal = Calendar.current
            func startOfDay(_ ts: Int64) -> Date {
                cal.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(ts)))
            }

            // 1. Sessions in range
            let sessionSQL = since != nil
                ? "SELECT * FROM sessions WHERE started_at >= ?"
                : "SELECT * FROM sessions"
            let sessionArgs: StatementArguments = since != nil ? [since!] : []
            let sessions = try SessionRecord.fetchAll(db, sql: sessionSQL, arguments: sessionArgs)

            let totalSessions = sessions.count
            let activeProjects = Set(sessions.compactMap { $0.projectRoot }.filter { !$0.isEmpty }).count
            let totalToolCalls = sessions.reduce(0) { $0 + $1.toolCallCount }
            let totalToolErrors = sessions.reduce(0) { $0 + $1.toolErrorCount }
            let reportedCostUsd = sessions.compactMap(\.costReportedUsd).reduce(0, +)

            // Activity by harness per day & reported cost per day & heatmap
            var harnessDayCounts: [Date: [String: Int]] = [:]
            var reportedByDay: [Date: Double] = [:]
            var heatmapCounts: [String: Int] = [:]
            var projectStatsMap: [String: (tokens: Int, count: Int)] = [:]

            for s in sessions {
                let day = startOfDay(s.startedAt)
                harnessDayCounts[day, default: [:]][s.harness, default: 0] += 1
                if let rep = s.costReportedUsd, rep > 0 {
                    reportedByDay[day, default: 0] += rep
                }
                let dt = Date(timeIntervalSince1970: TimeInterval(s.startedAt))
                let rawWeekday = cal.component(.weekday, from: dt) // 1=Sun..7=Sat
                let isoWeekday = rawWeekday == 1 ? 7 : rawWeekday - 1 // 1=Mon..7=Sun
                let hour = cal.component(.hour, from: dt)
                heatmapCounts["\(isoWeekday)-\(hour)", default: 0] += 1

                let projKey = (s.projectRoot?.isEmpty == false) ? s.projectRoot! : "(No Project)"
                var cur = projectStatsMap[projKey] ?? (0, 0)
                cur.tokens += s.totalTokens
                cur.count += 1
                projectStatsMap[projKey] = cur
            }

            let activityByHarness: [DailyHarnessPoint] = harnessDayCounts.flatMap { day, map in
                map.map { DailyHarnessPoint(date: day, harness: $0.key, sessions: $0.value) }
            }.sorted { $0.date < $1.date }

            let reportedCostByDay: [DailyReportedCostPoint] = reportedByDay
                .map { DailyReportedCostPoint(date: $0.key, reportedUsd: $0.value) }
                .sorted { $0.date < $1.date }

            let topProjects: [ProjectStat] = projectStatsMap
                .map { key, val in
                    let name = key == "(No Project)" ? key : URL(fileURLWithPath: key).lastPathComponent
                    return ProjectStat(projectRoot: key, displayName: name, totalTokens: val.tokens, sessionCount: val.count)
                }
                .sorted { $0.totalTokens > $1.totalTokens }
                .prefix(10)
                .map { $0 }

            var heatmap: [HeatmapCell] = []
            for w in 1...7 {
                for h in 0..<24 {
                    heatmap.append(HeatmapCell(weekday: w, hour: h, count: heatmapCounts["\(w)-\(h)", default: 0]))
                }
            }

            // 2. Usage + fallback sessions without usage rows for tokens, cost, model share
            struct TokenSlice {
                let ts: Int64
                let model: String
                let input: Int
                let output: Int
                let cacheRead: Int
                let cacheWrite: Int
                let reasoning: Int
                let sessionKey: String
            }

            let usageSQL = since != nil
                ? "SELECT session_key, ts, model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens FROM usage WHERE ts >= ?"
                : "SELECT session_key, ts, model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens FROM usage"
            let usageRows = try Row.fetchAll(db, sql: usageSQL, arguments: sessionArgs)

            var sessionsWithUsage = Set<String>()
            var slices: [TokenSlice] = []
            slices.reserveCapacity(usageRows.count + sessions.count)

            for r in usageRows {
                let sk: String = r["session_key"]
                sessionsWithUsage.insert(sk)
                slices.append(TokenSlice(
                    ts: r["ts"],
                    model: (r["model"] as String?) ?? "unknown",
                    input: r["input_tokens"] ?? 0,
                    output: r["output_tokens"] ?? 0,
                    cacheRead: r["cache_read_tokens"] ?? 0,
                    cacheWrite: r["cache_write_tokens"] ?? 0,
                    reasoning: r["reasoning_tokens"] ?? 0,
                    sessionKey: sk
                ))
            }

            // Include sessions that have token counts on the session row but no usage rows (e.g. Hermes)
            for s in sessions where !sessionsWithUsage.contains(s.key) && s.totalTokens > 0 {
                slices.append(TokenSlice(
                    ts: s.startedAt,
                    model: s.model ?? "unknown",
                    input: s.inputTokens,
                    output: s.outputTokens,
                    cacheRead: s.cacheReadTokens,
                    cacheWrite: s.cacheWriteTokens,
                    reasoning: s.reasoningTokens,
                    sessionKey: s.key
                ))
            }

            var totalTokens = 0
            var pricedUsd = 0.0
            var unpricedTokens = 0
            var unpricedModels = Set<String>()

            var dailyTokenBuckets: [Date: (inT: Int, outT: Int, crT: Int, cwT: Int, rT: Int)] = [:]
            var dailyModelCost: [Date: [String: Double]] = [:]
            var modelTokenTotals: [String: Int] = [:]
            var modelSessionSets: [String: Set<String>] = [:]

            for sl in slices {
                let sum = sl.input + sl.output + sl.cacheRead + sl.cacheWrite + sl.reasoning
                guard sum > 0 else { continue }
                totalTokens += sum

                let day = startOfDay(sl.ts)
                var dtb = dailyTokenBuckets[day] ?? (0, 0, 0, 0, 0)
                dtb.inT += sl.input
                dtb.outT += sl.output
                dtb.crT += sl.cacheRead
                dtb.cwT += sl.cacheWrite
                dtb.rT += sl.reasoning
                dailyTokenBuckets[day] = dtb

                let modelLabel = sl.model.isEmpty ? "unknown" : sl.model
                modelTokenTotals[modelLabel, default: 0] += sum
                modelSessionSets[modelLabel, default: []].insert(sl.sessionKey)

                let calc = prices.calculate(
                    model: sl.model,
                    input: sl.input,
                    output: sl.output,
                    cacheRead: sl.cacheRead,
                    cacheWrite: sl.cacheWrite,
                    reasoning: sl.reasoning
                )
                if let usd = calc.usd {
                    pricedUsd += usd
                    if usd > 0 {
                        dailyModelCost[day, default: [:]][modelLabel, default: 0] += usd
                    }
                } else {
                    unpricedTokens += calc.totalTokens
                    unpricedModels.insert(modelLabel)
                }
            }

            let costBreakdown = CostBreakdown(
                pricedUsd: pricedUsd,
                unpricedTokens: unpricedTokens,
                unpricedModels: unpricedModels.sorted()
            )

            var tokensByType: [DailyTokenPoint] = []
            for (day, b) in dailyTokenBuckets.sorted(by: { $0.key < $1.key }) {
                tokensByType.append(DailyTokenPoint(date: day, kind: .input, tokens: b.inT))
                tokensByType.append(DailyTokenPoint(date: day, kind: .output, tokens: b.outT))
                tokensByType.append(DailyTokenPoint(date: day, kind: .cacheRead, tokens: b.crT))
                tokensByType.append(DailyTokenPoint(date: day, kind: .cacheWrite, tokens: b.cwT))
                tokensByType.append(DailyTokenPoint(date: day, kind: .reasoning, tokens: b.rT))
            }

            // Keep top 6 models by cost distinct in daily cost chart, group rest into "Other"
            var totalCostPerModel: [String: Double] = [:]
            for (_, mMap) in dailyModelCost {
                for (m, c) in mMap { totalCostPerModel[m, default: 0] += c }
            }
            let topCostModels = Set(totalCostPerModel.sorted { $0.value > $1.value }.prefix(6).map(\.key))
            var costByModel: [DailyModelCostPoint] = []
            for (day, mMap) in dailyModelCost.sorted(by: { $0.key < $1.key }) {
                var collapsed: [String: Double] = [:]
                for (m, c) in mMap {
                    let bucket = topCostModels.contains(m) ? m : "Other"
                    collapsed[bucket, default: 0] += c
                }
                for (m, c) in collapsed {
                    costByModel.append(DailyModelCostPoint(date: day, model: m, costUsd: c))
                }
            }

            let modelShares: [ModelShareStat] = modelTokenTotals
                .map { m, tok in
                    let pct = totalTokens > 0 ? (Double(tok) / Double(totalTokens)) * 100.0 : 0
                    return ModelShareStat(model: m, totalTokens: tok, sharePercent: pct, sessionCount: modelSessionSets[m]?.count ?? 0)
                }
                .sorted { $0.totalTokens > $1.totalTokens }
                .prefix(12)
                .map { $0 }

            // 3. Top 15 tools
            let toolSQL = since != nil
                ? """
                  SELECT tool_name, count(*) AS calls, sum(CASE WHEN is_error = 1 THEN 1 ELSE 0 END) AS errs
                  FROM events
                  WHERE tool_name IS NOT NULL AND tool_name != '' AND ts >= ?
                  GROUP BY tool_name
                  ORDER BY calls DESC
                  LIMIT 15
                  """
                : """
                  SELECT tool_name, count(*) AS calls, sum(CASE WHEN is_error = 1 THEN 1 ELSE 0 END) AS errs
                  FROM events
                  WHERE tool_name IS NOT NULL AND tool_name != ''
                  GROUP BY tool_name
                  ORDER BY calls DESC
                  LIMIT 15
                  """
            let topTools: [ToolStat] = try Row.fetchAll(db, sql: toolSQL, arguments: sessionArgs).map { r in
                ToolStat(toolName: r["tool_name"], callCount: r["calls"] ?? 0, errorCount: r["errs"] ?? 0)
            }

            // 4. 30-day sparklines (always last 30 days)
            let sparkSessions = try SessionRecord.fetchAll(db, sql: "SELECT * FROM sessions WHERE started_at >= ?", arguments: [sparkSince])
            var sparkBuckets: [Date: (sessions: Int, projects: Set<String>, tokens: Int, cost: Double, tools: Int, errs: Int)] = [:]
            for s in sparkSessions {
                let d = startOfDay(s.startedAt)
                var b = sparkBuckets[d] ?? (0, [], 0, 0, 0, 0)
                b.sessions += 1
                if let p = s.projectRoot, !p.isEmpty { b.projects.insert(p) }
                b.tokens += s.totalTokens
                b.tools += s.toolCallCount
                b.errs += s.toolErrorCount
                let calc = prices.calculate(model: s.model, input: s.inputTokens, output: s.outputTokens, cacheRead: s.cacheReadTokens, cacheWrite: s.cacheWriteTokens, reasoning: s.reasoningTokens)
                b.cost += calc.usd ?? 0
                sparkBuckets[d] = b
            }
            var sparkline30D: [DailySparklinePoint] = []
            let todayStart = cal.startOfDay(for: now)
            for offset in stride(from: -29, through: 0, by: 1) {
                if let d = cal.date(byAdding: .day, value: offset, to: todayStart) {
                    let b = sparkBuckets[d]
                    let tools = b?.tools ?? 0
                    let errs = b?.errs ?? 0
                    sparkline30D.append(DailySparklinePoint(
                        date: d,
                        sessions: b?.sessions ?? 0,
                        activeProjects: b?.projects.count ?? 0,
                        tokens: b?.tokens ?? 0,
                        costUsd: b?.cost ?? 0,
                        toolCalls: tools,
                        toolErrorRate: tools > 0 ? Double(errs) / Double(tools) : 0
                    ))
                }
            }

            // 4b. Full 52-week calendar contribution board (always last 365 days aligned to Sunday/Monday)
            let calStartDate = cal.date(byAdding: .day, value: -364, to: todayStart) ?? todayStart
            let calSince = Int64(calStartDate.timeIntervalSince1970)
            let calRows = try Row.fetchAll(db, sql: """
                SELECT started_at, (input_tokens + output_tokens + cache_read_tokens + cache_write_tokens + reasoning_tokens) AS toks
                FROM sessions
                WHERE started_at >= ?
                """, arguments: [calSince])
            var calDayBuckets: [Date: (sessions: Int, tokens: Int)] = [:]
            for r in calRows {
                let ts: Int64 = r["started_at"]
                let tok: Int = r["toks"] ?? 0
                let d = startOfDay(ts)
                var cur = calDayBuckets[d] ?? (0, 0)
                cur.sessions += 1
                cur.tokens += tok
                calDayBuckets[d] = cur
            }
            var calendarActivity: [CalendarDayActivity] = []
            calendarActivity.reserveCapacity(365)
            for offset in stride(from: -364, through: 0, by: 1) {
                if let d = cal.date(byAdding: .day, value: offset, to: todayStart) {
                    let b = calDayBuckets[d]
                    calendarActivity.append(CalendarDayActivity(
                        date: d,
                        sessions: b?.sessions ?? 0,
                        tokens: b?.tokens ?? 0
                    ))
                }
            }

            // 5. Codex rate limits: latest per window + hourly downsampled burn history
            let latestLimitRows = try Row.fetchAll(db, sql: """
                SELECT l.window, l.window_minutes, l.used_percent, l.resets_at, l.plan_type, l.observed_at
                FROM limit_snapshots l
                INNER JOIN (
                    SELECT window, MAX(observed_at) AS max_obs
                    FROM limit_snapshots
                    GROUP BY window
                ) m ON l.window = m.window AND l.observed_at = m.max_obs
                ORDER BY l.window ASC
                """)
            let latestLimits: [LimitWindowLatest] = latestLimitRows.map { r in
                LimitWindowLatest(
                    window: r["window"],
                    windowMinutes: r["window_minutes"],
                    usedPercent: r["used_percent"] ?? 0,
                    resetsAt: r["resets_at"],
                    planType: r["plan_type"],
                    observedAt: r["observed_at"]
                )
            }

            let burnSince = since ?? (Int64(now.timeIntervalSince1970) - Int64(14 * 86_400))
            let burnRows = try Row.fetchAll(db, sql: """
                SELECT window, (observed_at / 3600) * 3600 AS bucket_ts, MAX(used_percent) AS pct
                FROM limit_snapshots
                WHERE observed_at >= ? AND used_percent IS NOT NULL
                GROUP BY window, bucket_ts
                ORDER BY bucket_ts ASC
                """, arguments: [burnSince])
            let limitBurnHistory: [LimitBurnPoint] = burnRows.map { r in
                let ts: Int64 = r["bucket_ts"]
                return LimitBurnPoint(
                    window: r["window"],
                    date: Date(timeIntervalSince1970: TimeInterval(ts)),
                    usedPercent: r["pct"] ?? 0
                )
            }

            // 6. Ingest health
            let sourceRows = try Row.fetchAll(db, sql: """
                SELECT harness, count(*) AS cnt,
                       sum(CASE WHEN status != 'ok' THEN 1 ELSE 0 END) AS errs,
                       max(last_ingested_at) AS last_sync
                FROM sources
                GROUP BY harness
                ORDER BY harness ASC
                """)
            let sourceHealth: [HarnessSourceHealth] = sourceRows.map { r in
                HarnessSourceHealth(
                    harness: r["harness"],
                    sourceCount: r["cnt"] ?? 0,
                    errorCount: r["errs"] ?? 0,
                    lastIngestedAt: r["last_sync"]
                )
            }

            let ingestIssues = try IngestIssueRecord.order(Column("count").desc).limit(30).fetchAll(db)

            let eligibleEvents: Int = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM events
                WHERE kind IN ('user', 'assistant') AND on_active_branch = 1 AND active = 1
                """) ?? 0
            let embeddedEvents: Int = try Int.fetchOne(db, sql: """
                SELECT count(DISTINCT event_id) FROM event_embeddings
                """) ?? 0
            let totalChunks: Int = try Int.fetchOne(db, sql: "SELECT count(*) FROM event_embeddings") ?? 0

            let embeddingHealth = EmbeddingHealth(
                embeddedEvents: embeddedEvents,
                eligibleEvents: eligibleEvents,
                totalChunks: totalChunks,
                modelName: modelName,
                serverOnline: serverOnline
            )

            return DashboardSnapshot(
                range: range,
                generatedAt: now,
                totalSessions: totalSessions,
                activeProjects: activeProjects,
                totalTokens: totalTokens,
                cost: costBreakdown,
                reportedCostUsd: reportedCostUsd,
                totalToolCalls: totalToolCalls,
                totalToolErrors: totalToolErrors,
                sparkline30D: sparkline30D,
                activityByHarness: activityByHarness,
                tokensByType: tokensByType,
                costByModel: costByModel,
                reportedCostByDay: reportedCostByDay,
                topProjects: topProjects,
                modelShares: modelShares,
                topTools: topTools,
                heatmap: heatmap,
                calendarActivity: calendarActivity,
                latestLimits: latestLimits,
                limitBurnHistory: limitBurnHistory,
                sourceHealth: sourceHealth,
                ingestIssues: ingestIssues,
                embeddingHealth: embeddingHealth
            )
        }
    }

    private static func probeEmbeddingServer(url: URL) async -> Bool {
        guard let scheme = url.scheme, let host = url.host else { return false }
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = host
        comps.port = url.port
        comps.path = "/"
        guard let probeURL = comps.url else { return false }

        var req = URLRequest(url: probeURL)
        req.timeoutInterval = 1.5
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse {
                return http.statusCode < 500
            }
            return true
        } catch {
            return false
        }
    }
}
