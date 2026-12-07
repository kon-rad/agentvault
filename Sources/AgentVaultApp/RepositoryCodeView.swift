import AppKit
import SwiftUI
import AgentVaultCore

struct RepositoryCodeView: View {
    @ObservedObject var workspace: RepositoryWorkspace
    @State private var selection: RepositoryEntry?
    @State private var sheet: Editor?
    @State private var input = ""
    @State private var inputError: String?
    @State private var finding = false
    @State private var query = ""
    @State private var confirmingRemoval = false
    @AppStorage("repositoryVisualization") private var visualization = Visualization.spiralTree.rawValue
    @AppStorage("repositoryFolderSpacing") private var spacing = 1.0

    /// Every visualization draws the same indexed repository; add a case to add a view.
    private enum Visualization: String, CaseIterable, Identifiable {
        case spiralTree = "Spiral Tree"
        case memoryPalace = "Memory Palace"
        var id: String { rawValue }
        var icon: String { self == .spiralTree ? "point.3.connected.trianglepath.dotted" : "building.columns" }
    }

    private enum Editor: String, Identifiable {
        case github, rename
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if !workspace.sources.isEmpty {
                    Picker("Repository", selection: Binding(get: { workspace.selectedID }, set: { id in workspace.select(id) })) {
                        ForEach(workspace.sources, id: \.id) { source in
                            Text(source.name).tag(Optional(source.id))
                        }
                    }
                    .frame(maxWidth: 300)
                }
                Picker("Visualization", selection: $visualization) {
                    ForEach(Visualization.allCases) { Label($0.rawValue, systemImage: $0.icon).tag($0.rawValue) }
                }
                .help("Choose how the repository is drawn")
                .frame(maxWidth: 210)
                Menu {
                    Button("Local Folder…", action: addFolder)
                    Button("Public GitHub Repository…") { edit(.github) }
                } label: { Label("Add Repository", systemImage: "plus") }
                .fixedSize()
                if let source = workspace.selected {
                    Menu {
                        Button("Rename…") { edit(.rename) }
                        Button("Remove…", role: .destructive) { confirmingRemoval = true }
                    } label: { Label("Configure", systemImage: "gearshape") }
                    .fixedSize()
                    if workspace.scanning.contains(source.id) {
                        ProgressView().controlSize(.small)
                        Button("Cancel Indexing") { workspace.cancel(source.id) }
                    } else {
                        Button("Refresh", systemImage: "arrow.clockwise") { workspace.refresh(source) }
                    }
                    Spacer()
                    Button("Find Path", systemImage: "magnifyingglass") { query = ""; finding = true }
                        .disabled(workspace.snapshot == nil)
                        .popover(isPresented: $finding) { pathFinder }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            Divider()
            if let source = workspace.selected {
                if let message = workspace.failures[source.id] {
                    Text(message).foregroundStyle(.red).textSelection(.enabled).padding(6)
                }
                if let snapshot = workspace.snapshot {
                    HSplitView {
                        Group {
                            if visualization == Visualization.memoryPalace.rawValue {
                                RepositoryPalaceView(snapshot: snapshot, source: source, rootName: source.name,
                                                     selectedPath: selection?.path, spacing: $spacing) { path in
                                    selection = snapshot.entries.first { $0.path == path }
                                }
                            } else {
                                RepositorySceneView(snapshot: snapshot, rootName: source.name, selectedPath: selection?.path,
                                                    spacing: $spacing) { path in
                                    selection = snapshot.entries.first { $0.path == path }
                                }
                            }
                        }
                        .frame(minWidth: 320)
                        if let selection {
                            RepositoryInspector(source: source, snapshot: snapshot, entry: selection)
                                .id(selection.path)
                                .frame(minWidth: 240, idealWidth: 350, maxWidth: 640)
                        }
                    }
                    HStack {
                        Text(source.location).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("\(snapshot.entries.count.formatted()) entries")
                        Text("Indexed \(snapshot.indexedAt.formatted())")
                        Text(RepositoryRevisionDisplay.label(kind: source.kind, revision: snapshot.revision)).monospaced()
                    }
                    .font(.caption).foregroundStyle(.secondary).padding(8)
                } else if workspace.loading || workspace.scanning.contains(source.id) {
                    ProgressView("Loading repository index…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("No index yet", systemImage: "folder", description: Text("Choose Refresh to index this repository."))
                }
            } else {
                ContentUnavailableView("Add a repository", systemImage: "point.3.connected.trianglepath.dotted",
                                       description: Text("Choose a local folder or a public GitHub repository to explore its files in 3D."))
            }
        }
        .onChange(of: workspace.selectedID) { selection = nil; finding = false }
        .onChange(of: workspace.snapshot?.indexedAt) {
            if let path = selection?.path { selection = workspace.snapshot?.entries.first { $0.path == path } }
        }
        .sheet(item: $sheet) { editor in
            VStack(alignment: .leading, spacing: 14) {
                Text(editor == .github ? "Add Public GitHub Repository" : "Rename Repository").font(.headline)
                TextField(editor == .github ? "https://github.com/owner/repository" : "Display name", text: $input)
                    .onSubmit { submit(editor) }
                if let inputError { Text(inputError).foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("Cancel") { sheet = nil }.keyboardShortcut(.cancelAction)
                    Button(editor == .github ? "Add Repository" : "Save") { submit(editor) }
                        .keyboardShortcut(.defaultAction).disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(20).frame(width: 440)
        }
        .confirmationDialog("Remove this repository from Code?", isPresented: $confirmingRemoval) {
            if let source = workspace.selected {
                Button("Remove \(source.name)", role: .destructive) { workspace.remove(source) }
            }
        } message: { Text("This removes its saved index. The original files stay in place.") }
        .alert("Repository error", isPresented: Binding(get: { workspace.notice != nil }, set: { if !$0 { workspace.notice = nil } })) {
            Button("OK") { workspace.notice = nil }
        } message: { Text(workspace.notice ?? "") }
    }

    private var pathFinder: some View {
        VStack {
            TextField("Filter by relative path", text: $query)
            let matches = (workspace.snapshot?.entries ?? []).lazy.filter { query.isEmpty || $0.path.localizedCaseInsensitiveContains(query) }
            List(Array(matches.prefix(150)), id: \.path) { entry in
                Button { selection = entry; finding = false } label: {
                    Label(entry.path, systemImage: entry.kind == .folder ? "folder" : "doc")
                }.buttonStyle(.plain)
            }
        }.padding().frame(width: 440, height: 340)
    }

    private func edit(_ editor: Editor) {
        input = editor == .rename ? workspace.selected?.name ?? "" : ""
        inputError = nil
        sheet = editor
    }

    private func submit(_ editor: Editor) {
        do {
            let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return }
            if editor == .github { workspace.add(try GitHubRepository.source(url: value)) }
            else if let source = workspace.selected { workspace.rename(source, to: value) }
            sheet = nil
        } catch { inputError = error.localizedDescription }
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "Index Folder"
        guard panel.runModal() == .OK, let url = panel.url?.resolvingSymlinksInPath().standardizedFileURL else { return }
        workspace.add(RepositorySource(name: url.lastPathComponent, kind: .local, location: url.path))
    }
}

private struct RepositoryInspector: View {
    let source: RepositorySource
    let snapshot: RepositorySnapshot
    let entry: RepositoryEntry
    @State private var preview: RepositoryPreview?
    @State private var error: String?
    @State private var commitDate: Date?
    @State private var datePending = false
    @State private var dateError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(entry.name, systemImage: entry.kind == .folder ? "folder" : "doc").font(.headline)
            Text(entry.path).font(.caption).textSelection(.enabled)
            if let bytes = entry.byteCount { Text("\(bytes.formatted()) bytes") }
            if let count = entry.lineCount { Text("\(count.formatted()) \(count == 1 ? "line" : "lines")") }
            if source.kind == .local {
                Text("Last edited at index: " + (entry.modifiedAt?.formatted() ?? "Unavailable"))
            } else if entry.kind == .file {
                Text("Last commit: " + (commitDate?.formatted() ?? (datePending ? "Loading…" : "Unavailable")))
                if let dateError { Text(dateError).font(.caption).foregroundStyle(.secondary) }
            }
            if let issue = entry.issue { Text(issue).foregroundStyle(.secondary) }
            Divider()
            if entry.kind == .file {
                if let error { Text(error).foregroundStyle(.secondary) }
                else if let preview {
                    if preview.truncated { Text("Showing the beginning of this file").font(.caption).foregroundStyle(.secondary) }
                    if preview.text.isEmpty { Text("Empty file").foregroundStyle(.secondary) }
                    RepositoryFileText(text: preview.text)
                } else { ProgressView("Loading file…") }
            } else if entry.kind == .folder {
                Text("\(snapshot.entries.lazy.filter { $0.parentPath == entry.path }.count) direct entries")
            }
            Spacer(minLength: 0)
        }
        .padding().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: snapshot.indexedAt) {
            preview = nil; error = nil
            guard entry.kind == .file else { return }
            do {
                let result: RepositoryPreview
                if source.kind == .local {
                    result = try await Task.detached(priority: .userInitiated) { try RepositoryIndex.previewLocal(entry, in: source) }.value
                } else {
                    result = try await GitHubRepository.preview(source, snapshot: snapshot, entry: entry)
                }
                try Task.checkCancellation()
                preview = result
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .task(id: snapshot.indexedAt) {
            guard source.kind == .github, entry.kind == .file else { return }
            datePending = true; dateError = nil; commitDate = nil
            do {
                let date = try await GitHubRepository.lastEdit(source, snapshot: snapshot, entry: entry)
                try Task.checkCancellation()
                commitDate = date
            } catch {
                if !Task.isCancelled { dateError = error.localizedDescription }
            }
            if !Task.isCancelled { datePending = false }
        }
    }
}

/// AppKit lays out long documents lazily and keeps short previews at the top-left.
private struct RepositoryFileText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.isEditable = false
        editor.isSelectable = true
        editor.isRichText = false
        editor.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        editor.textContainerInset = NSSize(width: 4, height: 6)
        editor.setAccessibilityLabel("File contents")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView, editor.string != text else { return }
        editor.string = text
        editor.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }
}
