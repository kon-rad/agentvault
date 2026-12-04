import AgentVaultTerminalUI
import SwiftUI
import Charts
import AgentVaultCore
import AgentVaultTimeline

struct SpatialShellView: View {
    @ObservedObject var state: VisionAppState
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    var body: some View {
        TabView(selection: $state.selectedTab) {
            VisionOverviewTab(state: state)
                .tabItem { Label(VisionTab.overview.rawValue, systemImage: VisionTab.overview.systemImage) }
                .tag(VisionTab.overview)

            VisionTimelineTab(state: state, onEnterImmersive: { enterImmersive(scene: .timeline) })
                .tabItem { Label(VisionTab.timeline.rawValue, systemImage: VisionTab.timeline.systemImage) }
                .tag(VisionTab.timeline)

            Group {
                if let client = state.remoteClient {
                    VisionCodeTab(state: state, client: client)
                        .id(ObjectIdentifier(client))
                } else {
                    ContentUnavailableView {
                        Label("Pair with your Mac", systemImage: "macbook")
                    } description: {
                        Text("Code uses the repositories saved in AgentVault on your Mac.")
                    } actions: {
                        Button("Open Settings") { state.selectedTab = .settings }
                    }
                }
            }
            .tabItem { Label(VisionTab.code.rawValue, systemImage: VisionTab.code.systemImage) }
            .tag(VisionTab.code)

            VisionEmbeddingTab(state: state, onEnterImmersive: { enterImmersive(scene: .embeddingSpace) })
                .tabItem { Label(VisionTab.embeddingSpace.rawValue, systemImage: VisionTab.embeddingSpace.systemImage) }
                .tag(VisionTab.embeddingSpace)

            VisionSessionsTab(state: state)
                .tabItem { Label(VisionTab.sessions.rawValue, systemImage: VisionTab.sessions.systemImage) }
                .tag(VisionTab.sessions)

            VisionTranscriptsTab(state: state)
                .tabItem { Label(VisionTab.transcripts.rawValue, systemImage: VisionTab.transcripts.systemImage) }
                .tag(VisionTab.transcripts)

            VisionSearchTab(state: state)
                .tabItem { Label(VisionTab.search.rawValue, systemImage: VisionTab.search.systemImage) }
                .tag(VisionTab.search)

            TerminalPickerView(suggestedAddress: state.endpoint?.tailscaleHost ?? state.endpoint?.host ?? "")
                .tabItem { Label("Terminals", systemImage: "terminal") }
                .tag(VisionTab.terminals)

            VisionSettingsTab(state: state)
                .tabItem { Label(VisionTab.settings.rawValue, systemImage: VisionTab.settings.systemImage) }
                .tag(VisionTab.settings)
        }
        .ornament(attachmentAnchor: .scene(.bottom)) {
            bottomGlassOrnament
        }
        .onChange(of: state.timelineBus.revision) { _, _ in state.drainTimelineCommands() }
        .onChange(of: state.pendingImmersiveTransition) { _, target in
            guard let target else { return }
            state.pendingImmersiveTransition = nil
            Task {
                if target && !state.isImmersiveOpen {
                    let result = await openImmersiveSpace(id: "spatial-vault")
                    if case .opened = result {
                        state.isImmersiveOpen = true
                    }
                } else if !target && state.isImmersiveOpen {
                    await dismissImmersiveSpace()
                    state.isImmersiveOpen = false
                }
            }
        }
    }

    private var bottomGlassOrnament: some View {
        HStack(spacing: 14) {
            // Sync status indicator
            HStack(spacing: 6) {
                Circle()
                    .fill(state.isOnline ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(state.syncStatusText)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }

            Divider().frame(height: 18)

            // Immersive Space toggle
            Button {
                if state.isImmersiveOpen {
                    state.pendingImmersiveTransition = false
                } else {
                    let scene: SpatialSceneMode = state.selectedTab == .code ? .code : (state.selectedTab == .embeddingSpace ? .embeddingSpace : .timeline)
                    enterImmersive(scene: scene)
                }
            } label: {
                Label(
                    state.isImmersiveOpen ? "Exit Immersive Space" : "Enter Immersive Space",
                    systemImage: state.isImmersiveOpen ? "xmark.circle" : "visionpro"
                )
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(state.selectedTab == .code && state.codeRoom == nil && !state.isImmersiveOpen)

            VisionVoiceFeedback(controller: state.voiceController)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .glassBackgroundEffect()
    }

    private func enterImmersive(scene: SpatialSceneMode) {
        state.activeSpatialScene = scene
        state.pendingImmersiveTransition = true
    }
}

// MARK: - Overview Tab

struct VisionOverviewTab: View {
    @ObservedObject var state: VisionAppState

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let snap = state.dashboardSnapshot {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 14)], spacing: 14) {
                            kpiCard(title: "Sessions", value: "\(snap.totalSessions)", icon: "bubble.left.and.bubble.right")
                            kpiCard(title: "Active Projects", value: "\(snap.activeProjects)", icon: "folder")
                            kpiCard(title: "Tokens", value: formatTokens(snap.totalTokens), icon: "sparkles")
                            kpiCard(title: "Est. Cost (USD)", value: snap.cost.formattedCompact, icon: "dollarsign.circle")
                            kpiCard(title: "Tool Calls", value: "\(snap.totalToolCalls)", icon: "wrench.and.screwdriver")
                            kpiCard(title: "Error Rate", value: String(format: "%.1f%%", snap.toolErrorRate * 100), icon: "exclamationmark.triangle")
                        }

                        if !snap.activityByHarness.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Activity by Harness")
                                    .font(.headline)
                                Chart(snap.activityByHarness) { pt in
                                    BarMark(
                                        x: .value("Date", pt.date, unit: .day),
                                        y: .value("Sessions", pt.sessions)
                                    )
                                    .foregroundStyle(by: .value("Harness", pt.harness))
                                }
                                .frame(height: 220)
                            }
                            .padding(16)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        }

                        if !snap.topProjects.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Top Projects")
                                    .font(.headline)
                                ForEach(snap.topProjects.prefix(8)) { proj in
                                    HStack {
                                        Text(proj.displayName)
                                            .font(.callout.weight(.medium))
                                        Spacer()
                                        Text("\(proj.sessionCount) sessions")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text(formatTokens(proj.totalTokens))
                                            .font(.caption.monospacedDigit())
                                            .frame(width: 72, alignment: .trailing)
                                    }
                                }
                            }
                            .padding(16)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        }
                    } else {
                        ContentUnavailableView(
                            "No Synced Sessions Yet",
                            systemImage: "visionpro",
                            description: Text("Pair with your Mac M1 Max in Settings to sync your 30-day thin replica.")
                        )
                    }
                }
                .padding(24)
            }
            .navigationTitle("Overview")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Picker("Range", selection: $state.dashboardRange) {
                        ForEach(DashboardRange.allCases) { r in
                            Text(r.rawValue).tag(r)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: state.dashboardRange) { _, _ in
                        state.refreshDashboard()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await state.syncWithMac(fullReset: false) }
                    } label: {
                        Label("Sync", systemImage: "arrow.clockwise")
                    }
                    .disabled(state.isSyncing || state.endpoint == nil)
                }
            }
        }
    }

    private func kpiCard(title: String, value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title.weight(.semibold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000_000 { return String(format: "%.2fB", Double(count) / 1_000_000_000) }
        if count >= 1_000_000 { return String(format: "%.2fM", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.1fK", Double(count) / 1_000) }
        return "\(count)"
    }
}

// MARK: - Timeline 2D Entry Tab

struct VisionTimelineTab: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var state: VisionAppState
    let onEnterImmersive: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack {
                    Button(action: onEnterImmersive) {
                        Label("Enter Immersive 3D Timeline", systemImage: "visionpro")
                    }
                    .buttonStyle(.borderedProminent)
                    Spacer()
                    Button("Reset View", systemImage: "arrow.counterclockwise") { state.resetSpatialTransform() }
                    Button("Sync", systemImage: "arrow.clockwise") {
                        Task { await state.syncWithMac() }
                    }
                    .disabled(state.isSyncing || state.endpoint == nil)
                }
                VisionTimelineControls(timeline: state.timeline, reload: { reload() },
                                       textChanged: { state.refreshTimelineText() })
                if let error = state.timelineRemoteError {
                    Text(error).font(.caption).foregroundStyle(.orange)
                }
                VisionTimelinePreview(state: state)
                    .frame(height: 230)
                HStack {
                    Text("Sessions in this window").font(.headline)
                    Spacer()
                    if let selected = state.selectedSpatialSession {
                        Button("Open Full Transcript") {
                            openWindow(id: "session-transcript", value: selected.key)
                        }
                    }
                }
                List(state.timeline.visibleSnapshot.sessions) { session in
                    Button {
                        state.selectSpatialSession(key: session.key)
                        openWindow(id: "session-transcript", value: session.key)
                    } label: {
                        HStack {
                            Image(systemName: state.selectedSpatialSession?.key == session.key ? "checkmark.circle.fill" : "bubble.left")
                            VStack(alignment: .leading) {
                                Text(session.title).lineLimit(1)
                                Text("\(session.harness) · \(session.eventCount) events · \(session.machine)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(Date(timeIntervalSince1970: Double(session.startedAt)), style: .time)
                                .font(.caption.monospacedDigit())
                        }
                    }
                }
            }
            .padding(20)
            .navigationTitle("3D Timeline")
            .task { state.reloadTimeline() }
        }
    }

    private func reload() {
        state.reloadTimeline()
    }
}

// MARK: - Embedding Space 2D Entry Tab

struct VisionEmbeddingTab: View {
    @ObservedObject var state: VisionAppState
    let onEnterImmersive: () -> Void
    @State private var pointCount: Int = 0
    @State private var groupCount: Int = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                VStack(spacing: 14) {
                    Image(systemName: "circle.grid.3x3")
                        .font(.system(size: 56))
                        .foregroundStyle(.tint)
                    Text("3D Embedding Space")
                        .font(.largeTitle.weight(.semibold))
                    Text("Explore \(pointCount) indexed passages across \(groupCount) embedding space(s) as a floating 3D constellation. Pinch any passage to illuminate its exact cosine neighbors.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 560)

                    Button(action: onEnterImmersive) {
                        Label("Enter Immersive Embedding Space", systemImage: "visionpro")
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(36)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
                Spacer()
            }
            .padding(24)
            .navigationTitle("Embedding Space")
            .onAppear(perform: loadSummary)
            .onChange(of: state.syncRevision) { _, _ in loadSummary() }
        }
    }

    private func loadSummary() {
        let store = EmbeddingSpaceStore(db: state.db)
        Task.detached {
            if let overview = try? store.overview() {
                let groups = Set(overview.points.map(\.group)).count
                let count = overview.points.count
                await MainActor.run {
                    pointCount = count
                    groupCount = groups
                }
            }
        }
    }
}

// MARK: - Sessions Tab

struct VisionSessionsTab: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var state: VisionAppState

    var body: some View {
        NavigationStack {
            List(state.sessions) { s in
                Button {
                    openWindow(id: "session-transcript", value: s.key)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(s.displayTitle)
                                .font(.headline)
                                .lineLimit(1)
                            HStack(spacing: 10) {
                                Text(s.harness)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(.tint.opacity(0.18), in: Capsule())
                                Text(s.machine)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let proj = s.projectRoot {
                                    Text(URL(fileURLWithPath: proj).lastPathComponent)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("\(s.eventCount) events")
                                .font(.caption.monospacedDigit())
                            Text(Date(timeIntervalSince1970: TimeInterval(s.startedAt)), style: .relative)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Sessions (\(state.sessions.count))")
        }
    }
}

// MARK: - Transcripts Tab

struct VisionTranscriptsTab: View {
    @ObservedObject var state: VisionAppState

    var body: some View {
        NavigationStack {
            Group {
                if state.isLoadingTranscript && state.selectedSessionEvents.isEmpty {
                    ProgressView("Streaming full transcript from Mac...")
                } else if state.selectedSessionEvents.isEmpty {
                    ContentUnavailableView(
                        "Select a Session",
                        systemImage: "doc.text.magnifyingglass",
                        description: Text("Pick a session from Sessions or pinch a ribbon in 3D Immersive Space.")
                    )
                } else {
                    ScrollViewReader { reader in
                    List(state.selectedSessionEvents, id: \.key) { ev in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(ev.kind.uppercased())
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.quaternary, in: Capsule())
                                if let tool = ev.toolName {
                                    Text(tool)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("#\(ev.seq)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if let txt = ev.text, !txt.isEmpty {
                                Text(txt)
                                    .font(.callout)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.vertical, 4)
                        .id(ev.seq)
                        .listRowBackground(state.selectedTranscriptSeq == ev.seq ? Color.accentColor.opacity(0.15) : Color.clear)
                    }
                    .onAppear { if let seq = state.selectedTranscriptSeq { reader.scrollTo(seq, anchor: .center) } }
                    .onChange(of: state.selectedSessionEvents.count) { _, _ in
                        if let seq = state.selectedTranscriptSeq { reader.scrollTo(seq, anchor: .center) }
                    }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let error = state.transcriptError { Text(error).font(.caption).padding() }
            }
            .navigationTitle("Transcript")
            .onAppear {
                if let key = state.selectedSessionKey, state.selectedSessionEvents.isEmpty {
                    Task { await state.loadFullTranscript(sessionKey: key) }
                }
            }
        }
    }
}

// MARK: - Search Tab

struct VisionSearchTab: View {
    @ObservedObject var state: VisionAppState

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    TextField("Search across all sessions (FTS5 + Semantic on Mac)...", text: $state.searchQuery)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            Task { await state.performSearch() }
                        }
                    Picker("Mode", selection: $state.searchMode) {
                        Text("Hybrid").tag(SearchMode.hybrid)
                        Text("Exact").tag(SearchMode.exact)
                        Text("Semantic").tag(SearchMode.semantic)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)

                    Button("Search") {
                        Task { await state.performSearch() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.isSearching)
                }
                .padding(.horizontal, 20)

                if let note = state.searchNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                List(state.searchHits) { hit in
                    Button {
                        state.openTranscript(sessionKey: hit.sessionKey)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(hit.sessionTitle)
                                    .font(.headline)
                                    .lineLimit(1)
                                Spacer()
                                Text(hit.harness)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            Text(hit.snippet)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                    }
                }
            }
            .navigationTitle("Search")
        }
    }
}

// MARK: - Settings & Pairing Tab

struct VisionSettingsTab: View {
    @ObservedObject var state: VisionAppState
    @State private var hostInput: String = ""
    @State private var tailscaleInput: String = ""
    @State private var portInput: String = "\(VaultSyncConstants.defaultPort)"
    @State private var codeInput: String = ""
    @State private var useManualAddress = false
    @State private var selectedMacID: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Mac M1 Max Companion Sync") {
                    if let ep = state.endpoint {
                        LabeledContent("Paired Host", value: "\(ep.host):\(ep.port)")
                        if let ts = ep.tailscaleHost {
                            LabeledContent("Tailscale Fallback", value: ts)
                        }
                        LabeledContent("Status", value: state.syncStatusText)
                        HStack {
                            Button("Sync Delta Now") {
                                Task { await state.syncWithMac(fullReset: false) }
                            }
                            Button("Re-download 30-Day Thin Replica") {
                                Task { await state.syncWithMac(fullReset: true) }
                            }
                            Spacer()
                            Button("Unpair", role: .destructive) {
                                state.unpair()
                            }
                        }
                        .disabled(state.isSyncing)
                    } else {
                        Text("Connect to your Mac on the same Wi-Fi. Internet and Tailscale are not required.")
                            .font(.callout)
                        if state.discoveredHosts.isEmpty {
                            Text(state.discoveryStatus.message)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(state.discoveredHosts) { host in
                                Button {
                                    selectMac(host)
                                } label: {
                                    Label("\(host.name) (\(host.host):\(host.port))",
                                          systemImage: selectedMacID == host.id && !useManualAddress ? "checkmark.circle.fill" : "desktopcomputer")
                                }
                            }
                        }
                        Button("Find Macs Again") { state.startBonjourDiscovery() }
                            .disabled(state.isSyncing)
                        Toggle("Enter Mac address manually", isOn: $useManualAddress)
                            .disabled(state.isSyncing)
                        if useManualAddress {
                            TextField("Mac address (for example, my-mac.local)", text: $hostInput)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            TextField("Port", text: $portInput)
                            TextField("Tailscale fallback (optional)", text: $tailscaleInput)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else if selectedMacID != nil {
                            LabeledContent("Selected Mac", value: "\(hostInput):\(portInput)")
                        }
                        TextField("Six-digit code from AgentVault Settings on your Mac", text: $codeInput)
                        if state.isSyncing {
                            ProgressView(state.syncStatusText)
                        }
                        Button("Pair & Sync") {
                            let port = UInt16(portInput) ?? VaultSyncConstants.defaultPort
                            Task {
                                await state.pairWithMac(
                                    host: hostInput,
                                    tailscaleHost: tailscaleInput.isEmpty ? nil : tailscaleInput,
                                    port: port,
                                    code: codeInput
                                )
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(codeInput.filter(\.isNumber).count != 6 || state.isSyncing ||
                                  hostInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                  UInt16(portInput) == nil || UInt16(portInput) == 0 ||
                                  (!useManualAddress && !state.discoveredHosts.contains { $0.id == selectedMacID }))
                    }

                    if let err = state.lastSyncError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section("Immersive Space") {
                    Picker("Default Immersion Style", selection: $state.immersionChoice) {
                        ForEach(VisionImmersionChoice.allCases) { choice in
                            Text(choice.rawValue).tag(choice)
                        }
                    }
                    Button("Reset 3D Room Position & Scale") {
                        state.resetSpatialTransform()
                    }
                }
            }
            .navigationTitle("Settings & Pairing")
            .onAppear { selectOnlyMacIfAvailable() }
            .onChange(of: state.discoveredHosts) { _, _ in selectOnlyMacIfAvailable() }
        }
    }

    private func selectMac(_ host: DiscoveredVaultHost) {
        selectedMacID = host.id
        hostInput = host.host
        portInput = "\(host.port)"
        useManualAddress = false
    }

    private func selectOnlyMacIfAvailable() {
        guard !useManualAddress else { return }
        if let selectedMacID, state.discoveredHosts.contains(where: { $0.id == selectedMacID }) { return }
        selectedMacID = nil
        hostInput = ""
        if state.discoveredHosts.count == 1, let onlyMac = state.discoveredHosts.first { selectMac(onlyMac) }
    }
}
