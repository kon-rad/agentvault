import AgentVaultTerminalUI
import SwiftUI
import AppKit
import AgentVaultCore
import AgentVaultTimeline
import GRDB

enum AppTab: String, CaseIterable, Identifiable {
    case dashboard = "Overview"
    case timeline = "Timeline"
    case code = "Code"
    case embeddingSpace = "Embedding Space"
    case list = "Sessions"
    case chat = "Transcripts"
    case search = "Search"
    case terminals = "Terminals"
    case settings = "Settings"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .dashboard: return "chart.bar.xaxis"
        case .timeline: return "cube.transparent"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .embeddingSpace: return "circle.grid.3x3"
        case .list: return "list.bullet.rectangle"
        case .chat: return "doc.text.magnifyingglass"
        case .search: return "magnifyingglass"
        case .terminals: return "terminal"
        case .settings: return "gearshape"
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var selectedTab: AppTab = .dashboard
    @Published var sessions: [SessionRecord] = []
    @Published var selectedSessionKey: String?
    @Published private(set) var syncRevision = 0
    @Published var revealedSessionKey: String?
    @Published var pendingScrollSeq: Int?

    // Global & List Filters
    @Published var dashboardRange: DashboardRange = .d30
    @Published var harnessFilter: String = "all"
    @Published var machineFilter: String = "all"
    @Published var projectFilter: String = "all"
    @Published var modelFilter: String = "all"
    @Published var listDateRange: DashboardRange = .all
    @Published var hasErrorsOnly: Bool = false
    @Published var includeSubagents: Bool = true
    @Published var listSortOrder: SessionSortOrder = .updatedDesc

    @Published var availableHarnesses: [String] = []
    @Published var availableMachines: [String] = []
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
    @Published var syncServerRunning = false
    @Published var syncServerPort: UInt16 = VaultSyncConstants.defaultPort
    @Published var syncPairingCode: String = ""
    @Published var syncServerError: String?

    let db: VaultDatabase
    let prices: PriceCatalog
    var analyticsEngine: AnalyticsEngine
    let sessionDetailStore: SessionDetailStore
    let timelineBus = TimelineCommandBus()
    lazy var codeWorkspace = RepositoryWorkspace(directory: URL(fileURLWithPath: db.path).deletingLastPathComponent().appendingPathComponent("Repositories"))
    lazy var voiceController: VoiceController = VoiceController(appState: self)
    let allowsSync: Bool
    private var externalDataVersion: Int?
    private var syncEngine: SyncEngine
    private var searchEngine: HybridSearchEngine
    let syncServer: VaultSyncServer

    /// A scratch archive can be opened for offline review without polling the installed sources.
    static func launch(arguments: [String] = CommandLine.arguments) -> AppState {
        if let flag = arguments.firstIndex(of: "--archive-preview") {
            guard arguments.indices.contains(flag + 1),
                  FileManager.default.fileExists(atPath: arguments[flag + 1]) else {
                fatalError("--archive-preview requires an existing archive copy")
            }
            return AppState(database: try! VaultDatabase(path: arguments[flag + 1]), automaticallySync: false)
        }
        return AppState(database: try! VaultDatabase())
    }

    init(database: VaultDatabase, automaticallySync: Bool = true) {
        self.allowsSync = automaticallySync
        let priceCatalog = PriceCatalog.load()
        let loadedConfig = VaultConfig.load()
        let embedder = LocalEmbeddingClient(config: loadedConfig.embeddingConfig)
        self.db = database
        self.prices = priceCatalog
        self.vaultConfig = loadedConfig
        self.analyticsEngine = AnalyticsEngine(db: database, prices: priceCatalog, config: loadedConfig)
        self.sessionDetailStore = SessionDetailStore(db: database, prices: priceCatalog)
        self.syncEngine = SyncEngine(
            db: database,
            externalSources: loadedConfig.externalSources,
            embedder: LocalEmbeddingClient.forIndexing(config: loadedConfig.embeddingConfig)
        )
        self.searchEngine = HybridSearchEngine(db: database, embedder: embedder)
        self.syncServer = VaultSyncServer(db: database, embedder: embedder)
        self.syncPairingCode = self.syncServer.pairingPayload.shortCode

        // Optional launch arg: --tab overview|timeline|sessions|transcripts|search|settings
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--tab"), idx + 1 < args.count {
            switch args[idx + 1].lowercased() {
            case "overview", "dashboard": selectedTab = .dashboard
            case "timeline", "3d": selectedTab = .timeline
            case "code": selectedTab = .code
            case "embedding-space": selectedTab = .embeddingSpace
            case "sessions", "list": selectedTab = .list
            case "transcripts", "chat": selectedTab = .chat
            case "search": selectedTab = .search
            case "terminals": selectedTab = .terminals
            case "settings": selectedTab = .settings
            default: break
            }
        }

        loadFilterFacets()
        loadSessions()

        guard automaticallySync else { return }
        startCompanionSyncServer()
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stopCompanionSyncServer()
            }
        }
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
            || machineFilter != "all"
            || projectFilter != "all"
            || modelFilter != "all"
            || listDateRange != .all
            || hasErrorsOnly
            || !includeSubagents
    }

    func resetListFilters() {
        harnessFilter = "all"
        machineFilter = "all"
        projectFilter = "all"
        modelFilter = "all"
        listDateRange = .all
        hasErrorsOnly = false
        includeSubagents = true
        loadSessions()
    }

    func machineDisplayName(for machineId: String) -> String {
        vaultConfig.machineDisplayName(for: machineId)
    }

    func startCompanionSyncServer() {
        do {
            try syncServer.start()
            syncServerRunning = syncServer.isRunning
            syncServerPort = syncServer.actualPort
            syncPairingCode = syncServer.pairingPayload.shortCode
            syncServerError = nil
        } catch {
            syncServerRunning = false
            syncServerError = error.localizedDescription
        }
    }

    func stopCompanionSyncServer() {
        syncServer.stop()
        syncServerRunning = false
    }

    func regeneratePairingCode() {
        let updated = syncServer.regeneratePairing()
        syncPairingCode = updated.shortCode
    }

    func loadFilterFacets() {
        let facets: ([String], [String], [String], [String]) = (try? db.dbPool.read { db in
            let harnesses = try String.fetchAll(db, sql: """
                SELECT DISTINCT harness FROM sessions
                WHERE harness IS NOT NULL AND harness != ''
                ORDER BY harness ASC
                """)
            let machines = try String.fetchAll(db, sql: """
                SELECT DISTINCT machine FROM sessions
                WHERE machine IS NOT NULL AND machine != ''
                ORDER BY machine ASC
                """)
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
            return (harnesses, machines, projects, models)
        }) ?? ([], [], [], [])
        let builtIn = HarnessKind.allCases.map(\.rawValue)
        let extraHarnesses = facets.0.filter { !builtIn.contains($0) }
        availableHarnesses = builtIn + extraHarnesses
        availableMachines = facets.1
        availableProjects = facets.2
        availableModels = facets.3
    }

    func loadSessions() {
        let hFilter = harnessFilter
        let macFilter = machineFilter
        let pFilter = projectFilter
        let mFilter = modelFilter
        let since = listDateRange.sinceTimestamp()
        let errorsOnly = hasErrorsOnly
        let showSubs = includeSubagents
        let sortOrder = listSortOrder
        let catalog = prices
        let revealedKey = selectedTab == .chat ? selectedSessionKey : revealedSessionKey

        let fetched: [SessionRecord] = (try? db.dbPool.read { db -> [SessionRecord] in
            var req = SessionRecord.all()
            if hFilter != "all" {
                req = req.filter(Column("harness") == hFilter)
            }
            if macFilter != "all" {
                req = req.filter(Column("machine") == macFilter)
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
            // A map route may target a session outside the current filters or 500-row list.
            if let key = revealedKey, !list.contains(where: { $0.key == key }),
               let session = try SessionRecord.fetchOne(db, key: key) {
                list.insert(session, at: 0)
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

    func openSession(sessionKey: String) {
        revealedSessionKey = sessionKey
        selectedSessionKey = sessionKey
        loadSessions()
        selectedTab = .list
    }

    func closeSessionDetail() {
        revealedSessionKey = nil
        loadSessions()
    }

    func openChat(sessionKey: String, scrollToSeq: Int? = nil) {
        pendingScrollSeq = scrollToSeq
        selectedSessionKey = sessionKey
        selectedTab = .chat
        if !sessions.contains(where: { $0.key == sessionKey }) { loadSessions() }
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
        self.syncEngine = SyncEngine(
            db: db,
            externalSources: newConfig.externalSources,
            embedder: LocalEmbeddingClient.forIndexing(config: newConfig.embeddingConfig)
        )
        self.searchEngine = HybridSearchEngine(db: db, embedder: embedder)
        self.analyticsEngine = AnalyticsEngine(db: db, prices: prices, config: newConfig)
    }

    func syncNow(forceExternal: Bool = false) async {
        guard allowsSync, !isSyncing else { return }
        isSyncing = true
        let engine = self.syncEngine
        let summary = try? await Task.detached(priority: .userInitiated) {
            try await engine.sync(rebuild: false, embed: true, forceExternal: forceExternal)
        }.value
        // SQLite's data_version on the same writer connection detects imports from the CLI.
        // Own writes only require new coordinates when sync actually changed archive content.
        let version = try? await db.dbPool.writeWithoutTransaction { db in
            try Int.fetchOne(db, sql: "PRAGMA data_version")
        }
        if let summary {
            if summary.sessionsUpserted > 0 || summary.eventsInserted > 0 || summary.chunksEmbedded > 0
                || version != externalDataVersion {
                syncRevision &+= 1
            }
        } else {
            // A later source may fail after previous source transactions committed.
            syncRevision &+= 1
        }
        externalDataVersion = version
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
    @StateObject private var state = AppState.launch()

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
        WindowGroup("AgentVault", id: "main") {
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
                    .frame(minWidth: 685, idealWidth: 750, maxWidth: 780)

                    Spacer()

                    if ![.embeddingSpace, .timeline, .code, .terminals].contains(state.selectedTab) {
                        Picker("Harness", selection: $state.harnessFilter) {
                            Text("All Harnesses").tag("all")
                            ForEach(state.availableHarnesses, id: \.self) { h in
                                Text(UIFormat.harnessDisplayName(h)).tag(h)
                            }
                        }
                        .frame(width: 145)
                        .onChange(of: state.harnessFilter) { _, _ in
                            state.loadSessions()
                            Task { await state.runSearch() }
                        }
                    }

                    VoiceControlButton(controller: state.voiceController)

                    Button {
                        Task { await state.syncNow(forceExternal: true) }
                    } label: {
                        Label(state.isSyncing ? "Syncing..." : "Sync", systemImage: "arrow.clockwise")
                    }
                    .disabled(state.isSyncing || !state.allowsSync)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.bar)

                Divider()

                ZStack(alignment: .top) {
                    switch state.selectedTab {
                    case .dashboard:
                        DashboardView(state: state)
                    case .timeline:
                        TimelinePageView(
                            db: state.db,
                            harnessFilter: state.harnessFilter,
                            commandBus: state.timelineBus,
                            onOpenTranscript: state.openChat
                        )
                    case .code:
                        RepositoryCodeView(workspace: state.codeWorkspace)
                    case .embeddingSpace:
                        EmbeddingSpacePageView(db: state.db, syncRevision: state.syncRevision,
                                               onOpenSession: state.openSession, onOpenTranscript: { state.openChat(sessionKey: $0, scrollToSeq: $1) })
                    case .list:
                        SessionListView(state: state)
                    case .chat:
                        ChatView(state: state)
                    case .search:
                        SearchView(state: state)
                    case .terminals:
                        TerminalPickerView()
                    case .settings:
                        SettingsView(state: state)
                    }

                }
                .overlayPreferenceValue(VisualizationBoundsPreference.self) { anchor in
                    GeometryReader { geometry in
                        let bounds = anchor.map { geometry[$0] } ?? geometry.frame(in: .local)
                        VoiceFeedbackOverlay(
                            controller: state.voiceController,
                            onOpenSettings: { state.selectedTab = .settings }
                        )
                        .frame(maxWidth: min(620, max(0, bounds.width - 32)))
                        .padding(.top, 16)
                        .frame(width: bounds.width, height: bounds.height, alignment: .top)
                        .clipped()
                        .offset(x: bounds.minX, y: bounds.minY)
                    }
                }
            }
            .frame(minWidth: 1100, minHeight: 720)
        }
        .defaultSize(width: 1320, height: 860)

        WindowGroup("Terminal", id: "live-terminal", for: TerminalWindowKey.self) { $key in
            if let key { LiveTerminalWindow(key: key).id(key) }
        }
        .defaultSize(width: 900, height: 600)

        MenuBarExtra("AgentVault", systemImage: "cube.transparent") {
            AgentVaultMenuBarContent(state: state)
        }
    }
}

private struct AgentVaultMenuBarContent: View {
    @ObservedObject var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open AgentVault") {
            bringMainWindowToFront()
        }

        Button(state.voiceController.isVoiceEnabled ? "Turn Voice Off" : "Turn Voice On") {
            bringMainWindowToFront()
            state.voiceController.toggleRecording()
        }

        Divider()

        ForEach(AppTab.allCases) { tab in
            Button(tab.rawValue) {
                state.selectedTab = tab
                bringMainWindowToFront()
            }
        }

        Divider()

        Button(state.isSyncing ? "Syncing..." : "Sync Now") {
            Task { await state.syncNow(forceExternal: true) }
        }
        .disabled(state.isSyncing || !state.allowsSync)

        Divider()

        Button("Quit AgentVault") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    private func bringMainWindowToFront() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        if let win = NSApplication.shared.windows.first(where: { $0.canBecomeMain }) {
            win.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "main")
        }
    }
}
