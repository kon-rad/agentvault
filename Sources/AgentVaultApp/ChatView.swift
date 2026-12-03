import SwiftUI
import AppKit
import AgentVaultCore

@MainActor
final class ChatViewModel: ObservableObject {
    @Published var metadata: SessionDetailMetadata?
    @Published var events: [LightweightEvent] = []
    @Published var hasMorePages = false
    @Published var isLoading = false

    @Published var filterMode: ChatFilterMode = .everything
    @Published var activeBranchOnly: Bool = true
    @Published var expandAllThinking: Bool = false
    @Published var showSessionDrawer: Bool = false

    @Published var expandedThinkingIds: Set<Int64> = []
    @Published var expandedToolIds: Set<Int64> = []
    @Published var expandedMetaIds: Set<Int64> = []
    @Published var rawJsonByEventId: [Int64: String] = [:]
    @Published var fullBodyByEventId: [Int64: String] = [:]
    @Published var loadingBodyIds: Set<Int64> = []

    @Published var highlightedSeq: Int?
    @Published var scrollTargetEventId: Int64?
    @Published var currentCursorSeq: Int = 0

    private let store: SessionDetailStore
    private var loadGeneration = 0
    private let pageSize = 150
    private var loadedSessionKey: String?

    init(store: SessionDetailStore) {
        self.store = store
    }

    func loadSession(_ sessionKey: String, targetSeq: Int? = nil) {
        let isNewSession = loadedSessionKey != sessionKey
        loadedSessionKey = sessionKey
        if isNewSession {
            expandedThinkingIds.removeAll()
            expandedToolIds.removeAll()
            expandedMetaIds.removeAll()
            rawJsonByEventId.removeAll()
            fullBodyByEventId.removeAll()
            loadingBodyIds.removeAll()
        }
        if targetSeq != nil {
            filterMode = .everything
            activeBranchOnly = false
        }
        highlightedSeq = targetSeq
        reloadFromStart(targetSeq: targetSeq)
    }

    func reloadFromStart(targetSeq: Int? = nil) {
        guard let sessionKey = loadedSessionKey else { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = true
        let mode = filterMode
        let branchOnly = activeBranchOnly
        let store = self.store
        let pageSize = self.pageSize

        Task {
            let result: (SessionDetailMetadata?, [LightweightEvent]) = await Task.detached(priority: .userInitiated) {
                let meta = try? store.loadSessionMetadata(
                    sessionKey: sessionKey,
                    filterMode: mode,
                    activeBranchOnly: branchOnly
                )
                // If jumping to a targetSeq, calculate how many events to load upfront
                var initialLimit = pageSize
                if let targetSeq, let markers = meta?.minimap,
                   let idx = markers.firstIndex(where: { $0.seq == targetSeq }) {
                    initialLimit = max(pageSize, idx + 40)
                }
                let page = (try? store.loadEventsPage(
                    sessionKey: sessionKey,
                    filterMode: mode,
                    activeBranchOnly: branchOnly,
                    offset: 0,
                    limit: initialLimit
                )) ?? []
                return (meta, page)
            }.value

            guard generation == self.loadGeneration else { return }
            self.metadata = result.0
            self.events = result.1
            self.hasMorePages = result.1.count < (result.0?.minimap.count ?? 0)
            self.isLoading = false

            if let targetSeq, let match = result.1.first(where: { $0.seq == targetSeq }) {
                self.currentCursorSeq = match.seq
                self.scrollTargetEventId = match.id
            } else if let first = result.1.first {
                self.currentCursorSeq = first.seq
            }
        }
    }

    func loadNextPageIfNeeded(currentEvent: LightweightEvent) {
        guard hasMorePages, !isLoading, loadedSessionKey != nil else { return }
        guard let idx = events.firstIndex(where: { $0.id == currentEvent.id }),
              idx >= events.count - 25 else {
            return
        }
        loadMore(count: pageSize)
    }

    func loadMore(count: Int, completion: (@MainActor () -> Void)? = nil) {
        guard hasMorePages, !isLoading, let sessionKey = loadedSessionKey else {
            completion?()
            return
        }
        isLoading = true
        let generation = loadGeneration
        let offset = events.count
        let mode = filterMode
        let branchOnly = activeBranchOnly
        let store = self.store
        let totalExpected = metadata?.minimap.count ?? 0

        Task {
            let next = await Task.detached(priority: .userInitiated) {
                (try? store.loadEventsPage(
                    sessionKey: sessionKey,
                    filterMode: mode,
                    activeBranchOnly: branchOnly,
                    offset: offset,
                    limit: count
                )) ?? []
            }.value

            guard generation == self.loadGeneration else { return }
            self.events.append(contentsOf: next)
            self.hasMorePages = self.events.count < totalExpected && !next.isEmpty
            self.isLoading = false
            completion?()
        }
    }

    func jumpTo(marker: EventMinimapMarker) {
        currentCursorSeq = marker.seq
        if events.contains(where: { $0.id == marker.id }) {
            scrollTargetEventId = marker.id
            return
        }
        guard let markers = metadata?.minimap,
              let targetIdx = markers.firstIndex(where: { $0.id == marker.id }) else {
            return
        }
        let needed = max(pageSize, (targetIdx - events.count) + 40)
        loadMore(count: needed) { [weak self] in
            self?.scrollTargetEventId = marker.id
        }
    }

    func jumpToNextError(forward: Bool) {
        guard let markers = metadata?.minimap else { return }
        let errors = markers.filter(\.isError)
        guard !errors.isEmpty else { return }
        if forward {
            let next = errors.first(where: { $0.seq > currentCursorSeq }) ?? errors.first!
            jumpTo(marker: next)
        } else {
            let prev = errors.last(where: { $0.seq < currentCursorSeq }) ?? errors.last!
            jumpTo(marker: prev)
        }
    }

    func jumpToNextUserTurn(forward: Bool) {
        guard let markers = metadata?.minimap else { return }
        let users = markers.filter { $0.kind == "user" }
        guard !users.isEmpty else { return }
        if forward {
            let next = users.first(where: { $0.seq > currentCursorSeq }) ?? users.first!
            jumpTo(marker: next)
        } else {
            let prev = users.last(where: { $0.seq < currentCursorSeq }) ?? users.last!
            jumpTo(marker: prev)
        }
    }

    func jumpToSearchHit() {
        guard let targetSeq = highlightedSeq,
              let marker = metadata?.minimap.first(where: { $0.seq >= targetSeq }) else { return }
        jumpTo(marker: marker)
    }

    func ensureFullBodyLoaded(for event: LightweightEvent) {
        guard event.hasBodyZ, fullBodyByEventId[event.id] == nil, !loadingBodyIds.contains(event.id) else {
            return
        }
        loadingBodyIds.insert(event.id)
        let store = self.store
        let eventId = event.id
        Task {
            let body = await Task.detached(priority: .userInitiated) {
                try? store.loadFullBody(eventId: eventId)
            }.value
            self.loadingBodyIds.remove(eventId)
            if let body {
                self.fullBodyByEventId[eventId] = body
            }
        }
    }

    func ensureRawJsonLoaded(for event: LightweightEvent) {
        guard event.hasRawJson, rawJsonByEventId[event.id] == nil else { return }
        let store = self.store
        let eventId = event.id
        Task {
            let raw = await Task.detached(priority: .userInitiated) {
                try? store.loadRawJson(eventId: eventId)
            }.value
            if let raw {
                self.rawJsonByEventId[eventId] = UIFormat.prettyJSON(raw)
            }
        }
    }
}

struct ChatView: View {
    @ObservedObject var state: AppState
    @StateObject private var vm: ChatViewModel
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var sidebarSearch: String = ""
    @State private var copiedResume: Bool = false

    init(state: AppState) {
        self.state = state
        _vm = StateObject(wrappedValue: ChatViewModel(store: state.sessionDetailStore))
    }

    private var filteredSidebarSessions: [SessionRecord] {
        let q = sidebarSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return state.sessions }
        return state.sessions.filter { s in
            s.displayTitle.lowercased().contains(q)
                || s.harness.lowercased().contains(q)
                || s.machine.lowercased().contains(q)
                || state.machineDisplayName(for: s.machine).lowercased().contains(q)
                || (s.projectRoot?.lowercased().contains(q) ?? false)
                || (s.model?.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebarView
                .navigationSplitViewColumnWidth(min: 240, ideal: 290, max: 380)
        } detail: {
            detailColumn
        }
        .onAppear {
            if let key = state.selectedSessionKey ?? state.sessions.first?.key {
                state.selectedSessionKey = key
                vm.loadSession(key, targetSeq: state.pendingScrollSeq)
                state.pendingScrollSeq = nil
            }
        }
        .onChange(of: state.selectedSessionKey) { _, newKey in
            if let key = newKey {
                vm.loadSession(key, targetSeq: state.pendingScrollSeq)
                state.pendingScrollSeq = nil
            }
        }
        .onChange(of: state.pendingScrollSeq) { _, newSeq in
            if let seq = newSeq, let key = state.selectedSessionKey {
                vm.loadSession(key, targetSeq: seq)
                state.pendingScrollSeq = nil
            }
        }
    }

    // MARK: - Persistent Visible Sidebar

    private var sidebarView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                TextField("Filter sessions...", text: $sidebarSearch)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !sidebarSearch.isEmpty {
                    Button {
                        sidebarSearch = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(8)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            List(filteredSidebarSessions, selection: $state.selectedSessionKey) { session in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(session.displayTitle)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if session.toolErrorCount > 0 {
                            Label("\(session.toolErrorCount)", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                    }
                    HStack(spacing: 6) {
                        HarnessBadge(harness: session.harness)
                        if let proj = session.projectRoot, !proj.isEmpty {
                            Text(URL(fileURLWithPath: proj).lastPathComponent)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(UIFormat.tokens(session.totalTokens))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text(Date(timeIntervalSince1970: TimeInterval(session.startedAt)), style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 3)
                .tag(session.key)
            }
            .listStyle(.sidebar)
        }
    }

    // MARK: - Detail Column

    @ViewBuilder
    private var detailColumn: some View {
        if let meta = vm.metadata {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    stickyHeader(meta: meta)
                    Divider()
                    toolbarStrip(meta: meta)
                    Divider()

                    HStack(spacing: 0) {
                        conversationColumn(meta: meta)
                        Divider()
                        minimapRail(meta: meta)
                    }
                }

                if vm.showSessionDrawer {
                    Divider()
                    sessionMetadataDrawer(meta: meta)
                        .frame(width: 310)
                }
            }
        } else if vm.isLoading {
            ProgressView("Loading session...")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView(
                "Select a Session",
                systemImage: "bubble.left.and.bubble.right",
                description: Text("Pick a session from the sidebar to read the full redacted transcript.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Sticky Header

    private func stickyHeader(meta: SessionDetailMetadata) -> some View {
        let s = meta.session
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(s.displayTitle)
                            .font(.title3.weight(.semibold))
                            .lineLimit(2)
                        HarnessBadge(harness: s.harness)
                        MachineBadge(
                            machineId: s.machine,
                            displayName: state.machineDisplayName(for: s.machine)
                        )
                        if let model = s.model, !model.isEmpty {
                            Text(model)
                                .font(.caption.monospaced())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.quaternary)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                    }

                    HStack(spacing: 12) {
                        if let proj = s.projectRoot ?? s.cwd, !proj.isEmpty {
                            Label(proj, systemImage: "folder")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if let branch = s.gitBranch, !branch.isEmpty {
                            Label(branch, systemImage: "arrow.triangle.branch")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Label(
                            Date(timeIntervalSince1970: TimeInterval(s.startedAt)).formatted(date: .abbreviated, time: .shortened),
                            systemImage: "clock"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Text("Duration: \(UIFormat.duration(start: s.startedAt, end: s.endedAt))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                HStack(spacing: 6) {
                    Button {
                        UIFormat.copyToClipboard(SessionDetailStore.resumeCommand(for: s))
                        copiedResume = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedResume = false
                        }
                    } label: {
                        Label(copiedResume ? "Copied!" : "Copy resume", systemImage: copiedResume ? "checkmark" : "terminal")
                    }
                    .controlSize(.small)

                    if let srcPath = meta.sourcePath {
                        Button {
                            UIFormat.revealInFinder(path: srcPath)
                        } label: {
                            Label("Reveal source", systemImage: "doc.text.magnifyingglass")
                        }
                        .controlSize(.small)
                    }

                    if let dir = s.cwd ?? s.projectRoot, !dir.isEmpty {
                        Button {
                            UIFormat.openInTerminal(directory: dir)
                        } label: {
                            Label("Open in Terminal", systemImage: "apple.terminal")
                        }
                        .controlSize(.small)
                    }
                }
            }

            // Token & cost strip
            HStack(spacing: 14) {
                tokenStatPill("Total", UIFormat.tokens(s.totalTokens))
                tokenStatPill("In", UIFormat.tokens(s.inputTokens))
                tokenStatPill("Out", UIFormat.tokens(s.outputTokens))
                if s.cacheReadTokens > 0 {
                    tokenStatPill("Cache R", UIFormat.tokens(s.cacheReadTokens))
                }
                if s.cacheWriteTokens > 0 {
                    tokenStatPill("Cache W", UIFormat.tokens(s.cacheWriteTokens))
                }
                if s.reasoningTokens > 0 {
                    tokenStatPill("Reasoning", UIFormat.tokens(s.reasoningTokens))
                }

                Divider().frame(height: 12)

                HStack(spacing: 4) {
                    Text("Cost:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(meta.cost.formattedCompact)
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(meta.cost.isIncomplete ? .orange : .primary)
                    if let rep = s.costReportedUsd, rep > 0 {
                        Text(String(format: "(reported $%.2f)", rep))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Text("\(meta.totalEventCount) events · \(s.toolCallCount) tools\(s.toolErrorCount > 0 ? " · \(s.toolErrorCount) errors" : "")")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(s.toolErrorCount > 0 ? .red : .secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func tokenStatPill(_ label: String, _ value: String) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
        }
    }

    // MARK: - Toolbar Strip

    private func toolbarStrip(meta: SessionDetailMetadata) -> some View {
        HStack(spacing: 12) {
            Picker("Filter", selection: $vm.filterMode) {
                ForEach(ChatFilterMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 290)
            .onChange(of: vm.filterMode) { _, _ in
                vm.reloadFromStart(targetSeq: vm.highlightedSeq)
            }

            Toggle("Expand all thinking", isOn: $vm.expandAllThinking)
                .toggleStyle(.checkbox)
                .font(.caption)

            if meta.hasOffBranchEvents {
                Picker("Branch", selection: $vm.activeBranchOnly) {
                    Text("Active branch").tag(true)
                    Text("All branches").tag(false)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 200)
                .onChange(of: vm.activeBranchOnly) { _, _ in
                    vm.reloadFromStart(targetSeq: vm.highlightedSeq)
                }
            }

            Spacer()

            // Jump buttons
            HStack(spacing: 4) {
                Button {
                    vm.jumpToNextUserTurn(forward: false)
                } label: {
                    Image(systemName: "chevron.up")
                }
                .help("Previous user turn")
                Button {
                    vm.jumpToNextUserTurn(forward: true)
                } label: {
                    Label("User", systemImage: "chevron.down")
                }
                .help("Next user turn")

                if meta.minimap.contains(where: \.isError) {
                    Button {
                        vm.jumpToNextError(forward: true)
                    } label: {
                        Label("Next error", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }

                if vm.highlightedSeq != nil {
                    Button {
                        vm.jumpToSearchHit()
                    } label: {
                        Label("Search hit", systemImage: "magnifyingglass")
                    }
                }
            }
            .controlSize(.small)

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    vm.showSessionDrawer.toggle()
                }
            } label: {
                Label("Info", systemImage: "sidebar.right")
            }
            .controlSize(.small)
            .help("Toggle session metadata drawer")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Conversation Column

    private func conversationColumn(meta: SessionDetailMetadata) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    // Parent session banner if this is a subagent or continuation
                    if let parent = meta.parentSession {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.turn.up.left")
                                .foregroundStyle(.secondary)
                            Text("Child (\(meta.session.parentKind ?? "subagent")) of:")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button(parent.displayTitle) {
                                state.openChat(sessionKey: parent.key)
                            }
                            .buttonStyle(.link)
                            .font(.caption.weight(.medium))
                            Spacer()
                        }
                        .padding(8)
                        .background(.quaternary.opacity(0.5))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }

                    // Events list
                    ForEach(vm.events) { event in
                        EventTurnRow(
                            event: event,
                            isHighlighted: vm.highlightedSeq == event.seq,
                            expandAllThinking: vm.expandAllThinking,
                            isThinkingExpanded: vm.expandedThinkingIds.contains(event.id),
                            isToolExpanded: vm.expandedToolIds.contains(event.id),
                            isMetaExpanded: vm.expandedMetaIds.contains(event.id),
                            fullBody: vm.fullBodyByEventId[event.id],
                            isLoadingBody: vm.loadingBodyIds.contains(event.id),
                            rawJson: vm.rawJsonByEventId[event.id],
                            onToggleThinking: {
                                if vm.expandedThinkingIds.contains(event.id) {
                                    vm.expandedThinkingIds.remove(event.id)
                                } else {
                                    vm.expandedThinkingIds.insert(event.id)
                                }
                            },
                            onToggleTool: {
                                if vm.expandedToolIds.contains(event.id) {
                                    vm.expandedToolIds.remove(event.id)
                                } else {
                                    vm.expandedToolIds.insert(event.id)
                                    vm.ensureFullBodyLoaded(for: event)
                                }
                            },
                            onToggleMeta: {
                                if vm.expandedMetaIds.contains(event.id) {
                                    vm.expandedMetaIds.remove(event.id)
                                } else {
                                    vm.expandedMetaIds.insert(event.id)
                                    vm.ensureRawJsonLoaded(for: event)
                                }
                            },
                            onLoadFullBody: {
                                vm.ensureFullBodyLoaded(for: event)
                            }
                        )
                        .id(event.id)
                        .onAppear {
                            vm.loadNextPageIfNeeded(currentEvent: event)
                        }
                    }

                    if vm.hasMorePages {
                        HStack {
                            Spacer()
                            if vm.isLoading {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Button("Load more events (\(vm.events.count) of \(meta.minimap.count))") {
                                    vm.loadMore(count: 150)
                                }
                                .controlSize(.small)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 8)
                    }

                    // Inline collapsible sections for nested subagents & Hermes continuations
                    if !meta.childSessions.isEmpty {
                        RelatedSessionsSection(children: meta.childSessions) { childKey in
                            state.openChat(sessionKey: childKey)
                        }
                    }
                }
                .padding(16)
            }
            .onChange(of: vm.scrollTargetEventId, initial: true) { _, targetId in
                if let targetId {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(targetId, anchor: .center)
                    }
                    vm.scrollTargetEventId = nil
                }
            }
        }
    }

    // MARK: - Minimap Rail

    private func minimapRail(meta: SessionDetailMetadata) -> some View {
        let markers = meta.minimap
        return VStack(spacing: 4) {
            Text("\(markers.count)")
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.top, 6)

            GeometryReader { geo in
                let count = max(1, markers.count)
                let strideStep = max(1, count / max(1, Int(geo.size.height / 4)))
                let sampled = stride(from: 0, to: markers.count, by: strideStep).map { markers[$0] }

                VStack(spacing: 1) {
                    ForEach(sampled) { m in
                        let isHit = vm.highlightedSeq == m.seq
                        Rectangle()
                            .fill(minimapColor(for: m, isHit: isHit))
                            .frame(height: max(2, min(6, geo.size.height / CGFloat(max(1, sampled.count)) - 1)))
                            .clipShape(Capsule())
                            .onTapGesture {
                                vm.jumpTo(marker: m)
                            }
                            .help("seq #\(m.seq) · \(m.kind)\(m.isError ? " (error)" : "")")
                    }
                }
                .padding(.horizontal, 4)
            }
        }
        .frame(width: 24)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }

    private func minimapColor(for m: EventMinimapMarker, isHit: Bool) -> Color {
        if isHit { return .yellow }
        if m.isError { return .red }
        switch m.kind {
        case "user": return .accentColor
        case "assistant": return .green.opacity(0.65)
        case "thinking": return .purple.opacity(0.45)
        case "tool_call", "tool_result": return .secondary.opacity(0.4)
        default: return .secondary.opacity(0.2)
        }
    }

    // MARK: - Right-Side Session Metadata Drawer

    private func sessionMetadataDrawer(meta: SessionDetailMetadata) -> some View {
        let s = meta.session
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Session Metadata")
                        .font(.headline)
                    Spacer()
                    Button {
                        vm.showSessionDrawer = false
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                }

                Divider()

                Group {
                    metaRow("Key", s.key)
                    metaRow("Native ID", s.nativeId)
                    metaRow("Harness", "\(UIFormat.harnessDisplayName(s.harness)) \(s.harnessVersion ?? "")")
                    metaRow("Machine", s.machine)
                    if let profile = s.profile { metaRow("Profile", profile) }
                    if let model = s.model { metaRow("Model", model) }
                    if let cwd = s.cwd { metaRow("CWD", cwd) }
                    if let proj = s.projectRoot { metaRow("Project Root", proj) }
                    if let branch = s.gitBranch { metaRow("Git Branch", branch) }
                    if let src = meta.sourcePath { metaRow("Source File", src) }
                }

                if meta.cost.isIncomplete {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Unpriced Models")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text(meta.cost.unpricedModels.joined(separator: ", "))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                Divider()

                Text("meta_json")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                if let mj = s.metaJson, !mj.isEmpty {
                    Text(UIFormat.prettyJSON(mj))
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                } else {
                    Text("No meta_json recorded for this session.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(14)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func metaRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Single Event Turn Row

private struct EventTurnRow: View {
    let event: LightweightEvent
    let isHighlighted: Bool
    let expandAllThinking: Bool
    let isThinkingExpanded: Bool
    let isToolExpanded: Bool
    let isMetaExpanded: Bool
    let fullBody: String?
    let isLoadingBody: Bool
    let rawJson: String?

    let onToggleThinking: () -> Void
    let onToggleTool: () -> Void
    let onToggleMeta: () -> Void
    let onLoadFullBody: () -> Void

    private var displayedText: String {
        fullBody ?? event.text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch event.kind {
            case "user":
                userCard
            case "assistant":
                assistantCard
            case "thinking":
                thinkingBlock
            case "tool_call", "tool_result":
                toolPill
            default:
                systemOrMetaCard
            }

            if isMetaExpanded {
                turnMetadataDrawer
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isHighlighted ? Color.yellow : Color.clear, lineWidth: 2)
        )
        .opacity(event.onActiveBranch ? 1.0 : 0.6)
    }

    private var userCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            turnHeader(title: "User", icon: "person.fill", tint: .accentColor)
            RichTranscriptTextView(text: displayedText)
            largeBodyButtonIfNeeded
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor.opacity(0.22), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var assistantCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            turnHeader(title: event.model ?? "Assistant", icon: "sparkles", tint: .green)
            RichTranscriptTextView(text: displayedText)
            largeBodyButtonIfNeeded
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.08), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var thinkingBlock: some View {
        let expanded = expandAllThinking || isThinkingExpanded
        let approxTokens = max(1, displayedText.count / 4)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button(action: onToggleThinking) {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.caption2)
                        Image(systemName: "brain")
                            .font(.caption)
                        Text("Thinking · ~\(UIFormat.tokens(approxTokens)) tokens")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(.purple)
                }
                .buttonStyle(.plain)

                Spacer()
                metaToggleButton
            }

            if expanded {
                RichTranscriptTextView(text: displayedText)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                largeBodyButtonIfNeeded
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.purple.opacity(0.06))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.purple.opacity(0.2), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var toolPill: some View {
        let isCall = event.kind == "tool_call"
        let toolLabel = event.toolName ?? (isCall ? "tool_call" : "tool_result")
        let firstLine = event.text
            .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map { String($0.prefix(110)) } ?? ""

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button(action: onToggleTool) {
                    HStack(spacing: 6) {
                        Image(systemName: isToolExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2)
                        Image(systemName: isCall ? "wrench.and.screwdriver" : "arrow.turn.down.right")
                            .font(.caption)
                            .foregroundStyle(event.isError ? .red : .secondary)
                        Text(toolLabel)
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundStyle(event.isError ? .red : .primary)
                        if event.isError {
                            Text("ERROR")
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.red.opacity(0.18))
                                .foregroundStyle(.red)
                                .clipShape(Capsule())
                        }
                        if event.hasBodyZ {
                            Text(">64KB")
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.quaternary)
                                .clipShape(Capsule())
                        }
                        if !isToolExpanded && !firstLine.isEmpty {
                            Text(firstLine)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
                .buttonStyle(.plain)

                Spacer()
                if event.redactions > 0 {
                    redactionCountBadge
                }
                metaToggleButton
            }

            if isToolExpanded {
                if isLoadingBody {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Decompressing full payload...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        RichTranscriptTextView(text: displayedText, isMonospace: true)
                            .padding(8)
                    }
                    .frame(maxHeight: 360)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(event.isError ? Color.red.opacity(0.06) : Color.primary.opacity(0.03))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(event.isError ? Color.red.opacity(0.35) : Color.primary.opacity(0.1), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 7))
    }

    private var systemOrMetaCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            turnHeader(title: event.kind.uppercased(), icon: "gearshape", tint: .secondary)
            RichTranscriptTextView(text: displayedText, isMonospace: true)
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func turnHeader(title: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
            Text("#\(event.seq)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
            Text(Date(timeIntervalSince1970: TimeInterval(event.ts)).formatted(date: .omitted, time: .shortened))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
            if !event.onActiveBranch {
                Text("off-branch")
                    .font(.caption2)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.18))
                    .clipShape(Capsule())
            }
            Spacer()
            if event.redactions > 0 {
                redactionCountBadge
            }
            metaToggleButton
        }
    }

    private var redactionCountBadge: some View {
        Label("\(event.redactions) redacted", systemImage: "lock.shield.fill")
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Color.orange.opacity(0.16))
            .foregroundStyle(.orange)
            .clipShape(Capsule())
    }

    private var metaToggleButton: some View {
        Button(action: onToggleMeta) {
            Image(systemName: isMetaExpanded ? "info.circle.fill" : "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("Turn metadata & Raw redacted JSON")
    }

    @ViewBuilder
    private var largeBodyButtonIfNeeded: some View {
        if event.hasBodyZ && fullBody == nil {
            if isLoadingBody {
                ProgressView("Loading full >64KB payload...")
                    .controlSize(.small)
            } else {
                Button("Load full >64KB text") {
                    onLoadFullBody()
                }
                .controlSize(.small)
            }
        }
    }

    private var turnMetadataDrawer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Text("seq: \(event.seq)").font(.caption2.monospaced())
                Text("kind: \(event.kind)").font(.caption2.monospaced())
                if let nt = event.nativeType { Text("native: \(nt)").font(.caption2.monospaced()) }
                if let cid = event.callId { Text("call_id: \(cid)").font(.caption2.monospaced()) }
                Text("redactions: \(event.redactions)").font(.caption2.monospaced())
            }
            .foregroundStyle(.secondary)

            if let raw = rawJson {
                DisclosureGroup("Raw Redacted JSON") {
                    ScrollView {
                        RedactedAwareText(text: raw, font: .system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 220)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .font(.caption.weight(.medium))
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Inline Related Subagents & Continuations

private struct RelatedSessionsSection: View {
    let children: [SessionRecord]
    let onSelect: (String) -> Void
    @State private var isExpanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(children) { child in
                    Button {
                        onSelect(child.key)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: child.parentKind == "continuation" ? "arrow.right.circle" : "cpu")
                                .foregroundStyle(.secondary)
                            Text(child.parentKind?.capitalized ?? "Subagent")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.quaternary)
                                .clipShape(Capsule())
                            Text(child.displayTitle)
                                .font(.callout)
                                .lineLimit(1)
                            Spacer()
                            Text(UIFormat.tokens(child.totalTokens))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(8)
                        .background(Color(nsColor: .controlBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 6)
        } label: {
            Label("Subagents & Continuations (\(children.count))", systemImage: "point.3.connected.trianglepath.dotted")
                .font(.subheadline.weight(.semibold))
        }
        .padding(10)
        .background(Color.primary.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
