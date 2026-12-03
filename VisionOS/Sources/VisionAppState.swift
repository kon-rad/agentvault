import SwiftUI
import Foundation
import AgentVaultCore
import AgentVaultTimeline
import GRDB

public enum VisionTab: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case timeline = "Timeline"
    case embeddingSpace = "Embedding Space"
    case sessions = "Sessions"
    case transcripts = "Transcripts"
    case search = "Search"
    case settings = "Settings"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .overview: return "chart.bar.xaxis"
        case .timeline: return "cube.transparent"
        case .embeddingSpace: return "circle.grid.3x3"
        case .sessions: return "list.bullet.rectangle"
        case .transcripts: return "doc.text.magnifyingglass"
        case .search: return "magnifyingglass"
        case .settings: return "gearshape"
        }
    }
}

public enum SpatialSceneMode: String, CaseIterable, Identifiable, Sendable {
    case timeline = "3D Timeline"
    case embeddingSpace = "Embedding Space"

    public var id: String { rawValue }
}

public enum VisionImmersionChoice: String, CaseIterable, Identifiable, Sendable {
    case mixed = "Mixed Passthrough"
    case progressive = "Progressive (Digital Crown)"

    public var id: String { rawValue }
}

@MainActor
public final class VisionAppState: ObservableObject {
    // Navigation & 2D Tabs
    @Published public var selectedTab: VisionTab = .overview
    @Published public var dashboardRange: DashboardRange = .d30
    @Published public var dashboardSnapshot: DashboardSnapshot?
    @Published public var sessions: [SessionRecord] = []
    @Published public var selectedSessionKey: String?
    @Published public var selectedSessionEvents: [EventRecord] = []
    @Published public var isLoadingTranscript = false
    @Published public var harnessFilter: String = "all"
    @Published public var availableHarnesses: [String] = []
    @Published public var syncRevision: Int = 0

    // Search
    @Published public var searchQuery: String = ""
    @Published public var searchMode: SearchMode = .hybrid
    @Published public var searchHits: [SearchHit] = []
    @Published public var searchNote: String?
    @Published public var isSearching = false

    // Companion Sync (m1max)
    @Published public var endpoint: VaultRemoteEndpoint?
    @Published public var discoveredHosts: [DiscoveredVaultHost] = []
    @Published public var isSyncing = false
    @Published public var isOnline = false
    @Published public var syncStatusText: String = "Not paired with Mac"
    @Published public var lastSyncDate: Date?
    @Published public var lastSyncError: String?
    @Published public var serverHostName: String?

    // Spatial / Immersive Space
    @Published public var isImmersiveOpen = false
    @Published public var activeSpatialScene: SpatialSceneMode = .timeline
    @Published public var immersionChoice: VisionImmersionChoice = .progressive
    @Published public var spatialScale: Float = 1.0
    @Published public var spatialOffset: SIMD3<Float> = SIMD3<Float>(0, 1.35, -1.9)
    @Published public var spatialYaw: Float = 0.0
    @Published public var spatialPitch: Float = 0.0
    @Published public var selectedSpatialSession: SessionRecord?
    @Published public var selectedSpatialPassage: EmbeddingSpaceDetail?
    @Published public var selectedSpatialNeighbors: [EmbeddingSpaceNeighbor] = []
    @Published public var pendingImmersiveTransition: Bool? = nil

    // Core stores
    public private(set) var db: VaultDatabase
    public let prices: PriceCatalog
    public var vaultConfig: VaultConfig
    public private(set) var analyticsEngine: AnalyticsEngine
    public private(set) var sessionDetailStore: SessionDetailStore
    public let timelineBus = TimelineCommandBus()
    public lazy var voiceController: VisionVoiceController = VisionVoiceController(appState: self)

    private var remoteClient: VaultRemoteClient?
    private var bonjourBrowser: VaultBonjourBrowser?
    private var lastDeltaTs: Int64 = 0
    private var lastGraphRevision: Int64 = -1
    private var pollTask: Task<Void, Never>?

    public static func replicaDatabaseURL() -> URL {
        VaultDatabase.defaultDirectoryURL().appendingPathComponent("replica.sqlite")
    }

    public init() {
        let replicaURL = Self.replicaDatabaseURL()
        let database = try! VaultDatabase(path: replicaURL.path)
        let priceCatalog = PriceCatalog.load()
        var cfg = VaultConfig.load()
        let savedEndpoint = VaultRemoteEndpointStore.load()
        if let host = savedEndpoint?.host {
            Self.useCompanionForLocalVoiceEndpoint(config: &cfg, host: host)
        }

        self.db = database
        self.prices = priceCatalog
        self.vaultConfig = cfg
        self.analyticsEngine = AnalyticsEngine(db: database, prices: priceCatalog, config: cfg)
        self.sessionDetailStore = SessionDetailStore(db: database, prices: priceCatalog)

        if let saved = savedEndpoint {
            self.endpoint = saved
            self.remoteClient = VaultRemoteClient(endpoint: saved)
            self.syncStatusText = "Paired with \(saved.host)"
        }

        reloadLocalState()
        startBonjourDiscovery()
        startPollingLoop()
    }

    deinit {
        bonjourBrowser?.stop()
        pollTask?.cancel()
    }

    public func startBonjourDiscovery() {
        let browser = VaultBonjourBrowser { [weak self] hosts in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.discoveredHosts = hosts
                // Automatically update LAN host if we're paired and Bonjour found the Mac
                if let first = hosts.first, var ep = self.endpoint, ep.host != first.host {
                    ep.host = first.host
                    ep.port = first.port
                    self.endpoint = ep
                    self.remoteClient = VaultRemoteClient(endpoint: ep)
                    VaultRemoteEndpointStore.save(ep)
                }
            }
        }
        self.bonjourBrowser = browser
        browser.start()
    }

    private func startPollingLoop() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            if self.remoteClient != nil {
                await self.syncWithMac(fullReset: self.sessions.isEmpty)
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                if self.remoteClient != nil && !self.isSyncing {
                    await self.syncWithMac(fullReset: false)
                }
            }
        }
    }

    public func pairWithMac(host: String, tailscaleHost: String?, port: UInt16, code: String) async {
        isSyncing = true
        lastSyncError = nil
        syncStatusText = "Pairing with \(host)..."
        do {
            let payload = try await VaultRemoteClient.pair(host: host, port: port, code: code)
            let ep = VaultRemoteEndpoint(
                host: host,
                tailscaleHost: tailscaleHost ?? payload.tailscaleHost ?? VaultSyncConstants.defaultTailscaleHost,
                port: payload.port,
                token: payload.token
            )
            VaultRemoteEndpointStore.save(ep)
            self.endpoint = ep
            self.remoteClient = VaultRemoteClient(endpoint: ep)
            Self.useCompanionForLocalVoiceEndpoint(config: &vaultConfig, host: ep.host)
            self.serverHostName = payload.host
            self.isOnline = true
            self.syncStatusText = "Paired — downloading thin replica..."
            await syncWithMac(fullReset: true)
        } catch {
            self.lastSyncError = error.localizedDescription
            self.syncStatusText = "Pairing failed"
            self.isSyncing = false
        }
    }

    public func unpair() {
        VaultRemoteEndpointStore.clear()
        endpoint = nil
        remoteClient = nil
        isOnline = false
        syncStatusText = "Not paired with Mac"
        lastSyncError = nil
    }

    private static func useCompanionForLocalVoiceEndpoint(config: inout VaultConfig, host: String) {
        guard config.voice.llmEndpoint.host == "127.0.0.1" || config.voice.llmEndpoint.host == "localhost" else { return }
        var components = URLComponents(url: config.voice.llmEndpoint, resolvingAgainstBaseURL: false)
        components?.host = host
        if let endpoint = components?.url {
            config.voice.llmEndpoint = endpoint
        }
    }

    public func syncWithMac(fullReset: Bool = false) async {
        guard let client = remoteClient else { return }
        isSyncing = true
        lastSyncError = nil
        defer { isSyncing = false }

        do {
            let health = try await client.health()
            self.isOnline = true
            self.serverHostName = health.hostName

            if fullReset || sessions.isEmpty || lastDeltaTs == 0 {
                syncStatusText = "Downloading 30-day thin replica..."
                let replicaURL = Self.replicaDatabaseURL()
                let bytes = try await client.downloadThinSnapshot(
                    windowDays: VaultSyncConstants.defaultWindowDays,
                    into: replicaURL
                )
                let freshDB = try VaultDatabase(path: replicaURL.path)
                self.db = freshDB
                self.analyticsEngine = AnalyticsEngine(db: freshDB, prices: prices, config: vaultConfig)
                self.sessionDetailStore = SessionDetailStore(db: freshDB, prices: prices)
                self.lastDeltaTs = Int64(Date().timeIntervalSince1970) - 60
                self.lastGraphRevision = health.embeddingGraphRevision
                let mb = Double(bytes) / 1_048_576.0
                self.syncStatusText = String(format: "Synced %.1f MB from %@", mb, health.hostName)
            } else {
                let delta = try await client.pullDelta(
                    sinceTs: lastDeltaTs,
                    graphRevision: lastGraphRevision,
                    into: db
                )
                self.lastDeltaTs = delta.serverTs
                self.lastGraphRevision = delta.embeddingGraphRevision
                if delta.sessionsMerged > 0 || delta.eventsMerged > 0 || delta.embeddingGraphUpdated {
                    self.syncStatusText = "Updated +\(delta.sessionsMerged) sessions, +\(delta.eventsMerged) events"
                } else {
                    self.syncStatusText = "Up to date (\(health.hostName))"
                }
            }
            self.lastSyncDate = Date()
            self.syncRevision += 1
            reloadLocalState()
        } catch {
            self.isOnline = false
            self.lastSyncError = error.localizedDescription
            self.syncStatusText = "Mac Offline (Cached)"
        }
    }

    public func reloadLocalState() {
        let currentHarness = harnessFilter
        let fetched: ([SessionRecord], [String]) = (try? db.dbPool.read { sql in
            let harnesses = try String.fetchAll(sql, sql: """
                SELECT DISTINCT harness FROM sessions
                WHERE harness IS NOT NULL AND harness != ''
                ORDER BY harness ASC
                """)
            var query = "SELECT * FROM sessions"
            var args: [DatabaseValueConvertible] = []
            if currentHarness != "all" {
                query += " WHERE harness = ?"
                args.append(currentHarness)
            }
            query += " ORDER BY COALESCE(ended_at, started_at) DESC LIMIT 400"
            let rows = try SessionRecord.fetchAll(sql, sql: query, arguments: StatementArguments(args))
            return (rows, harnesses)
        }) ?? ([], [])

        self.availableHarnesses = fetched.1
        self.sessions = fetched.0
        if selectedSessionKey == nil {
            selectedSessionKey = sessions.first?.key
        }
        refreshDashboard()
    }

    public func refreshDashboard() {
        let engine = analyticsEngine
        let range = dashboardRange
        Task {
            let snap = try? await engine.loadDashboard(range: range, checkEmbeddingServer: false)
            self.dashboardSnapshot = snap
        }
    }

    public func openTranscript(sessionKey: String) {
        selectedSessionKey = sessionKey
        selectedTab = .transcripts
        Task {
            await loadFullTranscript(sessionKey: sessionKey)
        }
    }

    public func loadFullTranscript(sessionKey: String) async {
        isLoadingTranscript = true
        defer { isLoadingTranscript = false }

        // First load cached events immediately for zero-latency display
        let cached: [EventRecord] = (try? await db.dbPool.read { sql in
            try EventRecord.fetchAll(sql, sql: """
                SELECT * FROM events WHERE session_key = ? AND active = 1 ORDER BY seq ASC LIMIT 300
                """, arguments: [sessionKey])
        }) ?? []
        self.selectedSessionEvents = cached

        // Stream full untruncated transcript from m1max if online
        if let client = remoteClient {
            do {
                let remote = try await client.fetchSessionEvents(sessionKey: sessionKey, offset: 0, limit: 300, cacheInto: db)
                self.selectedSessionEvents = remote.events
                self.isOnline = true
            } catch {
                self.isOnline = false
            }
        }
    }

    public func performSearch() async {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            searchHits = []
            searchNote = nil
            return
        }
        isSearching = true
        defer { isSearching = false }

        if let client = remoteClient {
            do {
                let req = VaultSyncSearchRequest(
                    query: q,
                    mode: searchMode,
                    harness: harnessFilter == "all" ? nil : harnessFilter,
                    limit: 40
                )
                let resp = try await client.search(request: req)
                self.searchHits = resp.hits
                self.searchNote = resp.fallbackReason ?? (resp.usedSemantic ? "Hybrid search via \(serverHostName ?? "m1max")" : "FTS5 exact search via \(serverHostName ?? "m1max")")
                self.isOnline = true
                return
            } catch {
                self.isOnline = false
            }
        }

        // Offline fallback: substring match against cached compact replica
        let localHits: [SearchHit] = (try? await db.dbPool.read { sql in
            let rows = try Row.fetchAll(sql, sql: """
                SELECT e.id AS event_id, e.session_key, e.seq, e.kind, e.ts, e.text,
                       s.title, s.first_prompt, s.harness, s.project_root
                FROM events e
                JOIN sessions s ON s.key = e.session_key
                WHERE e.text LIKE ? OR s.title LIKE ?
                ORDER BY e.ts DESC
                LIMIT 40
                """, arguments: ["%\(q)%", "%\(q)%"])
            return rows.map { row in
                let title = (row["title"] as String?) ?? (row["first_prompt"] as String?).map { String($0.prefix(80)) } ?? row["session_key"]
                return SearchHit(
                    sessionKey: row["session_key"],
                    sessionTitle: title,
                    harness: row["harness"],
                    projectRoot: row["project_root"],
                    eventId: row["event_id"],
                    seq: row["seq"],
                    kind: row["kind"],
                    ts: row["ts"],
                    snippet: row["text"] ?? title,
                    score: 1.0,
                    matchSource: "cached"
                )
            }
        }) ?? []
        self.searchHits = localHits
        self.searchNote = "Mac offline — searched local cached replica"
    }

    // MARK: - Spatial Helpers

    public func resetSpatialTransform() {
        spatialScale = 1.0
        spatialOffset = SIMD3<Float>(0, 1.35, -1.9)
        spatialYaw = 0.0
        spatialPitch = 0.0
    }

    public func applySpatialScale(factor: Float) {
        spatialScale = min(max(spatialScale * factor, 0.3), 3.0)
    }

    public func bringCloser() {
        spatialOffset.z = min(spatialOffset.z + 0.35, -0.75)
    }

    public func pushBack() {
        spatialOffset.z = max(spatialOffset.z - 0.35, -4.0)
    }

    public func selectSpatialSession(key: String) {
        selectedSpatialPassage = nil
        selectedSpatialNeighbors = []
        selectedSpatialSession = sessions.first(where: { $0.key == key }) ?? (try? db.dbPool.read { sql in
            try SessionRecord.filter(Column("key") == key).fetchOne(sql)
        })
    }

    public func selectSpatialPassage(embeddingId: Int64) {
        selectedSpatialSession = nil
        let store = EmbeddingSpaceStore(db: db)
        selectedSpatialPassage = try? store.detail(id: embeddingId)
        selectedSpatialNeighbors = (try? store.neighbors(id: embeddingId)) ?? []
    }

    public func postVoiceInteraction(_ record: VoiceInteractionRecord) {
        try? VoiceInteractionStore(db: db).insert(record)
        if let client = remoteClient {
            Task {
                try? await client.postVoiceInteraction(record)
            }
        }
    }
}
