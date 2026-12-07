import Foundation
import SwiftUI
import AgentVaultCore

/// Keep large snapshot reads/writes off the UI thread. A single actor orders publication
/// and deletion so removing a source cannot race an earlier in-flight save.
private actor SnapshotFiles {
    let store: RepositoryIndexStore
    init(directory: URL) { store = RepositoryIndexStore(directory: directory) }
    func load(_ id: UUID) throws -> RepositorySnapshot? { try store.loadSnapshot(for: id) }
    func save(_ snapshot: RepositorySnapshot) throws { try store.saveSnapshot(snapshot) }
    func remove(_ id: UUID) throws { try store.removeSnapshot(for: id) }
}

@MainActor
final class RepositoryWorkspace: ObservableObject {
    @Published private(set) var sources: [RepositorySource] = []
    @Published private(set) var selectedID: UUID?
    @Published private(set) var snapshot: RepositorySnapshot?
    @Published private(set) var scanning: Set<UUID> = []
    @Published private(set) var loading = false
    @Published var notice: String?
    @Published private(set) var failures: [UUID: String] = [:]
    private let catalog: RepositoryIndexStore
    private let files: SnapshotFiles
    private let preferenceKey: String
    private let githubIndex: @Sendable (RepositorySource) async throws -> RepositorySnapshot
    private var lookup: Task<Void, Never>?
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var catalogReadable = true

    init(directory: URL, githubIndex: @escaping @Sendable (RepositorySource) async throws -> RepositorySnapshot = GitHubRepository.index) {
        catalog = RepositoryIndexStore(directory: directory)
        files = SnapshotFiles(directory: directory)
        self.githubIndex = githubIndex
        preferenceKey = "code.selected." + directory.path
        do {
            sources = try catalog.loadSources()
            let saved = UserDefaults.standard.string(forKey: preferenceKey)
            select(sources.first { $0.id.uuidString == saved }?.id ?? sources.first?.id)
        } catch {
            catalogReadable = false
            notice = error.localizedDescription
        }
    }

    var selected: RepositorySource? { sources.first { $0.id == selectedID } }

    func select(_ id: UUID?) {
        lookup?.cancel()
        selectedID = id
        snapshot = nil
        loading = id != nil
        UserDefaults.standard.set(id?.uuidString, forKey: preferenceKey)
        guard let id else { return }
        lookup = Task {
            do {
                let cached = try await files.load(id)
                guard !Task.isCancelled else { return }
                snapshot = cached
            } catch {
                guard !Task.isCancelled else { return }
                failures[id] = error.localizedDescription
            }
            loading = false
        }
    }

    func add(_ source: RepositorySource) {
        if let existing = sources.first(where: { $0.kind == source.kind && $0.location == source.location }) {
            select(existing.id)
            return
        }
        guard update(sources + [source]) else { return }
        select(source.id)
        refresh(source)
    }

    func rename(_ source: RepositorySource, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let renamed = RepositorySource(id: source.id, name: name, kind: source.kind, location: source.location)
        _ = update(sources.map { $0.id == source.id ? renamed : $0 })
    }

    private func update(_ changed: [RepositorySource]) -> Bool {
        guard catalogReadable else {
            notice = "The repository catalog could not be read. Reopen Code after restoring the catalog."
            return false
        }
        do {
            try catalog.saveSources(changed)
            sources = changed
            return true
        } catch {
            notice = error.localizedDescription
            return false
        }
    }

    func remove(_ source: RepositorySource) {
        guard update(sources.filter { $0.id != source.id }) else { return }
        jobs[source.id]?.cancel()
        failures[source.id] = nil
        if selectedID == source.id { select(sources.first?.id) }
        Task {
            do { try await files.remove(source.id) }
            catch { notice = error.localizedDescription }
        }
    }

    func cancel(_ id: UUID) { jobs[id]?.cancel() }

    func refresh(_ source: RepositorySource) {
        guard jobs[source.id] == nil else { return }
        scanning.insert(source.id)
        failures[source.id] = nil
        jobs[source.id] = Task {
            defer {
                jobs[source.id] = nil
                scanning.remove(source.id)
            }
            do {
                let result: RepositorySnapshot
                switch source.kind {
                case .github: result = try await githubIndex(source)
                case .local:
                    let worker = Task.detached(priority: .utility) { try RepositoryIndex.scanLocal(source) }
                    result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                }
                try Task.checkCancellation()
                try await files.save(result)
                guard sources.contains(where: { $0.id == source.id }) else { return }
                if selectedID == source.id {
                    lookup?.cancel()
                    loading = false
                    snapshot = result
                }
            } catch {
                guard !Task.isCancelled else { return }
                failures[source.id] = error.localizedDescription
            }
        }
    }
}
