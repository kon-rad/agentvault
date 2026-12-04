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
    case terminals = "Terminals"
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
        case .terminals: return "terminal"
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
    @Published public var transcriptError: String?
    @Published public var selectedTranscriptSeq: Int?
    @Published public var selectedTimelineEvent: TimelineEvent?
    @Published public var selectedTimelinePreview: String?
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
    @Published public var discoveryStatus: VaultDiscoveryStatus = .searching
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
    @Published public var spatialResetRevision = 0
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
    public let timeline = SpatialTimelineModel()
    public lazy var voiceController: VisionVoiceController = VisionVoiceController(appState: self)

    private var remoteClient: VaultRemoteClient?
    private var bonjourBrowser: VaultBonjourBrowser?
    private var lastDeltaTs: Int64 = 0
    private var lastGraphRevision: Int64 = -1
    private var lastEventID: Int64?
    private var pollTask: Task<Void, Never>?
    private var timelineTask: Task<Void, Never>?
    @Published public var timelineRemoteError: String?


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
            if let checkpoint = try? VaultReplicaCheckpoint.load(from: database, endpoint: saved) {
                self.lastDeltaTs = checkpoint.sinceTs
                self.lastGraphRevision = checkpoint.graphRevision
                self.lastEventID = checkpoint.eventID
            }
        } else {
            self.selectedTab = .settings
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
        bonjourBrowser?.stop()
        let browser = VaultBonjourBrowser(onStatus: { [weak self] status in
            Task { @MainActor [weak self] in self?.discoveryStatus = status }
        }) { [weak self] hosts in
            Task { @MainActor [weak self] in
                self?.discoveredHosts = hosts
                // A Bonjour advertisement does not authenticate the previously paired Mac.
                // Keep its saved endpoint rather than replacing it with an arbitrary server.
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
                await self.syncWithMac()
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
                host: payload.preferredConnectionHost(fallback: host.trimmingCharacters(in: .whitespacesAndNewlines)),
                tailscaleHost: tailscaleHost,
                port: payload.port,
                token: payload.token
            )
            VaultRemoteEndpointStore.save(ep)
            self.endpoint = ep
            self.remoteClient = VaultRemoteClient(endpoint: ep)
            Self.useCompanionForLocalVoiceEndpoint(config: &vaultConfig, host: ep.host)
            self.serverHostName = payload.host
            self.isOnline = true
            self.syncStatusText = "Paired - downloading thin replica..."
            self.isSyncing = false
            await syncWithMac(fullReset: true)
        } catch {
            self.lastSyncError = error.localizedDescription
            self.syncStatusText = "Pairing failed"
            self.isSyncing = false
        }
    }

    public func unpair() {
        VaultRemoteEndpointStore.clear()
        try? VaultReplicaCheckpoint.clear(in: db)
        lastDeltaTs = 0
        lastGraphRevision = -1
        lastEventID = nil
        timelineTask?.cancel()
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
        guard !isSyncing, let client = remoteClient, let pairedEndpoint = endpoint else { return }
        isSyncing = true
        lastSyncError = nil
        defer { isSyncing = false }

        do {
            let syncStartedTs = Int64(Date().timeIntervalSince1970) - 300
            let health = try await client.health()
            guard endpoint == pairedEndpoint else { return }
            self.isOnline = true
            self.serverHostName = health.hostName

            if fullReset || lastDeltaTs == 0 {
                syncStatusText = "Downloading 30-day thin replica..."
                #if DEBUG
                print("AgentVault sync: downloading initial replica")
                #endif
                let replicaURL = Self.replicaDatabaseURL()
                let incomingURL = replicaURL.deletingLastPathComponent()
                    .appendingPathComponent("replica-incoming-\(UUID().uuidString).sqlite")
                defer {
                    for suffix in ["", "-wal", "-shm"] {
                        try? FileManager.default.removeItem(atPath: incomingURL.path + suffix)
                    }
                }
                let bytes = try await client.downloadThinSnapshot(
                    windowDays: VaultSyncConstants.defaultWindowDays,
                    into: incomingURL
                )
                guard endpoint == pairedEndpoint else { return }
                timelineTask?.cancel()
                let freshDB = try VaultReplicaInstaller.install(downloadedURL: incomingURL,
                    at: replicaURL, replacing: db, endpoint: pairedEndpoint,
                    checkpoint: .init(sinceTs: syncStartedTs, graphRevision: health.embeddingGraphRevision))
                self.db = freshDB
                self.analyticsEngine = AnalyticsEngine(db: freshDB, prices: prices, config: vaultConfig)
                self.sessionDetailStore = SessionDetailStore(db: freshDB, prices: prices)
                let checkpoint = try VaultReplicaCheckpoint.load(from: freshDB, endpoint: pairedEndpoint)
                self.lastDeltaTs = checkpoint?.sinceTs ?? syncStartedTs
                self.lastGraphRevision = checkpoint?.graphRevision ?? health.embeddingGraphRevision
                self.lastEventID = checkpoint?.eventID
                let mb = Double(bytes) / 1_048_576.0
                self.syncStatusText = String(format: "Synced %.1f MB from %@", mb, health.hostName)
            } else {
                #if DEBUG
                print("AgentVault sync: resuming cached replica")
                #endif
                var more = true
                var sessionsMerged = 0
                var eventsMerged = 0
                var nextTs = lastDeltaTs
                while more {
                    let delta = try await client.pullDelta(sinceTs: lastDeltaTs,
                        graphRevision: lastGraphRevision, into: db, afterEventID: lastEventID)
                    guard endpoint == pairedEndpoint else { return }
                    sessionsMerged += delta.sessionsMerged
                    eventsMerged += delta.eventsMerged
                    nextTs = delta.serverTs
                    lastEventID = delta.eventCursor
                    lastGraphRevision = delta.embeddingGraphRevision
                    more = delta.hasMoreEvents
                }
                lastDeltaTs = nextTs
                syncStatusText = eventsMerged > 0 || sessionsMerged > 0
                    ? "Updated +\(sessionsMerged) sessions, +\(eventsMerged) events"
                    : "Up to date (\(health.hostName))"
            }
            guard endpoint == pairedEndpoint else { return }
            try VaultReplicaCheckpoint(sinceTs: lastDeltaTs, graphRevision: lastGraphRevision, eventID: lastEventID)
                .save(in: db, endpoint: pairedEndpoint)
            #if DEBUG
            print("AgentVault sync completed")
            #endif
            self.lastSyncDate = Date()
            self.syncRevision += 1
            reloadLocalState()
        } catch {
            if let recovered = try? VaultDatabase(path: Self.replicaDatabaseURL().path) {
                db = recovered
                analyticsEngine = AnalyticsEngine(db: recovered, prices: prices, config: vaultConfig)
                sessionDetailStore = SessionDetailStore(db: recovered, prices: prices)
            }
            self.isOnline = false
            self.lastSyncError = error.localizedDescription
            self.syncStatusText = "Mac Offline (Cached)"
        }
    }

    public func refreshTimelineText() {
        Task { await timeline.refreshTextPanels(db: db, remoteClient: remoteClient) }
    }

    public func reloadTimeline(fetchRemote: Bool = true) {
        timelineTask?.cancel()
        timelineTask = Task {
            timelineRemoteError = nil
            // Initialize the six-hour window from the actual cached data first.
            await timeline.reload(db: db, harness: "all", remoteClient: remoteClient)
            guard fetchRemote, let client = remoteClient else { return }
            // The 30-day replica and event-ID delta sync already cover preset windows.
            // Historical custom windows still need explicit backfill.
            guard timeline.isCustomWindow || lastDeltaTs == 0 else { return }
            let start = timeline.playback.windowStart
            let end = timeline.playback.windowEnd
            let database = db
            do {
                try await client.pullTimelineWindow(start: start, end: end, into: database)
                guard !Task.isCancelled else { return }
                await timeline.reload(db: database, harness: "all", remoteClient: client)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                timelineRemoteError = "Showing cached timeline. Update or reconnect the Mac companion to load this window: \(error.localizedDescription)"
            }
        }
    }

    public func drainTimelineCommands() {
        var needsReload = false
        for command in timelineBus.drain() {
            if case .camera(let action) = command, action == "reset" || action == "overview" {
                resetSpatialTransform()
            }
            needsReload = timeline.apply(command) || needsReload
        }
        if needsReload { reloadTimeline() }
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
        timeline.registerHarnesses(fetched.1)
        self.sessions = fetched.0
        if selectedSessionKey == nil {
            selectedSessionKey = sessions.first?.key
        }
        refreshDashboard()
        Task { await timeline.reload(db: db, harness: "all", remoteClient: remoteClient) }
    }

    public func refreshDashboard() {
        let engine = analyticsEngine
        let range = dashboardRange
        Task {
            let snap = try? await engine.loadDashboard(range: range, checkEmbeddingServer: false)
            self.dashboardSnapshot = snap
        }
    }

    public func loadTranscriptColumn(_ model: TranscriptColumnModel) async {
        let database = db
        let client = remoteClient
        let cached: TranscriptColumnModel.Loader = { key in
            try await Task.detached(priority: .utility) {
                try database.dbPool.read { sql in
                    try EventRecord.fetchAll(sql, sql: "SELECT * FROM events WHERE session_key = ? AND active = 1 ORDER BY seq ASC", arguments: [key])
                }
            }.value
        }
        let remote: TranscriptColumnModel.Loader?
        if let client {
            remote = { key in try await client.fetchAllSessionEvents(sessionKey: key, cacheInto: database) }
        } else { remote = nil }
        await model.reload(cache: cached, remote: remote)
    }

    public func translateVoice(transcript: String, context: VoiceContextSnapshot) async throws -> VoiceLLMTranslationResult {
        if let fast = VoiceFastPath.match(transcript: transcript, activeTab: context.activeTab) {
            return VoiceLLMTranslationResult(response: fast,
                rawJSON: String(decoding: try JSONEncoder().encode(fast), as: UTF8.self), latencyMs: 0, usedFastPath: true)
        }
        if let client = remoteClient {
            return try await client.translateVoice(transcript: transcript, context: context)
        }
        return try await VoiceLLMClient(config: vaultConfig.voice).translate(transcript: transcript, context: context)
    }

    public func openTranscript(sessionKey: String, seq: Int? = nil) {
        selectedTranscriptSeq = seq
        selectedSessionEvents = []
        selectedSessionKey = sessionKey
        selectedTab = .transcripts
        Task {
            await loadFullTranscript(sessionKey: sessionKey)
        }
    }

    public func loadFullTranscript(sessionKey: String) async {
        isLoadingTranscript = true
        transcriptError = nil
        defer { if selectedSessionKey == sessionKey { isLoadingTranscript = false } }

        // First load cached events immediately for zero-latency display
        let cached: [EventRecord] = (try? await db.dbPool.read { sql in
            try EventRecord.fetchAll(sql, sql: """
                SELECT * FROM events WHERE session_key = ? AND active = 1 ORDER BY seq ASC
                """, arguments: [sessionKey])
        }) ?? []
        guard selectedSessionKey == sessionKey else { return }
        self.selectedSessionEvents = cached

        // Stream full untruncated transcript from m1max if online
        if let client = remoteClient {
            do {
                let events = try await client.fetchAllSessionEvents(sessionKey: sessionKey, cacheInto: db)
                guard selectedSessionKey == sessionKey else { return }
                selectedSessionEvents = events
                self.isOnline = true
            } catch {
                guard selectedSessionKey == sessionKey else { return }
                transcriptError = "Showing cached transcript: \(error.localizedDescription)"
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
        spatialResetRevision += 1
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

    public func selectTimelineSession(key: String, near timestamp: Int64) {
        selectSpatialSession(key: key)
        let event = timeline.visibleSnapshot.sessions.filter { $0.key == key }
            .flatMap(\.events).filter { timeline.enabledCategories.contains($0.category) }
            .min { abs($0.ts - timestamp) < abs($1.ts - timestamp) }
        selectedTimelineEvent = event
        if let event {
            selectedTimelinePreview = try? db.dbPool.read {
                try String.fetchOne($0, sql: "SELECT text FROM events WHERE session_key = ? AND seq = ? AND active = 1",
                    arguments: [key, event.seq])
            }
        }
    }

    public func selectSpatialSession(key: String) {
        selectedTimelineEvent = nil
        selectedTimelinePreview = nil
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
