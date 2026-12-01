import SwiftUI
import AppKit
import AgentVaultCore
import GRDB

enum AppTab: String, CaseIterable, Identifiable {
    case dashboard = "Overview"
    case list = "Sessions"
    case chat = "Transcripts"
    case search = "Search"
    case settings = "Settings"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .dashboard: return "chart.bar.xaxis"
        case .list: return "list.bullet.rectangle"
        case .chat: return "doc.text.magnifyingglass"
        case .search: return "magnifyingglass"
        case .settings: return "gearshape"
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var selectedTab: AppTab = .dashboard
    @Published var sessions: [SessionRecord] = []
    @Published var selectedSessionKey: String?
    @Published var pendingScrollSeq: Int?

    // Global & List Filters
    @Published var harnessFilter: String = "all"
    @Published var projectFilter: String = "all"
    @Published var modelFilter: String = "all"
    @Published var listDateRange: DashboardRange = .all
    @Published var hasErrorsOnly: Bool = false
    @Published var includeSubagents: Bool = true
    @Published var listSortOrder: SessionSortOrder = .updatedDesc

    @Published var availableProjects: [String] = []
    @Published var availableModels: [String] = []

    // Search state
    @Published var searchQuery: String = ""
    @Published var searchMode: SearchMode = .hybrid
    @Published var searchProjectFilter: String = "all"
    @Published var searchKindFilter: String = "all"
    @Published var searchDateRange: DashboardRange = .all
    @Published var searchHits: [SearchHit] = []
    @Published var searchFallbackNote: String?

    @Published var isSyncing = false
    @Published var vaultConfig: VaultConfig

    let db: VaultDatabase
    let prices: PriceCatalog
    var analyticsEngine: AnalyticsEngine
    let sessionDetailStore: SessionDetailStore
    private var syncEngine: SyncEngine
    private var searchEngine: HybridSearchEngine

    init() {
        let database = try! VaultDatabase()
        let priceCatalog = PriceCatalog.load()
        let loadedConfig = VaultConfig.load()
        let embedder = LocalEmbeddingClient(config: loadedConfig.embeddingConfig)
        self.db = database
        self.prices = priceCatalog
        self.vaultConfig = loadedConfig
        self.analyticsEngine = AnalyticsEngine(db: database, prices: priceCatalog, config: loadedConfig)
        self.sessionDetailStore = SessionDetailStore(db: database, prices: priceCatalog)
        self.syncEngine = SyncEngine(db: database, embedder: embedder)
        self.searchEngine = HybridSearchEngine(db: database, embedder: embedder)

        // Optional launch arg: --tab overview|sessions|transcripts|search|settings
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--tab"), idx + 1 < args.count {
            switch args[idx + 1].lowercased() {
            case "overview", "dashboard": selectedTab = .dashboard
            case "sessions", "list": selectedTab = .list
            case "transcripts", "chat": selectedTab = .chat
            case "search": selectedTab = .search
            case "settings": selectedTab = .settings
            default: break
            }
        }

        loadFilterFacets()
        loadSessions()

        Task {
            await syncNow()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                if !isSyncing {
                    await syncNow()
                }
            }
        }
    }

    var hasActiveListFilters: Bool {
        harnessFilter != "all"
            || projectFilter != "all"
            || modelFilter != "all"
            || listDateRange != .all
            || hasErrorsOnly
            || !includeSubagents
    }

    func resetListFilters() {
        harnessFilter = "all"
        projectFilter = "all"
        modelFilter = "all"
        listDateRange = .all
        hasErrorsOnly = false
        includeSubagents = true
        loadSessions()
    }

    func loadFilterFacets() {
        let facets: ([String], [String]) = (try? db.dbPool.read { db in
            let projects = try String.fetchAll(db, sql: """
                SELECT DISTINCT project_root FROM sessions
                WHERE project_root IS NOT NULL AND project_root != ''
                ORDER BY project_root ASC
                """)
            let models = try String.fetchAll(db, sql: """
                SELECT DISTINCT model FROM sessions
                WHERE model IS NOT NULL AND model != ''
                ORDER BY model ASC
                """)
            return (projects, models)
        }) ?? ([], [])
        availableProjects = facets.0
        availableModels = facets.1
    }

    func loadSessions() {
        let hFilter = harnessFilter
        let pFilter = projectFilter
        let mFilter = modelFilter
        let since = listDateRange.sinceTimestamp()
        let errorsOnly = hasErrorsOnly
        let showSubs = includeSubagents
        let sortOrder = listSortOrder
        let catalog = prices

        let fetched: [SessionRecord] = (try? db.dbPool.read { db -> [SessionRecord] in
            var req = SessionRecord.all()
            if hFilter != "all" {
                req = req.filter(Column("harness") == hFilter)
            }
            if pFilter != "all" {
                req = req.filter(Column("project_root") == pFilter)
            }
            if mFilter != "all" {
                req = req.filter(Column("model") == mFilter)
            }
            if let since {
                req = req.filter(Column("started_at") >= since)
            }
            if errorsOnly {
                req = req.filter(Column("tool_error_count") > 0)
            }
            if !showSubs {
                req = req.filter(Column("parent_key") == nil)
            }

            switch sortOrder {
            case .updatedDesc:
                req = req.order(sql: "COALESCE(ended_at, started_at) DESC")
            case .tokensDesc:
                req = req.order(sql: "(input_tokens + output_tokens + cache_read_tokens + cache_write_tokens + reasoning_tokens) DESC")
            case .costDesc:
                req = req.order(sql: "COALESCE(ended_at, started_at) DESC")
            }

            var list = try req.limit(500).fetchAll(db)
            if sortOrder == .costDesc {
                list.sort { a, b in
                    let ca = catalog.calculate(model: a.model, input: a.inputTokens, output: a.outputTokens, cacheRead: a.cacheReadTokens, cacheWrite: a.cacheWriteTokens, reasoning: a.reasoningTokens).usd ?? (a.costReportedUsd ?? -1)
                    let cb = catalog.calculate(model: b.model, input: b.inputTokens, output: b.outputTokens, cacheRead: b.cacheReadTokens, cacheWrite: b.cacheWriteTokens, reasoning: b.reasoningTokens).usd ?? (b.costReportedUsd ?? -1)
                    return ca > cb
                }
            }
            return list
        }) ?? []

        self.sessions = fetched
        if selectedSessionKey == nil, let first = fetched.first {
            selectedSessionKey = first.key
        }
    }

    func estimatedSessionCost(_ session: SessionRecord) -> CostBreakdown {
        let calc = prices.calculate(
            model: session.model,
            input: session.inputTokens,
            output: session.outputTokens,
            cacheRead: session.cacheReadTokens,
            cacheWrite: session.cacheWriteTokens,
            reasoning: session.reasoningTokens
        )
        if let usd = calc.usd {
            return CostBreakdown(pricedUsd: usd)
        }
        return CostBreakdown(pricedUsd: 0, unpricedTokens: calc.totalTokens, unpricedModels: [session.model ?? "unknown"])
    }

    func openChat(sessionKey: String, scrollToSeq: Int? = nil) {
        pendingScrollSeq = scrollToSeq
        selectedSessionKey = sessionKey
        selectedTab = .chat
    }

    func openListFiltered(harness: String? = nil, project: String? = nil, model: String? = nil) {
        if let harness { harnessFilter = harness }
        if let project { projectFilter = project }
        if let model { modelFilter = model }
        loadSessions()
        selectedTab = .list
    }

    func openSearch(query: String, mode: SearchMode = .exact) {
        searchQuery = query
        searchMode = mode
        selectedTab = .search
        Task { await runSearch() }
    }

    func updateVaultConfig(_ newConfig: VaultConfig) throws {
        try newConfig.save()
        self.vaultConfig = newConfig
        let embedder = LocalEmbeddingClient(config: newConfig.embeddingConfig)
        self.syncEngine = SyncEngine(db: db, embedder: embedder)
        self.searchEngine = HybridSearchEngine(db: db, embedder: embedder)
        self.analyticsEngine = AnalyticsEngine(db: db, prices: prices, config: newConfig)
    }

    func syncNow() async {
        isSyncing = true
        let engine = self.syncEngine
        _ = try? await Task.detached(priority: .userInitiated) {
            try await engine.sync(rebuild: false, embed: true)
        }.value
        loadFilterFacets()
        loadSessions()
        isSyncing = false
    }

    func runSearch() async {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            searchHits = []
            searchFallbackNote = nil
            return
        }
        let h = harnessFilter == "all" ? nil : harnessFilter
        let p = searchProjectFilter == "all" ? nil : searchProjectFilter
        let k = searchKindFilter == "all" ? nil : searchKindFilter
        let since = searchDateRange.sinceTimestamp()

        let filter = SearchFilter(harness: h, project: p, since: since, kind: k, limit: 40)
        if let res = try? await searchEngine.search(query: q, mode: searchMode, filter: filter) {
            searchHits = res.hits
            searchFallbackNote = res.fallbackReason
        }
    }
}

@main
struct AgentVaultApp: App {
    @StateObject private var state = AppState()

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        let iconPath = Bundle.main.path(forResource: "AppIcon", ofType: "png")
            ?? (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent("Resources/AppIcon.png")
        if let img = NSImage(contentsOfFile: iconPath) {
            NSApplication.shared.applicationIconImage = img
        }
    }

    var body: some Scene {
        WindowGroup("AgentVault") {
            VStack(spacing: 0) {
                // Top navigation bar
                HStack(spacing: 12) {
                    Picker("View", selection: $state.selectedTab) {
                        ForEach(AppTab.allCases) { tab in
                            Label(tab.rawValue, systemImage: tab.systemImage).tag(tab)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 520)

                    Spacer()

                    Picker("Harness", selection: $state.harnessFilter) {
                        Text("All Harnesses").tag("all")
                        ForEach(HarnessKind.allCases, id: \.rawValue) { h in
                            Text(h.displayName).tag(h.rawValue)
                        }
                    }
                    .frame(width: 145)
                    .onChange(of: state.harnessFilter) { _, _ in
                        state.loadSessions()
                        Task { await state.runSearch() }
                    }

                    Button {
                        Task { await state.syncNow() }
                    } label: {
                        Label(state.isSyncing ? "Syncing..." : "Sync", systemImage: "arrow.clockwise")
                    }
                    .disabled(state.isSyncing)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.bar)

                Divider()

                switch state.selectedTab {
                case .dashboard:
                    DashboardView(state: state)
                case .list:
                    SessionListView(state: state)
                case .chat:
                    ChatView(state: state)
                case .search:
                    SearchView(state: state)
                case .settings:
                    SettingsView(state: state)
                }
            }
            .frame(minWidth: 1100, minHeight: 720)
        }
        .defaultSize(width: 1320, height: 860)
    }
}
