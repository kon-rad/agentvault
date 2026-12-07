import XCTest
import AgentVaultCore
@testable import AgentVaultApp

@MainActor
final class RepositoryWorkspaceTests: XCTestCase {
    func testGitHubSetupRefreshAndFailurePreservePublishedSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try GitHubRepository.source(url: "https://github.com/owner/project.git")
        let indexer = FixtureIndexer()
        let workspace = RepositoryWorkspace(directory: directory, githubIndex: { source in
            try await indexer.index(source)
        })
        workspace.add(source)
        try await waitUntil { !workspace.scanning.contains(source.id) }
        let first = try XCTUnwrap(workspace.snapshot)
        XCTAssertEqual(first.revision, "first-revision")
        XCTAssertEqual(try RepositoryIndexStore(directory: directory).loadSources(), [source])

        workspace.refresh(source)
        try await waitUntil { !workspace.scanning.contains(source.id) }
        let second = try XCTUnwrap(workspace.snapshot)
        XCTAssertEqual(second.revision, "second-revision")
        XCTAssertEqual(second.entries.map(\.path), ["second-revision"])
        XCTAssertEqual(try RepositoryIndexStore(directory: directory).loadSnapshot(for: source.id), second)

        workspace.refresh(source)
        try await waitUntil { !workspace.scanning.contains(source.id) }
        XCTAssertNotNil(workspace.failures[source.id])
        XCTAssertEqual(workspace.snapshot, second)
        XCTAssertEqual(try RepositoryIndexStore(directory: directory).loadSnapshot(for: source.id), second)
    }
    func testAddRenameRestoreRefreshAndRemove() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = base.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(".hidden.swift")
        try Data("first\nsecond".utf8).write(to: file)
        let directory = base.appendingPathComponent("index")
        let source = RepositorySource(name: "Fixture", kind: .local, location: folder.path)
        let initial = RepositoryWorkspace(directory: directory)
        initial.add(source)
        try await waitUntil { !initial.scanning.contains(source.id) }
        XCTAssertEqual(initial.snapshot?.entries.first?.lineCount, 2)
        initial.rename(source, to: "Example")
        let restored = RepositoryWorkspace(directory: directory)
        try await waitUntil { !restored.loading }
        XCTAssertEqual(restored.selected?.name, "Example")
        XCTAssertEqual(restored.snapshot?.sourceID, source.id)
        try Data("now one".utf8).write(to: file)
        restored.refresh(source)
        try await waitUntil { !restored.scanning.contains(source.id) }
        XCTAssertEqual(restored.snapshot?.entries.first?.lineCount, 1)
        restored.remove(source)
        let store = RepositoryIndexStore(directory: directory)
        try await waitUntil { try store.loadSnapshot(for: source.id) == nil }
        XCTAssertNil(restored.selected)
        XCTAssertTrue(try store.loadSources().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        let timeout = ContinuousClock.now + .seconds(5)
        while try !condition() {
            if ContinuousClock.now >= timeout { throw CocoaError(.userCancelled) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor FixtureIndexer {
    private var calls = 0
    func index(_ source: RepositorySource) throws -> RepositorySnapshot {
        calls += 1
        guard calls < 3 else { throw CocoaError(.fileReadUnknown) }
        let revision = calls == 1 ? "first-revision" : "second-revision"
        return RepositorySnapshot(sourceID: source.id, revision: revision,
                                  entries: [.init(path: revision, kind: .file)])
    }
}
