import XCTest
@testable import AgentVaultCore

private actor PreviewProbe {
    var active = 0
    var peak = 0
    var calls = 0
    var release = false
    var hold = false

    func fetch(_ snapshot: RepositorySnapshot, _ path: String) async throws -> CompanionRepositoryFile {
        active += 1
        calls += 1
        peak = max(peak, active)
        if hold {
            while !release { try? await Task.sleep(for: .milliseconds(2)) }
        } else {
            try? await Task.sleep(for: .milliseconds(10))
        }
        active -= 1
        return try JSONDecoder().decode(CompanionRepositoryFile.self,
            from: Data("{\"preview\":{\"text\":\"hello\",\"truncated\":false}}".utf8))
    }
    func metrics() -> (Int, Int) { (calls, peak) }
    func setHold() { hold = true }
    func unblock() { release = true }
}

final class RepositoryPreviewCoordinatorTests: XCTestCase {
    private func snapshot(_ count: Int = 1, id: UUID = UUID(), date: Date = Date()) -> RepositorySnapshot {
        RepositorySnapshot(sourceID: id, indexedAt: date,
                           entries: (0..<count).map { RepositoryEntry(path: "\($0).swift", kind: .file) })
    }

    func testDeduplicatesAndCachesByGeneration() async throws {
        let probe = PreviewProbe()
        let coordinator = RepositoryPreviewCoordinator { snapshot, path in try await probe.fetch(snapshot, path) }
        let first = snapshot()
        async let a = coordinator.preview(in: first, path: "0.swift")
        async let b = coordinator.preview(in: first, path: "0.swift")
        _ = try await (a, b)
        _ = try await coordinator.preview(in: first, path: "0.swift")
        var metrics = await probe.metrics()
        XCTAssertEqual(metrics.0, 1)
        let next = snapshot(id: first.sourceID, date: first.indexedAt.addingTimeInterval(1))
        _ = try await coordinator.preview(in: next, path: "0.swift")
        metrics = await probe.metrics()
        XCTAssertEqual(metrics.0, 2)
    }

    func testAtMostFourConcurrentRequests() async throws {
        let probe = PreviewProbe()
        let coordinator = RepositoryPreviewCoordinator { snapshot, path in try await probe.fetch(snapshot, path) }
        let source = snapshot(16)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<16 {
                group.addTask { _ = try await coordinator.preview(in: source, path: "\(index).swift") }
            }
            try await group.waitForAll()
        }
        let metrics = await probe.metrics()
        XCTAssertEqual(metrics.0, 16)
        XCTAssertLessThanOrEqual(metrics.1, 4)
    }

    func testCacheEvictsAndHonorsByteBudget() async throws {
        let probe = PreviewProbe()
        let coordinator = RepositoryPreviewCoordinator(maxEntries: 1, maxBytes: 5) { snapshot, path in
            try await probe.fetch(snapshot, path)
        }
        let source = snapshot(2)
        _ = try await coordinator.preview(in: source, path: "0.swift")
        _ = try await coordinator.preview(in: source, path: "1.swift")
        _ = try await coordinator.preview(in: source, path: "0.swift")
        let metrics = await probe.metrics()
        XCTAssertEqual(metrics.0, 3)
        let tooSmall = RepositoryPreviewCoordinator(maxBytes: 4) { snapshot, path in
            try await probe.fetch(snapshot, path)
        }
        _ = try await tooSmall.preview(in: source, path: "0.swift")
        _ = try await tooSmall.preview(in: source, path: "0.swift")
        let finalMetrics = await probe.metrics()
        XCTAssertEqual(finalMetrics.0, 5)
    }

    func testInvalidationRejectsLateUncooperativeResponse() async throws {
        let probe = PreviewProbe()
        await probe.setHold()
        let coordinator = RepositoryPreviewCoordinator { snapshot, path in try await probe.fetch(snapshot, path) }
        let source = snapshot()
        let task = Task { try await coordinator.preview(in: source, path: "0.swift") }
        while await probe.metrics().0 == 0 { try await Task.sleep(for: .milliseconds(2)) }
        await coordinator.invalidate()
        await probe.unblock()
        do {
            _ = try await task.value
            XCTFail("A late response must not be delivered")
        } catch is CancellationError { } catch { XCTFail("Unexpected error: \(error)") }
        _ = try await coordinator.preview(in: source, path: "0.swift")
        let metrics = await probe.metrics()
        XCTAssertEqual(metrics.0, 2)
    }
}
