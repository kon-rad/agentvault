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
    @State private var loadError: String?
    @State private var notice: String?
    @State private var rebuildGroup: EmbeddingSpaceGroup?
    @State private var selection: [Int64] = []
    @State private var selectedIndex = 0
    @State private var detail: EmbeddingSpaceDetail?
    @State private var detailError: String?
    @State private var detailRetry = 0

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

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                if let map, let visible {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(map.groups.map { "\($0.model) (\($0.dims)D)" }.joined(separator: "   •   "))
                            .font(.headline).textSelection(.enabled)
                        Text("\(countLabel(visible.points.count, "passage")) in \(countLabel(visible.sessionCount, "session"))")
                        if map.unembeddedSessions > 0 {
                            Text("\(countLabel(map.unembeddedSessions, "session")) without vectors")
                                .foregroundStyle(.secondary)
                        }
                    }.font(.caption)
                }
                Spacer()
                if loading { ProgressView().controlSize(.small).accessibilityLabel("Loading passages") }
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
                    if (map?.groups.count ?? 0) > 1 { Text("Distances apply within each model group.") }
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
                        Button("Rebuild projection…") { rebuildGroup = group }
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
                                    captions: (map?.groups.count ?? 0) > 1 ? visible?.captions ?? [] : [], selectedID: selectedID, handsEnabled: hands, onDisableHands: { hands = false },
                                    onSelect: { select($0); notice = nil })
                if let visible, visible.points.isEmpty {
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
        }
        .onExitCommand { select([]) }
        .onChange(of: showTools) { _, _ in
            revision &+= 1
            reconcileSelection(removedMessage: nil)
        }
        .task(id: MapRequest(sync: syncRevision, retry: retry)) { await load() }
        .task(id: PassageRequest(id: selectedID, revision: revision, retry: detailRetry)) { await loadDetail() }
        .alert("Rebuild this model’s projection?", isPresented: Binding(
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
                    Button { selectedIndex -= 1 } label: { Image(systemName: "chevron.left") }
                        .disabled(selectedIndex == 0).accessibilityLabel("Previous passage")
                    Text("\(selectedIndex + 1) of \(selection.count)").font(.caption.monospacedDigit())
                    Button { selectedIndex += 1 } label: { Image(systemName: "chevron.right") }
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
                }.frame(maxHeight: 220)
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

    private func countLabel(_ count: Int, _ noun: String) -> String {
        "\(count.formatted()) \(noun)\(count == 1 ? "" : "s")"
    }

    private func color(_ harness: String) -> Color {
        let rgb = TimelineHarnessPalette.rgb(for: harness)
        return Color(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))
    }

    private func select(_ ids: [Int64]) {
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
        selection = selection.filter { visible.ids.contains($0) }
        selectedIndex = selection.firstIndex(of: id) ?? 0
    }

    private func load() async {
        loading = true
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
        loading = false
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
