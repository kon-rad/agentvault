#if os(macOS)
import AgentVaultCore
import SwiftUI

struct VisiblePassages {
    let points: [EmbeddingCanvasPoint]
    let ids: Set<Int64>
    let sessionCount: Int
    let harnesses: [String]
    let captions: [EmbeddingGroupCaption]

    init(_ passages: [EmbeddingSpacePoint]) {
        points = passages.map { EmbeddingCanvasPoint(id: $0.id, position: $0.position, harness: $0.harness) }
        ids = Set(passages.map(\.id))
        sessionCount = Set(passages.map(\.sessionKey)).count
        harnesses = Set(passages.map(\.harness)).sorted()
        var bounds: [EmbeddingSpaceGroup: (min: SIMD3<Float>, max: SIMD3<Float>)] = [:]
        for passage in passages {
            let p = passage.position
            let previous = bounds[passage.group] ?? (p, p)
            bounds[passage.group] = (pointwiseMin(previous.min, p), pointwiseMax(previous.max, p))
        }
        captions = bounds.map { group, box in
            EmbeddingGroupCaption(title: "\(group.model) (\(group.dims)D)", center: (box.min + box.max) / 2)
        }.sorted { $0.center.x < $1.center.x }
    }
}

struct PassageMap {
    let all: VisiblePassages
    let withoutTools: VisiblePassages?
    let unembeddedSessions: Int
    let invalidCount: Int
    let groups: [EmbeddingSpaceGroup]
    let errors: [EmbeddingSpaceGroup: String]

    init(_ overview: EmbeddingSpaceOverview) {
        all = VisiblePassages(overview.points)
        withoutTools = overview.hasToolRows
            ? VisiblePassages(overview.points.filter { !$0.isTool }) : nil
        unembeddedSessions = overview.unembeddedSessions
        invalidCount = overview.invalidCount
        groups = Set(overview.points.map(\.group)).sorted { ($0.model, $0.dims) < ($1.model, $1.dims) }
        errors = overview.groupErrors
    }
}

private struct MapRequest: Equatable {
    let sync: Int
    let retry: Int
}

private struct PassageRequest: Equatable {
    let id: Int64?
    let revision: Int
    let retry: Int
}

private func readInBackground<T: Sendable>(_ read: @escaping @Sendable () throws -> T) async throws -> T {
    let worker = Task.detached(priority: .userInitiated, operation: read)
    return try await withTaskCancellationHandler {
        try await worker.value
    } onCancel: {
        worker.cancel()
    }
}

private struct NeighborRequest: Equatable {
    let passage: PassageRequest
    let otherSessionsOnly: Bool
    let showTools: Bool
}

private struct PairRequest: Equatable {
    let source: Int64
    let target: Int64
    let revision: Int
}

public struct EmbeddingSpacePageView: View {
    private let store: EmbeddingSpaceStore
    private let syncRevision: Int
    private let onOpenSession: (String) -> Void
    private let onOpenTranscript: (String, Int) -> Void

    @State private var map: PassageMap?
    @State private var revision = 0
    @State private var retry = 0
    @State private var fitRequest = 0
    @State private var showTools = true
    @State private var hands = false
    @State private var loading = true
    @State private var refreshPending = false
    @State private var refreshTaskID = 0
    @State private var loadError: String?
    @State private var notice: String?
    @State private var rebuildGroup: EmbeddingSpaceGroup?
    @State private var selection: [Int64] = []
    @State private var selectedIndex = 0
    @State private var detail: EmbeddingSpaceDetail?
    @State private var detailError: String?
    @State private var detailRetry = 0
    @State private var otherSessionsOnly = false
    @State private var neighborResult: (request: NeighborRequest, matches: [EmbeddingSpaceNeighbor])?
    @State private var neighborError: String?
    @State private var choosingComparison = false
    @State private var comparisonID: Int64?
    @State private var pairResult: (request: PairRequest, target: EmbeddingSpaceDetail, score: Float?)?
    @State private var pairError: String?

    public init(db: VaultDatabase, syncRevision: Int, onOpenSession: @escaping (String) -> Void,
                onOpenTranscript: @escaping (String, Int) -> Void) {
        self.store = EmbeddingSpaceStore(db: db)
        self.syncRevision = syncRevision
        self.onOpenSession = onOpenSession
        self.onOpenTranscript = onOpenTranscript
    }

    private var visible: VisiblePassages? {
        guard let map else { return nil }
        return showTools ? map.all : (map.withoutTools ?? map.all)
    }

    private var selectedID: Int64? {
        selection.indices.contains(selectedIndex) ? selection[selectedIndex] : nil
    }

    private var passageRequest: PassageRequest {
        PassageRequest(id: selectedID, revision: revision, retry: detailRetry)
    }

    private var neighborRequest: NeighborRequest {
        NeighborRequest(passage: passageRequest, otherSessionsOnly: otherSessionsOnly, showTools: showTools)
    }

    private var currentNeighbors: [EmbeddingSpaceNeighbor]? {
        guard let neighborResult, neighborResult.request == neighborRequest, let visible else { return nil }
        return neighborResult.matches.filter { visible.ids.contains($0.id) }
    }

    private var pairRequest: PairRequest? {
        guard let source = selectedID, let target = comparisonID else { return nil }
        return PairRequest(source: source, target: target, revision: revision)
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                if let map, let visible {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("UMAP similarity map").font(.headline)
                        Text(map.groups.map { "\($0.model) (\($0.dims)D)" }.joined(separator: "   •   "))
                            .textSelection(.enabled)
                        Text("\(countLabel(visible.points.count, "passage")) in \(countLabel(visible.sessionCount, "session"))")
                        if map.unembeddedSessions > 0 {
                            Text("\(countLabel(map.unembeddedSessions, "session")) without vectors")
                                .foregroundStyle(.secondary)
                        }
                    }.font(.caption)
                }
                Spacer()
                if loading { ProgressView("Preparing similarity map…").controlSize(.small) }
                VStack(alignment: .leading, spacing: 3) {
                    Toggle("Show tools", isOn: $showTools)
                        .disabled(map?.withoutTools == nil)
                    if let map, map.withoutTools == nil {
                        Text("No indexed tool passages").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 5) {
                    Text("Hands").accessibilityHidden(true)
                    Toggle("Hands", isOn: $hands)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .accessibilityLabel("Hands")
                        .disabled(!hands && visible?.points.isEmpty != false)
                }
                Button("Fit all") { fitRequest &+= 1 }.disabled(visible?.points.isEmpty != false)
            }
            .padding(.horizontal).padding(.vertical, 8)

            if let visible, !visible.harnesses.isEmpty {
                HStack(spacing: 14) {
                    ForEach(visible.harnesses, id: \.self) { harness in
                        Label {
                            Text(TimelineHarnessPalette.displayName(for: harness))
                        } icon: { Circle().fill(color(harness)).frame(width: 9, height: 9) }
                    }
                    Spacer()
                    if (map?.groups.count ?? 0) > 1 { Text("Each model group has its own layout.") }
                }
                .font(.caption).padding(.horizontal).padding(.bottom, 8)
            }
            if let loadError {
                HStack { Text(loadError); Button("Retry") { retry &+= 1 }; Spacer() }
                    .padding(.horizontal)
            }
            if let map {
                ForEach(map.errors.keys.sorted(by: { ($0.model, $0.dims) < ($1.model, $1.dims) }), id: \.self) { group in
                    HStack {
                        Text("\(group.model) (\(group.dims)D): \(map.errors[group] ?? "Projection unavailable")")
                        Button("Rebuild graph…") { rebuildGroup = group }
                        Spacer()
                    }.padding(.horizontal)
                }
                if map.invalidCount > 0 {
                    Text("\(countLabel(map.invalidCount, "invalid vector")) skipped")
                        .font(.caption).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
                }
            }
            if let notice {
                Text(notice).font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
            }
            Divider()
            ZStack(alignment: .topTrailing) {
                EmbeddingCanvasView(points: visible?.points ?? [], revision: revision, fitRequest: fitRequest,
                                    captions: (map?.groups.count ?? 0) > 1 ? visible?.captions ?? [] : [],
                                    selectedID: selectedID, neighborIDs: comparisonID == nil ? currentNeighbors?.map(\.id) ?? [] : [],
                                    comparedID: pairResult?.request == pairRequest && pairResult?.score != nil ? comparisonID : nil,
                                    handsEnabled: hands, onDisableHands: { hands = false }, onSelect: pick)
                if !loading, let visible, visible.points.isEmpty {
                    ContentUnavailableView("No visible passages", systemImage: "circle.dotted",
                        description: Text(map?.all.points.isEmpty == true ? "Sync an archive with embedded passages." : "Enable Show tools to see indexed tool passages."))
                    .allowsHitTesting(false)
                }
                if selectedID != nil {
                    passagePopover
                        .frame(width: 370)
                        .padding(14)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .shadow(radius: 8)
                        .padding(12)
                }
            }
            .anchorPreference(key: VisualizationBoundsPreference.self, value: .bounds) { $0 }
        }
        .onExitCommand {
            if choosingComparison || comparisonID != nil { endComparison() } else { select([]) }
        }
        .onChange(of: showTools) { _, _ in
            revision &+= 1
            reconcileSelection(removedMessage: nil)
        }
        .onChange(of: MapRequest(sync: syncRevision, retry: retry)) { _, _ in
            if loading { refreshPending = true } else { refreshTaskID &+= 1 }
        }
        .task(id: refreshTaskID) { await load() }
        .task(id: passageRequest) { await loadDetail() }
        .task(id: neighborRequest) { await loadNeighbors(neighborRequest) }
        .task(id: pairRequest) { await loadPair(pairRequest) }
        .alert("Rebuild this model’s similarity graph?", isPresented: Binding(
            get: { rebuildGroup != nil }, set: { if !$0 { rebuildGroup = nil } }
        ), presenting: rebuildGroup) { group in
            Button("Rebuild", role: .destructive) {
                Task {
                    do {
                        try await readInBackground { [store] in try store.rebuild(group: group) }
                        retry &+= 1
                    } catch { loadError = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { group in Text("Existing points for \(group.model) may move.") }
    }

    private var passagePopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if selection.count > 1 {
                    Button { endComparison(); selectedIndex -= 1 } label: { Image(systemName: "chevron.left") }
                        .disabled(selectedIndex == 0).accessibilityLabel("Previous passage")
                    Text("\(selectedIndex + 1) of \(selection.count)").font(.caption.monospacedDigit())
                    Button { endComparison(); selectedIndex += 1 } label: { Image(systemName: "chevron.right") }
                        .disabled(selectedIndex == selection.count - 1).accessibilityLabel("Next passage")
                }
                Spacer()
                Button { select([]) } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Close passage")
            }
            if let detail, detail.id == selectedID {
                Text(detail.title).font(.headline).lineLimit(2)
                HStack {
                    Circle().fill(color(detail.harness)).frame(width: 9, height: 9)
                    Text(TimelineHarnessPalette.displayName(for: detail.harness))
                    Text(detail.kind)
                }.font(.subheadline)
                Text(detail.timestamp.map {
                    $0.formatted(.dateTime.year().month().day().hour().minute().second().timeZone(.specificName(.short)))
                } ?? "Time unavailable").font(.caption).foregroundStyle(.secondary)
                Divider()
                ScrollView {
                    Text(verbatim: detail.indexedText ?? "Original indexed text unavailable")
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 150)
                Divider()
                if choosingComparison {
                    Text("Select a second dot to compare with this passage.").font(.callout)
                    Button("Cancel comparison", action: endComparison)
                } else if comparisonID != nil {
                    pairInspector
                } else {
                    PassageNeighborsView(matches: currentNeighbors, otherSessionsOnly: $otherSessionsOnly,
                                         showTools: showTools, onSelect: { select([$0]) }, error: neighborError,
                                         onRetry: { detailRetry &+= 1 })
                    Button("Compare with another passage…") { choosingComparison = true }
                }
                Divider()
                HStack {
                    Button("Open session") { onOpenSession(detail.sessionKey) }
                    Button("Show passage in transcript") { onOpenTranscript(detail.sessionKey, detail.seq) }
                }
            } else if let detailError {
                Text(detailError)
                Button("Retry") { detailRetry &+= 1 }
            } else { ProgressView("Loading passage…").controlSize(.small) }
        }
    }

    @ViewBuilder
    private var pairInspector: some View {
        Text("Passage comparison").font(.headline)
        if let pairResult, pairResult.request == pairRequest {
            Button(pairResult.target.title) { select([pairResult.target.id]) }
                .buttonStyle(.link)
            if let excerpt = PassageNeighborsView.excerpt(pairResult.target.indexedText) {
                Text(verbatim: excerpt).font(.caption).lineLimit(3)
            }
            if let score = pairResult.score {
                Text("Cosine similarity  \(score.formatted(.number.precision(.fractionLength(3))))")
                    .font(.subheadline.monospacedDigit())
            } else {
                Text("These passages need valid vectors from the same model and dimension to be compared.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else if let pairError {
            Text(pairError).font(.caption)
        } else {
            ProgressView("Comparing passages…").controlSize(.small)
        }
        Button("End comparison", action: endComparison)
    }

    private func pick(_ ids: [Int64]) {
        notice = nil
        if choosingComparison {
            guard let id = ids.first(where: { $0 != selectedID }) else { return }
            comparisonID = id
            choosingComparison = false
        } else {
            select(ids)
        }
    }

    private func endComparison() {
        choosingComparison = false
        comparisonID = nil
        pairResult = nil
        pairError = nil
    }

    private func countLabel(_ count: Int, _ noun: String) -> String {
        "\(count.formatted()) \(noun)\(count == 1 ? "" : "s")"
    }

    private func color(_ harness: String) -> Color {
        let rgb = TimelineHarnessPalette.rgb(for: harness)
        return Color(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))
    }

    private func select(_ ids: [Int64]) {
        endComparison()
        selection = ids
        selectedIndex = 0
        detailError = nil
        if ids.isEmpty { detail = nil }
    }

    private func reconcileSelection(removedMessage: String?) {
        guard let id = selectedID, let visible else { return }
        guard visible.ids.contains(id) else {
            select([])
            notice = removedMessage
            return
        }
        if let comparisonID, !visible.ids.contains(comparisonID) { endComparison() }
        selection = selection.filter { visible.ids.contains($0) }
        selectedIndex = selection.firstIndex(of: id) ?? 0
    }

    private func load() async {
        loading = true
        // Multiple syncs during a long first fit coalesce into one fresh read.
        // Keeping the SwiftUI task alive also keeps tab-exit cancellation intact.
        repeat {
            refreshPending = false
            loadError = nil
            do {
                let next = try await readInBackground { [store] in try PassageMap(store.overview()) }
                try Task.checkCancellation()
                map = next
                revision &+= 1
                reconcileSelection(removedMessage: "Passage no longer indexed.")
            } catch {
                guard !Task.isCancelled else { return }
                loadError = error.localizedDescription
            }
        } while refreshPending
        loading = false
    }

    private func loadNeighbors(_ request: NeighborRequest) async {
        neighborError = nil
        guard let id = request.passage.id else { neighborResult = nil; return }
        do {
            let matches = try await readInBackground { [store] in
                try store.neighbors(id: id, otherSessionsOnly: request.otherSessionsOnly, showTools: request.showTools)
            }
            try Task.checkCancellation()
            guard request == neighborRequest else { return }
            neighborResult = (request, matches)
        } catch {
            guard !Task.isCancelled, request == neighborRequest else { return }
            neighborError = error.localizedDescription
            neighborResult = nil
        }
    }

    private func loadPair(_ request: PairRequest?) async {
        pairError = nil
        guard let request else { return }
        do {
            let (target, score) = try await readInBackground { [store] in
                (try store.detail(id: request.target), try store.cosineScore(from: request.source, to: request.target))
            }
            try Task.checkCancellation()
            guard request == pairRequest else { return }
            if let target {
                pairResult = (request, target, score)
            } else {
                endComparison()
                notice = "Comparison passage no longer indexed."
                retry &+= 1
            }
        } catch {
            guard !Task.isCancelled, request == pairRequest else { return }
            pairError = error.localizedDescription
            pairResult = nil
        }
    }

    private func loadDetail() async {
        detailError = nil
        guard let id = selectedID else { return }
        do {
            let next = try await readInBackground { [store] in try store.detail(id: id) }
            try Task.checkCancellation()
            guard selectedID == id else { return }
            if let next {
                detail = next
            } else {
                select([])
                notice = "Passage no longer indexed."
                retry &+= 1
            }
        } catch {
            guard !Task.isCancelled, selectedID == id else { return }
            detail = nil
            detailError = error.localizedDescription
        }
    }
}
#endif
