import XCTest
import GRDB
@testable import AgentVaultCore
@testable import AgentVaultTimeline

@MainActor
final class SpatialTimelineTests: XCTestCase {
    func testDiscoveredHarnessesBecomeToggleableWithoutResettingExistingFilters() {
        let model = SpatialTimelineModel()
        model.enabledHarnesses.remove("codex")
        model.registerHarnesses(["codex", "custom-agent"])
        XCTAssertFalse(model.enabledHarnesses.contains("codex"))
        XCTAssertTrue(model.enabledHarnesses.contains("custom-agent"))
        model.enabledHarnesses.remove("custom-agent")
        model.registerHarnesses(["custom-agent"])
        XCTAssertFalse(model.enabledHarnesses.contains("custom-agent"))
        _ = model.apply(.resetFilters)
        XCTAssertTrue(model.enabledHarnesses.contains("custom-agent"))
    }

    func testTimelineCommandsAndUndoKeepDesktopPlaybackSemantics() {
        let model = SpatialTimelineModel(now: 10_000)
        XCTAssertTrue(model.apply(.setPreset(.min15)))
        XCTAssertEqual(model.playback.windowStart, 9100)
        XCTAssertFalse(model.apply(.playback(action: "play", speed: .x300)))
        XCTAssertTrue(model.playback.isPlaying)
        XCTAssertFalse(model.apply(.playback(action: "toggle", speed: nil)))
        XCTAssertFalse(model.playback.isPlaying)
        model.playback.seek(to: 9500)
        let before = model.capture()
        XCTAssertTrue(model.apply(.setCustomRange(startTs: 1, endTs: 100)))
        XCTAssertTrue(model.isCustomWindow)
        _ = model.apply(.setHarnesses(["codex"]))
        _ = model.apply(.setCategories([.error]))
        _ = model.apply(.setSubagents(false))
        model.restore(before)
        XCTAssertFalse(model.isCustomWindow)
        XCTAssertEqual(model.playback.preset, .min15)
        XCTAssertEqual(model.playback.playhead, 9500)
        XCTAssertEqual(model.playback.speed, .x300)
        XCTAssertTrue(model.includeSubagents)
        XCTAssertEqual(model.enabledCategories, Set(TimelineEventCategory.allCases))
        XCTAssertFalse(model.apply(.playback(action: "reset", speed: nil)))
        XCTAssertEqual(model.playback.playhead, 9100)
        XCTAssertFalse(model.playback.isPlaying)
    }

    func testExplicitTextPanelLoadKeepsNearestTwentyFourCompleteEvents() async throws {
        let database = try VaultDatabase.inMemory()
        try await database.dbPool.write { db in
            try SessionRecord(key: "many", harness: "codex", machine: "fixture", nativeId: "many",
                              startedAt: 1000, endedAt: 1100).insert(db)
            for sequence in 1...30 {
                try EventRecord(key: "event-\(sequence)", sessionKey: "many", seq: sequence,
                                ts: Int64(1000 + sequence), kind: "thinking",
                                text: String(repeating: "complete line\n", count: sequence)).insert(db)
            }
        }
        let timeline = SpatialTimelineModel(now: 1100)
        timeline.setCustomWindow(start: 1000, end: 1100)
        timeline.playback.seek(to: 1030)
        timeline.textViewEnabled = true
        await timeline.reload(db: database, harness: "all")
        await timeline.refreshTextPanels(db: database)
        XCTAssertEqual(timeline.textPanels.count, 24)
        XCTAssertEqual(timeline.textPanels.first?.seq, 30)
        XCTAssertEqual(timeline.textPanels.first?.text, String(repeating: "complete line\n", count: 30))
        timeline.enabledCategories = [.user]
        await timeline.refreshTextPanels(db: database)
        XCTAssertTrue(timeline.textPanels.isEmpty)
    }

    func testSourceAndThinReplicaUseIdenticalWindowSegmentationAndEventLengths() async throws {
        let source = try VaultDatabase.inMemory()
        let now = Int64(Date().timeIntervalSince1970)
        try await source.dbPool.write { db in
            try SessionRecord(key: "parent", harness: "codex", machine: "fixture", nativeId: "p",
                startedAt: now - 10_000, endedAt: now - 100).insert(db)
            try SessionRecord(key: "child", harness: "claude-code", machine: "fixture", nativeId: "c",
                parentKey: "parent", startedAt: now - 900, endedAt: now - 200).insert(db)
            for (index, key) in ["parent", "child"].enumerated() {
                try EventRecord(key: "u\(index)", sessionKey: key, seq: 1, ts: now - 800 + Int64(index),
                    kind: "user", text: String(repeating: "A", count: 1200)).insert(db)
                try EventRecord(key: "a\(index)", sessionKey: key, seq: 2, ts: now - 200 + Int64(index),
                    kind: "assistant", text: "Done").insert(db)
            }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("parity-\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try VaultThinSnapshotBuilder().buildThinSnapshot(from: source, to: url)
        let replica = try VaultDatabase(path: url.path)
        let desktop = TimelineStore(db: source)
        let spatial = SpatialTimelineModel(now: now)
        await spatial.reload(db: replica, harness: "all")
        XCTAssertNil(spatial.loadError)
        XCTAssertEqual(spatial.playback.preset, .hour6)
        XCTAssertEqual(spatial.playback.windowEnd, now - 199)
        let expected = try desktop.fetchSnapshot(start: spatial.playback.windowStart, end: spatial.playback.windowEnd)
        XCTAssertEqual(spatial.snapshot.sessions.map(\.id), expected.sessions.map(\.id))
        XCTAssertEqual(spatial.snapshot.sessions.map(\.events), expected.sessions.map(\.events))
        XCTAssertEqual(spatial.snapshot.tethers, expected.tethers)
        XCTAssertEqual(spatial.snapshot.totalEvents, 4)
        XCTAssertEqual(spatial.sparkline, try desktop.fetchDensitySparkline(start: spatial.playback.windowStart, end: spatial.playback.windowEnd))
        spatial.textViewEnabled = true
        await spatial.refreshTextPanels(db: replica)
        XCTAssertEqual(spatial.textPanels.count, 2)
        XCTAssertEqual(spatial.textViewStatus, "2 full-text events unavailable offline")
        XCTAssertTrue(spatial.textPanels.contains { $0.text == "Done" })
        spatial.textViewEnabled = false
        await spatial.refreshTextPanels(db: replica)
        XCTAssertTrue(spatial.textPanels.isEmpty)

        spatial.setCustomWindow(start: now - 1000, end: now)
        spatial.playback.normalizedPlayhead = 0.5
        spatial.playback.speed = .x300
        await spatial.reload(db: replica, harness: "all")
        // A sync refresh preserves the chosen range, playhead and speed.
        XCTAssertEqual(spatial.playback.windowStart, now - 1000)
        XCTAssertEqual(spatial.playback.windowEnd, now)
        XCTAssertEqual(spatial.playback.normalizedPlayhead, 0.5)
        XCTAssertEqual(spatial.playback.speed, .x300)
        XCTAssertEqual(spatial.visibleSnapshot.totalEvents, 4)
        spatial.enabledHarnesses = ["codex"]
        spatial.enabledCategories = [.user]
        XCTAssertEqual(spatial.visibleSnapshot.sessions.count, 1)
        XCTAssertEqual(spatial.visibleSnapshot.totalEvents, 1)
        spatial.includeSubagents = false
        await spatial.reload(db: replica, harness: "all")
        XCTAssertEqual(spatial.snapshot.sessions.map(\.key), ["parent"])
        XCTAssertTrue(spatial.snapshot.tethers.isEmpty)
    }
}
