import SwiftUI
import Charts
import AgentVaultCore

@MainActor
final class DashboardViewModel: ObservableObject {
    @Published var range: DashboardRange = .d30
    @Published var snapshot: DashboardSnapshot?
    @Published var isLoading = false

    private let engine: AnalyticsEngine

    init(engine: AnalyticsEngine) {
        self.engine = engine
    }

    func refresh() {
        isLoading = true
        let selectedRange = range
        let engine = self.engine
        Task {
            let snap = try? await engine.loadDashboard(range: selectedRange, checkEmbeddingServer: true)
            self.snapshot = snap
            self.isLoading = false
        }
    }
}

struct DashboardView: View {
    @ObservedObject var state: AppState
    @StateObject private var vm: DashboardViewModel
    @State private var hoveredHarnessDate: Date?

    init(state: AppState) {
        self.state = state
        _vm = StateObject(wrappedValue: DashboardViewModel(engine: state.analyticsEngine))
    }

    private let twoColumns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14)
    ]

    var body: some View {
        VStack(spacing: 0) {
            // Range Picker Bar
            HStack(spacing: 10) {
                Text("Overview")
                    .font(.headline)

                Spacer()

                Text("Range")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("Range", selection: $state.dashboardRange) {
                    ForEach(DashboardRange.allCases) { r in
                        Text(r.rawValue).tag(r)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 220)
                .onChange(of: state.dashboardRange) { _, newRange in
                    vm.range = newRange
                    vm.refresh()
                }

                Button {
                    vm.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(vm.isLoading)
                .help("Refresh dashboard metrics")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            if let snap = vm.snapshot {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        kpiStrip(snap: snap)

                        GitHubHeatmapCard(days: snap.calendarActivity)

                        LazyVGrid(columns: twoColumns, spacing: 14) {
                            activityByHarnessCard(snap: snap)
                            tokensByTypeCard(snap: snap)
                            costByModelCard(snap: snap)
                            topProjectsCard(snap: snap)
                            modelShareCard(snap: snap)
                            topToolsCard(snap: snap)
                            codexRateLimitsCard(snap: snap)
                        }

                        ingestHealthCard(snap: snap)
                    }
                    .padding(16)
                }
            } else {
                ProgressView("Computing dashboard analytics...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            if vm.range != state.dashboardRange {
                vm.range = state.dashboardRange
                vm.refresh()
            } else if vm.snapshot == nil {
                vm.refresh()
            }
        }
    }

    // MARK: - KPI Strip with 30-Day Sparklines

    private func kpiStrip(snap: DashboardSnapshot) -> some View {
        let cols = Array(repeating: GridItem(.flexible(), spacing: 10), count: 6)
        return LazyVGrid(columns: cols, spacing: 10) {
            kpiCard(
                title: "Sessions",
                value: "\(snap.totalSessions)",
                subtitle: "\(snap.range.rawValue) window",
                accent: .blue,
                sparkValues: snap.sparkline30D.map { ($0.date, Double($0.sessions)) }
            )
            kpiCard(
                title: "Active Projects",
                value: "\(snap.activeProjects)",
                subtitle: "distinct roots",
                accent: .teal,
                sparkValues: snap.sparkline30D.map { ($0.date, Double($0.activeProjects)) }
            )
            kpiCard(
                title: "Total Tokens",
                value: UIFormat.tokens(snap.totalTokens),
                subtitle: "in + out + cache",
                accent: .indigo,
                sparkValues: snap.sparkline30D.map { ($0.date, Double($0.tokens)) }
            )
            kpiCard(
                title: "Cost (API List)",
                value: snap.cost.formattedPrimary,
                subtitle: snap.cost.isIncomplete
                    ? "incomplete · \(UIFormat.tokens(snap.cost.unpricedTokens)) unpriced"
                    : (snap.reportedCostUsd > 0 ? String(format: "reported $%.2f", snap.reportedCostUsd) : "USD list price"),
                accent: snap.cost.isIncomplete ? .orange : .green,
                sparkValues: snap.sparkline30D.map { ($0.date, $0.costUsd) }
            )
            kpiCard(
                title: "Tool Calls",
                value: UIFormat.tokens(snap.totalToolCalls),
                subtitle: "across sessions",
                accent: .purple,
                sparkValues: snap.sparkline30D.map { ($0.date, Double($0.toolCalls)) }
            )
            kpiCard(
                title: "Tool Error Rate",
                value: String(format: "%.1f%%", snap.toolErrorRate * 100),
                subtitle: "\(snap.totalToolErrors) errors",
                accent: snap.toolErrorRate > 0.1 ? .red : .secondary,
                sparkValues: snap.sparkline30D.map { ($0.date, $0.toolErrorRate * 100) }
            )
        }
    }

    private func kpiCard(
        title: String,
        value: String,
        subtitle: String,
        accent: Color,
        sparkValues: [(Date, Double)]
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title2.weight(.bold).monospacedDigit())
                .foregroundStyle(title.contains("Cost") && subtitle.hasPrefix("incomplete") ? .orange : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(subtitle.hasPrefix("incomplete") ? .orange : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Chart(sparkValues, id: \.0) { pt in
                AreaMark(
                    x: .value("Day", pt.0),
                    y: .value("Val", pt.1)
                )
                .foregroundStyle(accent.opacity(0.18))
                .interpolationMethod(.catmullRom)

                LineMark(
                    x: .value("Day", pt.0),
                    y: .value("Val", pt.1)
                )
                .foregroundStyle(accent)
                .lineStyle(StrokeStyle(lineWidth: 1.5))
                .interpolationMethod(.catmullRom)
            }
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .frame(height: 28)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - 1. Activity by Harness (Stacked Bar + Hover Date & Exact %)

    private func activityByHarnessCard(snap: DashboardSnapshot) -> some View {
        let harnesses = Array(Set(snap.activityByHarness.map(\.harness))).sorted()
        let cal = Calendar.current
        let hoveredBreakdown: (date: Date, total: Int, slices: [(harness: String, count: Int, pct: Double)])? = {
            guard let target = hoveredHarnessDate else { return nil }
            let targetDay = cal.startOfDay(for: target)
            let dayPoints = snap.activityByHarness.filter { cal.isDate($0.date, inSameDayAs: targetDay) }
            guard !dayPoints.isEmpty else { return nil }
            let total = dayPoints.reduce(0) { $0 + $1.sessions }
            guard total > 0 else { return nil }
            let slices = dayPoints
                .sorted { $0.sessions > $1.sessions }
                .map { (harness: $0.harness, count: $0.sessions, pct: (Double($0.sessions) / Double(total)) * 100.0) }
            return (targetDay, total, slices)
        }()

        return chartCard(title: "Activity by Harness", subtitle: "Sessions per day · hover for date & harness %, click a badge to filter Sessions") {
            VStack(alignment: .leading, spacing: 8) {
                // Hover readout bar
                HStack(spacing: 8) {
                    if let info = hoveredBreakdown {
                        Text(info.date.formatted(.dateTime.month(.abbreviated).day().year()))
                            .font(.caption.weight(.semibold).monospacedDigit())
                        Text("(\(info.total))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        ForEach(info.slices, id: \.harness) { sl in
                            HStack(spacing: 3) {
                                Circle()
                                    .fill(UIFormat.harnessColor(sl.harness))
                                    .frame(width: 6, height: 6)
                                Text("\(UIFormat.harnessDisplayName(sl.harness)) \(String(format: "%.1f%%", sl.pct))")
                                    .font(.caption2.monospacedDigit().weight(.medium))
                            }
                        }
                    } else {
                        Text("Hover over a bar to see date and exact harness share")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                }
                .frame(height: 18)

                Chart {
                    ForEach(snap.activityByHarness) { pt in
                        BarMark(
                            x: .value("Date", pt.date, unit: .day),
                            y: .value("Sessions", pt.sessions)
                        )
                        .foregroundStyle(by: .value("Harness", UIFormat.harnessDisplayName(pt.harness)))
                    }
                    if let info = hoveredBreakdown {
                        RuleMark(x: .value("Hovered", info.date, unit: .day))
                            .foregroundStyle(Color.primary.opacity(0.28))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    }
                }
                .chartForegroundStyleScale(
                    domain: harnesses.map { UIFormat.harnessDisplayName($0) },
                    range: harnesses.map { UIFormat.harnessColor($0) }
                )
                .chartOverlay { proxy in
                    GeometryReader { geo in
                        Rectangle()
                            .fill(.clear)
                            .contentShape(Rectangle())
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let loc):
                                    guard let plotFrame = proxy.plotFrame else { return }
                                    let xInPlot = loc.x - geo[plotFrame].origin.x
                                    if xInPlot >= 0, xInPlot <= geo[plotFrame].width,
                                       let date: Date = proxy.value(atX: xInPlot) {
                                        hoveredHarnessDate = date
                                    } else {
                                        hoveredHarnessDate = nil
                                    }
                                case .ended:
                                    hoveredHarnessDate = nil
                                }
                            }
                    }
                }
                .frame(height: 180)

                // Clickable filter pills
                HStack(spacing: 6) {
                    ForEach(harnesses, id: \.self) { h in
                        Button {
                            state.openListFiltered(harness: h)
                        } label: {
                            HarnessBadge(harness: h)
                        }
                        .buttonStyle(.plain)
                        .help("Filter List to \(UIFormat.harnessDisplayName(h))")
                    }
                    Spacer()
                }
            }
        }
    }

    // MARK: - 2. Tokens by Type (Stacked Area)

    private func tokensByTypeCard(snap: DashboardSnapshot) -> some View {
        chartCard(title: "Tokens by Type", subtitle: "Daily input, output, cache read/write, reasoning") {
            Chart(snap.tokensByType) { pt in
                AreaMark(
                    x: .value("Date", pt.date, unit: .day),
                    y: .value("Tokens", pt.tokens)
                )
                .foregroundStyle(by: .value("Type", pt.kind.rawValue))
            }
            .chartYAxis {
                AxisMarks { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let intVal = value.as(Int.self) {
                            Text(UIFormat.tokens(intVal))
                        }
                    }
                }
            }
            .frame(height: 220)
        }
    }

    // MARK: - 3. Cost by Model + Reported Cost Line

    private func costByModelCard(snap: DashboardSnapshot) -> some View {
        chartCard(
            title: "Daily Cost by Model",
            subtitle: snap.cost.isIncomplete
                ? "API list price + reported cost line · \(UIFormat.tokens(snap.cost.unpricedTokens)) tokens unpriced"
                : "API list price (bars) + reported cost (line)"
        ) {
            if snap.costByModel.isEmpty && snap.reportedCostByDay.isEmpty {
                emptyChartState("No priced usage in range (add models to prices.json)")
            } else {
                Chart {
                    ForEach(snap.costByModel) { pt in
                        BarMark(
                            x: .value("Date", pt.date, unit: .day),
                            y: .value("Cost ($)", pt.costUsd)
                        )
                        .foregroundStyle(by: .value("Model", pt.model))
                    }
                    ForEach(snap.reportedCostByDay) { pt in
                        LineMark(
                            x: .value("Date", pt.date, unit: .day),
                            y: .value("Reported ($)", pt.reportedUsd)
                        )
                        .foregroundStyle(.primary)
                        .lineStyle(StrokeStyle(lineWidth: 2, dash: [4, 3]))
                    }
                }
                .chartYAxis {
                    AxisMarks { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let d = value.as(Double.self) {
                                Text(String(format: "$%.0f", d))
                            }
                        }
                    }
                }
                .frame(height: 220)
            }
        }
    }

    // MARK: - 4. Top 10 Projects (Horizontal Bar, Click-Through)

    private func topProjectsCard(snap: DashboardSnapshot) -> some View {
        chartCard(title: "Top 10 Projects", subtitle: "By tokens & session count · click to filter Sessions") {
            if snap.topProjects.isEmpty {
                emptyChartState("No project data in range")
            } else {
                let maxTokens = max(1, snap.topProjects.first?.totalTokens ?? 1)
                VStack(spacing: 6) {
                    ForEach(snap.topProjects) { proj in
                        Button {
                            if proj.projectRoot != "(No Project)" {
                                state.openListFiltered(project: proj.projectRoot)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Text(proj.displayName)
                                    .font(.caption.weight(.medium))
                                    .frame(width: 120, alignment: .leading)
                                    .lineLimit(1)
                                    .truncationMode(.tail)

                                GeometryReader { geo in
                                    let ratio = CGFloat(proj.totalTokens) / CGFloat(maxTokens)
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(Color.accentColor.opacity(0.75))
                                        .frame(width: max(4, geo.size.width * ratio), height: 14)
                                        .frame(maxHeight: .infinity, alignment: .center)
                                }
                                .frame(height: 18)

                                Text("\(UIFormat.tokens(proj.totalTokens)) · \(proj.sessionCount)s")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 96, alignment: .trailing)
                            }
                        }
                        .buttonStyle(.plain)
                        .help("Click to filter List to \(proj.projectRoot)")
                    }
                }
                .frame(minHeight: 220, alignment: .top)
            }
        }
    }

    // MARK: - 5. Model Share of Tokens (Horizontal Bar, Click-Through)

    private func modelShareCard(snap: DashboardSnapshot) -> some View {
        chartCard(title: "Model Share of Tokens", subtitle: "Click a model to filter Sessions") {
            if snap.modelShares.isEmpty {
                emptyChartState("No model usage in range")
            } else {
                let maxPct = max(1.0, snap.modelShares.first?.sharePercent ?? 1.0)
                VStack(spacing: 6) {
                    ForEach(snap.modelShares.prefix(10)) { m in
                        Button {
                            state.openListFiltered(model: m.model)
                        } label: {
                            HStack(spacing: 8) {
                                Text(m.model)
                                    .font(.caption.monospaced())
                                    .frame(width: 155, alignment: .leading)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                GeometryReader { geo in
                                    let ratio = CGFloat(m.sharePercent / maxPct)
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(Color.indigo.opacity(0.75))
                                        .frame(width: max(4, geo.size.width * ratio), height: 14)
                                        .frame(maxHeight: .infinity, alignment: .center)
                                }
                                .frame(height: 18)

                                Text(String(format: "%.1f%% (%@)", m.sharePercent, UIFormat.tokens(m.totalTokens)))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 105, alignment: .trailing)
                            }
                        }
                        .buttonStyle(.plain)
                        .help("Filter List to model \(m.model)")
                    }
                }
                .frame(minHeight: 220, alignment: .top)
            }
        }
    }

    // MARK: - 6. Top 15 Tools (Calls + Error Rate)

    private func topToolsCard(snap: DashboardSnapshot) -> some View {
        chartCard(title: "Top 15 Tools", subtitle: "Call volume & error rate · click to search tool") {
            if snap.topTools.isEmpty {
                emptyChartState("No tool calls in range")
            } else {
                let maxCalls = max(1, snap.topTools.first?.callCount ?? 1)
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(snap.topTools) { t in
                            Button {
                                state.openSearch(query: t.toolName, mode: .exact)
                            } label: {
                                HStack(spacing: 8) {
                                    Text(t.toolName)
                                        .font(.caption.monospaced())
                                        .frame(width: 130, alignment: .leading)
                                        .lineLimit(1)
                                        .truncationMode(.middle)

                                    GeometryReader { geo in
                                        let ratio = CGFloat(t.callCount) / CGFloat(maxCalls)
                                        RoundedRectangle(cornerRadius: 4)
                                            .fill(t.errorRate > 0.15 ? Color.red.opacity(0.7) : Color.teal.opacity(0.75))
                                            .frame(width: max(4, geo.size.width * ratio), height: 13)
                                            .frame(maxHeight: .infinity, alignment: .center)
                                    }
                                    .frame(height: 16)

                                    Text("\(t.callCount)")
                                        .font(.caption2.monospacedDigit())
                                        .frame(width: 44, alignment: .trailing)

                                    Text(String(format: "%.0f%% err", t.errorRate * 100))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(t.errorCount > 0 ? .red : .secondary)
                                        .frame(width: 54, alignment: .trailing)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: 220)
            }
        }
    }

    // MARK: - 8. Codex Rate Limits

    private func codexRateLimitsCard(snap: DashboardSnapshot) -> some View {
        chartCard(title: "Codex Rate Limits", subtitle: "Latest window usage, reset time & burn history") {
            if snap.latestLimits.isEmpty {
                emptyChartState("No Codex rate limit snapshots recorded")
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        ForEach(snap.latestLimits) { lim in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(lim.window.capitalized)
                                        .font(.caption.weight(.semibold))
                                    if let plan = lim.planType {
                                        Text(plan)
                                            .font(.caption2)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(.quaternary)
                                            .clipShape(Capsule())
                                    }
                                    Spacer()
                                    Text(String(format: "%.0f%%", lim.usedPercent))
                                        .font(.caption.monospacedDigit().weight(.bold))
                                        .foregroundStyle(lim.usedPercent > 80 ? .red : .primary)
                                }
                                ProgressView(value: min(100, max(0, lim.usedPercent)), total: 100)
                                    .tint(lim.usedPercent > 80 ? .red : (lim.usedPercent > 50 ? .orange : .green))
                                if let reset = lim.resetsAt {
                                    Text("Resets \(Date(timeIntervalSince1970: TimeInterval(reset)).formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.03))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }

                    if !snap.limitBurnHistory.isEmpty {
                        Chart(snap.limitBurnHistory) { pt in
                            LineMark(
                                x: .value("Time", pt.date),
                                y: .value("Used %", pt.usedPercent)
                            )
                            .foregroundStyle(by: .value("Window", pt.window.capitalized))
                            .interpolationMethod(.stepEnd)
                        }
                        .chartYScale(domain: 0...100)
                        .frame(height: 120)
                    }
                }
            }
        }
    }

    // MARK: - 9. Ingest Health Table & Embedding Coverage

    private func ingestHealthCard(snap: DashboardSnapshot) -> some View {
        let emb = snap.embeddingHealth
        return chartCard(title: "Ingest Health & Embedding Coverage", subtitle: "Local sources, unknown line types, and vector index status") {
            VStack(alignment: .leading, spacing: 14) {
                // Embedding coverage bar
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("Embeddings")
                                .font(.subheadline.weight(.semibold))
                            Text(emb.serverOnline ? "Server Online" : "Server Offline (FTS5 Fallback)")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background((emb.serverOnline ? Color.green : Color.orange).opacity(0.16))
                                .foregroundStyle(emb.serverOnline ? .green : .orange)
                                .clipShape(Capsule())
                            Text(emb.modelName)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: Double(emb.embeddedEvents), total: Double(max(1, emb.eligibleEvents)))
                            .tint(.accentColor)
                    }
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(emb.embeddedEvents) / \(emb.eligibleEvents) turns")
                            .font(.caption.monospacedDigit().weight(.semibold))
                        Text(String(format: "%.1f%% · %d chunks", emb.coverageRatio * 100, emb.totalChunks))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 170, alignment: .trailing)
                }

                Divider()

                // Sources table
                HStack(alignment: .top, spacing: 24) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Sources by Harness")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(snap.sourceHealth) { src in
                            HStack {
                                Button {
                                    state.openListFiltered(harness: src.harness)
                                } label: {
                                    HarnessBadge(harness: src.harness)
                                }
                                .buttonStyle(.plain)
                                Text("\(src.sourceCount) files")
                                    .font(.caption.monospacedDigit())
                                if src.errorCount > 0 {
                                    Text("\(src.errorCount) errors")
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                }
                                Spacer()
                                if let last = src.lastIngestedAt {
                                    Text(Date(timeIntervalSince1970: TimeInterval(last)), style: .relative)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Unknown Line Types (ingest_issues)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if snap.ingestIssues.isEmpty {
                            Label("0 unknown line types — all sources parsed cleanly", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else {
                            ForEach(snap.ingestIssues, id: \.nativeType) { iss in
                                HStack {
                                    HarnessBadge(harness: iss.harness)
                                    Text("\(iss.kind): \(iss.nativeType)")
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(iss.count)")
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    // MARK: - Card Wrapper

    private func chartCard<Content: View>(
        title: String,
        subtitle: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func emptyChartState(_ message: String) -> some View {
        Text(message)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 160)
    }
}

// MARK: - GitHub-Style Contribution Activity Heatmap Board

private struct GitHubHeatmapCard: View {
    let days: [CalendarDayActivity]
    @State private var hoveredDay: CalendarDayActivity?

    private let tileSize: CGFloat = 13
    private let tileGap: CGFloat = 2
    private let dayNames = ["Mon", "", "Wed", "", "Fri", "", "Sun"]

    private var weeks: [[CalendarDayActivity?]] {
        guard !days.isEmpty else { return [] }
        let cal = Calendar.current
        // ISO weekday: Mon=0 ... Sun=6
        func isoRow(_ date: Date) -> Int {
            let wd = cal.component(.weekday, from: date) // 1=Sun..7=Sat
            return wd == 1 ? 6 : wd - 2
        }

        var cols: [[CalendarDayActivity?]] = []
        var currentCol: [CalendarDayActivity?] = Array(repeating: nil, count: 7)

        for (idx, d) in days.enumerated() {
            let row = isoRow(d.date)
            if idx > 0 && row == 0 {
                cols.append(currentCol)
                currentCol = Array(repeating: nil, count: 7)
            }
            currentCol[row] = d
        }
        cols.append(currentCol)
        return cols
    }

    private var maxSessions: Int {
        max(1, days.map(\.sessions).max() ?? 1)
    }

    private func monthLabel(for colIdx: Int, in cols: [[CalendarDayActivity?]]) -> String? {
        let cal = Calendar.current
        guard let firstDay = cols[colIdx].compactMap({ $0 }).first else { return nil }
        let month = cal.component(.month, from: firstDay.date)
        if colIdx == 0 {
            return firstDay.date.formatted(.dateTime.month(.abbreviated))
        }
        if let prevDay = cols[colIdx - 1].compactMap({ $0 }).first {
            let prevMonth = cal.component(.month, from: prevDay.date)
            if month != prevMonth {
                return firstDay.date.formatted(.dateTime.month(.abbreviated))
            }
        }
        return nil
    }

    private func tileColor(sessions: Int) -> Color {
        if sessions == 0 {
            return Color.primary.opacity(0.05)
        }
        let ratio = Double(sessions) / Double(maxSessions)
        if ratio <= 0.25 { return Color.green.opacity(0.32) }
        if ratio <= 0.50 { return Color.green.opacity(0.55) }
        if ratio <= 0.75 { return Color.green.opacity(0.78) }
        return Color.green
    }

    var body: some View {
        let cols = weeks
        let totalLastYear = days.reduce(0) { $0 + $1.sessions }

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Activity Heatmap")
                        .font(.subheadline.weight(.semibold))
                    Text("\(totalLastYear) sessions across the last 52 weeks")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let h = hoveredDay {
                    HStack(spacing: 8) {
                        Text(h.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year()))
                            .font(.caption.weight(.semibold).monospacedDigit())
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text("\(h.sessions) \(h.sessions == 1 ? "session" : "sessions")")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(h.sessions > 0 ? .green : .secondary)
                        if h.tokens > 0 {
                            Text("· \(UIFormat.tokens(h.tokens)) tok")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(Capsule())
                } else {
                    // Legend
                    HStack(spacing: 4) {
                        Text("Less")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        ForEach([0, 1, 2, 3, 4], id: \.self) { level in
                            let sample = level == 0 ? 0 : max(1, Int(Double(maxSessions) * (Double(level) / 4.0)))
                            RoundedRectangle(cornerRadius: 2)
                                .fill(tileColor(sessions: sample))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 2)
                                        .stroke(Color.primary.opacity(0.18), lineWidth: 0.6)
                                )
                                .frame(width: 10, height: 10)
                        }
                        Text("More")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top, spacing: 6) {
                        // Weekday axis labels
                        VStack(spacing: tileGap) {
                            ForEach(0..<7, id: \.self) { row in
                                Text(dayNames[row])
                                    .font(.system(size: 9))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: tileSize, alignment: .trailing)
                            }
                        }

                        // Tile board
                        HStack(spacing: tileGap) {
                            ForEach(0..<cols.count, id: \.self) { colIdx in
                                VStack(spacing: tileGap) {
                                    ForEach(0..<7, id: \.self) { rowIdx in
                                        if let day = cols[colIdx][rowIdx] {
                                            let isHovered = hoveredDay?.id == day.id
                                            RoundedRectangle(cornerRadius: 2)
                                                .fill(tileColor(sessions: day.sessions))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 2)
                                                        .stroke(
                                                            isHovered ? Color.primary : Color.primary.opacity(0.16),
                                                            lineWidth: isHovered ? 1.2 : 0.65
                                                        )
                                                )
                                                .frame(width: tileSize, height: tileSize)
                                                .onHover { inside in
                                                    if inside {
                                                        hoveredDay = day
                                                    } else if hoveredDay?.id == day.id {
                                                        hoveredDay = nil
                                                    }
                                                }
                                                .help("\(day.date.formatted(.dateTime.month(.abbreviated).day().year())): \(day.sessions) sessions")
                                        } else {
                                            Color.clear
                                                .frame(width: tileSize, height: tileSize)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // Month abbreviations along the bottom
                    HStack(spacing: 6) {
                        Spacer().frame(width: 24)
                        HStack(spacing: tileGap) {
                            ForEach(0..<cols.count, id: \.self) { colIdx in
                                ZStack(alignment: .leading) {
                                    Color.clear.frame(width: tileSize, height: 13)
                                    if let label = monthLabel(for: colIdx, in: cols) {
                                        Text(label)
                                            .font(.system(size: 9, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .fixedSize()
                                    }
                                }
                                .frame(width: tileSize, height: 13, alignment: .leading)
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}
