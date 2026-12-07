import AgentVaultCore
import SwiftUI

/// Pairing owns the client. Replacing it creates a fresh tab, including its inspector.
struct VisionCodeTab: View {
    @ObservedObject var state: VisionAppState
    let client: VaultRemoteClient
    @State private var repositories: [CompanionRepository] = []
    @State private var sourceID: UUID?
    @State private var refresh = 0
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Code").font(.largeTitle.bold())
                Spacer()
                if !repositories.isEmpty {
                    Picker("Repository", selection: $sourceID) {
                        ForEach(repositories, id: \.id) { source in
                            Label(source.name, systemImage: source.kind == .github ? "network" : "folder")
                                .tag(Optional(source.id))
                        }
                    }
                    .pickerStyle(.menu)
                }
                Button { refresh += 1 } label: {
                    Label("Refresh repositories", systemImage: "arrow.clockwise")
                }.labelStyle(.iconOnly)
            }
            if let error, !repositories.isEmpty {
                Text("Refresh failed: \(error)").font(.caption).foregroundStyle(.secondary)
            }
            if loading && repositories.isEmpty {
                ProgressView("Reading repositories from Mac…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error, repositories.isEmpty {
                ContentUnavailableView("Couldn’t read repositories", systemImage: "macbook", description: Text(error))
            } else if let source = repositories.first(where: { $0.id == sourceID }) {
                VisionCodeRepository(state: state, client: client, source: source, refresh: refresh)
                    .id(source.id)
            } else {
                ContentUnavailableView("No repositories yet", systemImage: "folder",
                                       description: Text("Add a GitHub repository or local folder in Code on your Mac, then refresh here."))
            }
        }
        .padding(24)
        .task(id: refresh) {
            loading = repositories.isEmpty
            error = nil
            do {
                let catalog = try await client.codeRepositories()
                try Task.checkCancellation()
                repositories = catalog
                if !catalog.contains(where: { $0.id == sourceID }) { sourceID = catalog.first?.id }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }
}

private struct VisionCodeRepository: View {
    @ObservedObject var state: VisionAppState
    @StateObject private var room = RepositoryRoomSession()
    let client: VaultRemoteClient
    let source: CompanionRepository
    let refresh: Int
    @State private var snapshot: RepositorySnapshot?
    @State private var error: String?
    @State private var query = ""
    @State private var showFind = false

    var body: some View {
        Group {
            if let snapshot {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("\(snapshot.entries.count) entries · Indexed \(snapshot.indexedAt.formatted())")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Picker("Visualization", selection: $room.visualization) {
                            Text("Spiral Tree").tag("Spiral Tree")
                            Text("Memory Palace").tag("Memory Palace")
                        }.pickerStyle(.segmented)
                        HStack {
                            Text("Spacing")
                            Slider(value: $room.spacing, in: 0.5...4)
                                .frame(width: 140)
                        }.accessibilityLabel("Folder spacing")
                        Toggle("Show code", isOn: $room.showCode)
                            .help("Select a file to read every page of its code")
                        Button("Find path", systemImage: "magnifyingglass") { showFind = true }
                            .popover(isPresented: $showFind) { pathPicker(snapshot) }
                    }
                    if snapshot.entries.isEmpty {
                        ContentUnavailableView("Empty repository", systemImage: "folder")
                    } else {
                        HStack(spacing: 12) {
                            VisionRepositoryScene(scene: room.scene, snapshot: snapshot, rootName: source.name, selectedPath: room.selection, inRoom: state.isImmersiveOpen && state.activeSpatialScene == .code, isManipulating: room.isManipulating, visualization: room.visualization, spacing: room.spacing, showCode: room.showCode, client: client, scope: $room.scope, page: $room.page, codePage: $room.codePage, codePageCount: $room.codePageCount, codeError: $room.codeError) { room.selection = $0 }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            if !(state.isImmersiveOpen && state.activeSpatialScene == .code),
                               let path = room.selection, let entry = snapshot.entries.first(where: { $0.path == path }) {
                                VisionCodeInspector(client: client, snapshot: snapshot, entry: entry, kind: source.kind) { room.selection = nil }
                                    .id(InspectorIdentity(source: snapshot.sourceID, indexedAt: snapshot.indexedAt, revision: snapshot.revision, path: path))
                                    .frame(width: 300)
                            }
                        }
                    }
                    HStack {
                        Spacer()
                        Text(RepositoryRevisionDisplay.label(kind: source.kind, revision: snapshot.revision))
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
                if let error { Text("Refresh failed: \(error)").font(.caption).foregroundStyle(.secondary) }
            } else if let error {
                ContentUnavailableView("Index unavailable", systemImage: "folder.badge.questionmark", description: Text(error))
            } else {
                ProgressView("Loading repository index…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: refresh) {
            if snapshot == nil { state.codeRoom = nil }
            do {
                let result = try await client.codeSnapshot(for: source.id)
                try Task.checkCancellation()
                if let previous = snapshot,
                   (previous.sourceID != result.sourceID || previous.indexedAt != result.indexedAt || previous.revision != result.revision) {
                    if let selected = room.selection, !result.entries.contains(where: { $0.path == selected }) { room.selection = nil }
                    if !room.scope.isEmpty && !result.entries.contains(where: { $0.path == room.scope && $0.kind == .folder }) {
                        room.scope = ""
                        room.page = 0
                    }
                    let count = result.entries.lazy.filter { $0.parentPath == room.scope }.count
                    room.page = min(room.page, max(0, (count - 1) / RepositoryDirectoryPage.limit))
                }
                error = nil
                room.name = source.name
                room.client = client
                room.sourceKind = source.kind
                room.snapshot = result
                snapshot = result
                state.codeRoom = result.entries.isEmpty ? nil : room
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func pathPicker(_ snapshot: RepositorySnapshot) -> some View {
        VStack {
            TextField("Find file or folder", text: $query).textFieldStyle(.roundedBorder)
            List {
                ForEach(snapshot.entries.lazy.filter {
                    query.isEmpty || $0.path.localizedCaseInsensitiveContains(query)
                }.prefix(80).map { $0 }) { entry in
                    Button(entry.path) {
                        room.selection = entry.path
                        if !room.scene.focus(entry.path), let targetPage = room.scene.pageContaining(entry.path) {
                            room.scope = RepositoryDirectoryPage.parent(of: entry.path)
                            room.page = targetPage
                            room.scene.focusAfterLoad = entry.path
                        }
                        showFind = false
                    }
                }
            }
        }.padding().frame(width: 450, height: 440)
    }
}

private struct InspectorIdentity: Hashable {
    let source: UUID
    let indexedAt: Date
    let revision: String?
    let path: String
}

struct VisionCodeInspector: View {
    let client: VaultRemoteClient
    let snapshot: RepositorySnapshot
    let entry: RepositoryEntry
    let kind: RepositorySource.Kind
    let close: () -> Void
    @State private var file: CompanionRepositoryFile?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(entry.name).font(.headline)
                Spacer()
                Button("Close inspector", systemImage: "xmark", action: close).labelStyle(.iconOnly)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(entry.path).font(.caption.monospaced()).textSelection(.enabled)
                    Text(entry.kind.rawValue.capitalized)
                    if let size = entry.byteCount { Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
                    if let lines = entry.lineCount { Text("\(lines) lines") }
                    if let date = file?.modifiedAt ?? entry.modifiedAt {
                        LabeledContent(kind == .github ? "Last commit" : "Modified at index", value: date.formatted())
                    }
                    if let issue = entry.issue { Text(issue) }
                    if let error { Text(error) }
                    if let notice = file?.notice { Text(notice) }
                    if let preview = file?.preview {
                        Divider()
                        if preview.truncated { Text("Partial preview").font(.caption) }
                        Text(preview.text.isEmpty ? "Empty file" : preview.text)
                            .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    } else if entry.kind == .file && file == nil && error == nil {
                        ProgressView("Reading file…")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
        .glassBackgroundEffect()
        .task {
            guard entry.kind == .file else { return }
            do {
                let result = try await client.codeFile(in: snapshot, path: entry.path)
                try Task.checkCancellation()
                file = result
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }
}
