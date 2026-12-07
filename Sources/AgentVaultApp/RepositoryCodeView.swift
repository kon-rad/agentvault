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
    @State private var showCode = false
    @State private var codePages: [String] = []
    @State private var codePage = 0
    @State private var codeError: String?
    @State private var loadedCodeIdentity: FullCodeIdentity?
    @State private var treePreviews: [String: String] = [:]
    @State private var treePreviewIdentity: TreePreviewIdentity?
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

    private var codeIdentity: FullCodeIdentity {
        FullCodeIdentity(source: workspace.selected?.id, indexedAt: workspace.snapshot?.indexedAt,
                         revision: workspace.snapshot?.revision, path: selection?.path, enabled: showCode)
    }

    private var selectedCode: String? {
        guard loadedCodeIdentity == codeIdentity, codePages.indices.contains(codePage) else { return nil }
        return codePages[codePage]
    }

    private var previewIdentity: TreePreviewIdentity {
        TreePreviewIdentity(source: workspace.selected?.id, indexedAt: workspace.snapshot?.indexedAt,
                            revision: workspace.snapshot?.revision,
                            enabled: showCode && visualization == Visualization.spiralTree.rawValue,
                            scope: selection.map { $0.kind == .folder ? $0.path : $0.parentPath } ?? "")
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
                        Button(source.kind == .github ? "Update GitHub" : "Refresh", systemImage: "arrow.clockwise") { workspace.refresh(source) }
                            .help(source.kind == .github ? "Fetch and index the latest default-branch commit" : "Refresh the repository index")
                    }
                    Spacer()
                    Toggle("Show code", isOn: $showCode).toggleStyle(.switch).controlSize(.small)
                        .help("Select a file to read every page of its code")
                    if showCode && loadedCodeIdentity == codeIdentity && codePages.count > 1 {
                        Button("Previous code page", systemImage: "chevron.left") { codePage = max(0, codePage - 1) }
                            .disabled(codePage == 0).labelStyle(.iconOnly)
                        Text("Code \(codePage + 1) / \(codePages.count)").font(.caption.monospacedDigit())
                        Button("Next code page", systemImage: "chevron.right") { codePage = min(codePages.count - 1, codePage + 1) }
                            .disabled(codePage >= codePages.count - 1).labelStyle(.iconOnly)
                    }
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
                if showCode, let codeError { Text(codeError).font(.caption).foregroundStyle(.secondary) }
                if let snapshot = workspace.snapshot {
                    HSplitView {
                        Group {
                            if visualization == Visualization.memoryPalace.rawValue {
                                RepositoryPalaceView(snapshot: snapshot, source: source, rootName: source.name,
                                                     selectedPath: selection?.path, spacing: $spacing, showCode: showCode,
                                                     selectedCode: selectedCode) { path in
                                    selection = snapshot.entries.first { $0.path == path }
                                }
                            } else {
                                RepositorySceneView(snapshot: snapshot, rootName: source.name, selectedPath: selection?.path,
                                                    spacing: $spacing, showCode: showCode,
                                                    selectedCode: selectedCode,
                                                    previews: treePreviewIdentity == previewIdentity ? treePreviews : [:]) { path in
                                    selection = snapshot.entries.first { $0.path == path }
                                }
                            }
                        }
                        .frame(minWidth: 320)
                        if let selection {
                            RepositoryInspector(source: source, snapshot: snapshot, entry: selection)
                                .id(FullCodeIdentity(source: snapshot.sourceID, indexedAt: snapshot.indexedAt,
                                                     revision: snapshot.revision, path: selection.path, enabled: true))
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
        .task(id: codeIdentity) {
            let identity = codeIdentity
            loadedCodeIdentity = nil
            codePages = []
            codePage = 0
            codeError = nil
            guard showCode, let source = workspace.selected, let snapshot = workspace.snapshot,
                  let path = selection?.path,
                  let entry = snapshot.entries.first(where: { $0.path == path && $0.kind == .file }) else { return }
            do {
                let text = try await RepositoryIndex.completeSource(entry, in: source, snapshot: snapshot)
                try Task.checkCancellation()
                let worker = Task.detached(priority: .userInitiated) { RepositoryCodePages(text).pages }
                let pages = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                codePages = pages
                loadedCodeIdentity = identity
            } catch {
                guard !Task.isCancelled else { return }
                codeError = "Full file unavailable: \(error.localizedDescription)"
            }
        }
        .task(id: previewIdentity) {
            let identity = previewIdentity
            treePreviewIdentity = nil
            treePreviews = [:]
            guard identity.enabled, let source = workspace.selected, let snapshot = workspace.snapshot else { return }
            let entries = Array(snapshot.entries.lazy.filter { $0.kind == .file && $0.parentPath == identity.scope }.prefix(16))
            var collected: [String: String] = [:]
            for start in stride(from: 0, to: entries.count, by: 4) {
                let batch = Array(entries[start..<min(start + 4, entries.count)])
                let results = await withTaskGroup(of: (String, String)?.self, returning: [(String, String)].self) { group in
                    for entry in batch {
                        group.addTask {
                            do {
                                let preview: RepositoryPreview
                                switch source.kind {
                                case .local: preview = try RepositoryIndex.previewLocal(entry, in: source)
                                case .github: preview = try await GitHubRepository.preview(source, snapshot: snapshot, entry: entry)
                                }
                                let pages = RepositoryCodePages(preview.text).pages
                                let notice = preview.truncated || pages.count > 1 ? "[Select file for full code]\n" : ""
                                return (entry.path, notice + pages[0])
                            } catch { return nil }
                        }
                    }
                    var values: [(String, String)] = []
                    for await value in group { if let value { values.append(value) } }
                    return values
                }
                guard !Task.isCancelled else { return }
                for (path, text) in results { collected[path] = text }
            }
            treePreviews = collected
            treePreviewIdentity = identity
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

private struct FullCodeIdentity: Hashable {
    let source: UUID?
    let indexedAt: Date?
    let revision: String?
    let path: String?
    let enabled: Bool
}

private struct TreePreviewIdentity: Hashable {
    let source: UUID?
    let indexedAt: Date?
    let revision: String?
    let enabled: Bool
    let scope: String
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
