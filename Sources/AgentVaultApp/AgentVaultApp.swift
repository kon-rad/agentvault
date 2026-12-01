import SwiftUI
import AppKit
import AgentVaultCore
import GRDB

enum AppTab: String, CaseIterable, Identifiable {
    case list = "List"
    case search = "Search"
    var id: String { rawValue }
}

@MainActor
final class AppState: ObservableObject {
    @Published var selectedTab: AppTab = .list
    @Published var sessions: [SessionRecord] = []
    @Published var selectedSession: SessionRecord?
    @Published var searchQuery: String = ""
    @Published var searchMode: SearchMode = .hybrid
    @Published var searchHits: [SearchHit] = []
    @Published var searchFallbackNote: String?
    @Published var harnessFilter: String = "all"
    @Published var isSyncing = false

    let db: VaultDatabase
    private let syncEngine: SyncEngine
    private let searchEngine: HybridSearchEngine

    init() {
        let database = try! VaultDatabase()
        self.db = database
        self.syncEngine = SyncEngine(db: database)
        self.searchEngine = HybridSearchEngine(db: database)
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

    func loadSessions() {
        let filter = harnessFilter
        let fetched: [SessionRecord] = (try? db.dbPool.read { db -> [SessionRecord] in
            var req = SessionRecord.order(Column("started_at").desc)
            if filter != "all" {
                req = req.filter(Column("harness") == filter)
            }
            return try req.limit(300).fetchAll(db)
        }) ?? []
        self.sessions = fetched
    }

    func syncNow() async {
        isSyncing = true
        let engine = self.syncEngine
        _ = try? await Task.detached(priority: .userInitiated) {
            try await engine.sync(rebuild: false, embed: true)
        }.value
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
        if let res = try? await searchEngine.search(query: q, mode: searchMode, filter: SearchFilter(harness: h, limit: 30)) {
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
        WindowGroup {
            VStack(spacing: 0) {
                HStack {
                    Picker("View", selection: $state.selectedTab) {
                        ForEach(AppTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)

                    Spacer()

                    Picker("Harness", selection: $state.harnessFilter) {
                        Text("All Harnesses").tag("all")
                        ForEach(HarnessKind.allCases, id: \.rawValue) { h in
                            Text(h.displayName).tag(h.rawValue)
                        }
                    }
                    .frame(width: 150)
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
                .padding(12)
                .background(.bar)

                Divider()

                switch state.selectedTab {
                case .list:
                    SessionListView(state: state)
                case .search:
                    SearchView(state: state)
                }
            }
            .frame(minWidth: 900, minHeight: 600)
        }
    }
}

struct SessionListView: View {
    @ObservedObject var state: AppState

    var body: some View {
        List(state.sessions) { session in
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(session.displayTitle)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer()
                    Text(session.harness)
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary)
                        .clipShape(Capsule())
                }
                HStack(spacing: 12) {
                    if let proj = session.projectRoot {
                        Text(URL(fileURLWithPath: proj).lastPathComponent)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("\(session.totalTokens) tokens")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(Date(timeIntervalSince1970: TimeInterval(session.startedAt)), style: .relative)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 4)
        }
    }
}

struct SearchView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search sessions (hybrid semantic + exact)...", text: $state.searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        Task { await state.runSearch() }
                    }

                Picker("Mode", selection: $state.searchMode) {
                    Text("Hybrid").tag(SearchMode.hybrid)
                    Text("Exact").tag(SearchMode.exact)
                    Text("Semantic").tag(SearchMode.semantic)
                }
                .pickerStyle(.segmented)
                .frame(width: 220)
                .onChange(of: state.searchMode) { _, _ in
                    Task { await state.runSearch() }
                }

                Button("Search") {
                    Task { await state.runSearch() }
                }
            }
            .padding(12)

            if let note = state.searchFallbackNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.bottom, 6)
            }

            Divider()

            List(state.searchHits) { hit in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(hit.sessionTitle)
                            .font(.headline)
                            .lineLimit(1)
                        Spacer()
                        Text("\(hit.matchSource) · \(String(format: "%.3f", hit.score))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(hit.harness)
                            .font(.caption)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary)
                            .clipShape(Capsule())
                    }
                    Text(hit.snippet)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                .padding(.vertical, 4)
            }
        }
    }
}
