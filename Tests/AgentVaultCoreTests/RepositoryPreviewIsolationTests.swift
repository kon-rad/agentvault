import XCTest
@testable import AgentVaultCore

private actor IsolationProbe {
    private var calls: [String] = []
    private var released = false
    func fetch(_ snapshot: RepositorySnapshot, _ path: String) async throws -> CompanionRepositoryFile {
        calls.append(path)
        while !released { try? await Task.sleep(for: .milliseconds(2)) }
        return try JSONDecoder().decode(CompanionRepositoryFile.self,
            from: Data("{\"preview\":{\"text\":\"ok\",\"truncated\":false}}".utf8))
    }
    func release() { released = true }
    func paths() -> [String] { calls }
}

final class RepositoryPreviewIsolationTests: XCTestCase {
    func testCancellationOfQueuedRequestsDoesNotStartNetworkAndReleasesPermit() async throws {
        let probe = IsolationProbe()
        let coordinator = RepositoryPreviewCoordinator(maxConcurrent: 1) { snapshot, path in
            try await probe.fetch(snapshot, path)
        }
        let source = RepositorySnapshot(sourceID: UUID(), entries: [
            RepositoryEntry(path: "first", kind: .file),
            RepositoryEntry(path: "queued", kind: .file),
            RepositoryEntry(path: "next", kind: .file)
        ])
        let first = Task { try await coordinator.preview(in: source, path: "first") }
        for _ in 0..<100 {
            if await probe.paths().contains("first") { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        let firstPaths = await probe.paths()
        XCTAssertEqual(firstPaths, ["first"])
        let queued = Task { try await coordinator.preview(in: source, path: "queued") }
        try await Task.sleep(for: .milliseconds(20))
        await coordinator.invalidate()
        await probe.release()
        do { _ = try await first.value; XCTFail("Invalidated result must be rejected") } catch { }
        do { _ = try await queued.value; XCTFail("Invalidated queued request must be rejected") } catch { }
        _ = try await coordinator.preview(in: source, path: "next")
        let paths = await probe.paths()
        XCTAssertEqual(paths, ["first", "next"])
    }

    func testRevisionAndSourceBothScopeCacheEvenWhenPathsAndDatesMatch() async throws {
        let probe = IsolationProbe()
        await probe.release()
        let coordinator = RepositoryPreviewCoordinator { snapshot, path in try await probe.fetch(snapshot, path) }
        let sourceID = UUID()
        let date = Date(timeIntervalSince1970: 1000)
        let entry = RepositoryEntry(path: "same.swift", kind: .file)
        let first = RepositorySnapshot(sourceID: sourceID, revision: "a", indexedAt: date, entries: [entry])
        let changedRevision = RepositorySnapshot(sourceID: sourceID, revision: "b", indexedAt: date, entries: [entry])
        let changedSource = RepositorySnapshot(sourceID: UUID(), revision: "b", indexedAt: date, entries: [entry])
        _ = try await coordinator.preview(in: first, path: entry.path)
        _ = try await coordinator.preview(in: first, path: entry.path)
        _ = try await coordinator.preview(in: changedRevision, path: entry.path)
        _ = try await coordinator.preview(in: changedSource, path: entry.path)
        let paths = await probe.paths()
        XCTAssertEqual(paths.count, 3)
    }

    func testRejectsFolderAndUnindexedPathBeforeNetwork() async throws {
        let probe = IsolationProbe()
        await probe.release()
        let coordinator = RepositoryPreviewCoordinator { snapshot, path in try await probe.fetch(snapshot, path) }
        let source = RepositorySnapshot(sourceID: UUID(), entries: [RepositoryEntry(path: "folder", kind: .folder)])
        for path in ["folder", "missing"] {
            do { _ = try await coordinator.preview(in: source, path: path); XCTFail("Invalid entry must fail") }
            catch { }
        }
        let paths = await probe.paths()
        XCTAssertTrue(paths.isEmpty)
    }
}
