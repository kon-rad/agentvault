import XCTest
import GRDB
@testable import AgentVaultCore
@testable import AgentVaultTimeline

final class AgentVaultTimelineTests: XCTestCase {

    func testLanePackerExpandsCenterOutwardWithoutOverlaps() {
        let s1 = TimelineSession(key: "s1", harness: "claude-code", machine: "m4", title: "A", model: nil, parentKey: nil, startedAt: 1000, endedAt: 1200, eventCount: 5, toolErrorCount: 0, events: [])
        let s2 = TimelineSession(key: "s2", harness: "codex", machine: "m4", title: "B", model: nil, parentKey: nil, startedAt: 1050, endedAt: 1250, eventCount: 5, toolErrorCount: 0, events: [])
        let s3 = TimelineSession(key: "s3", harness: "hermes", machine: "m4", title: "C", model: nil, parentKey: nil, startedAt: 1100, endedAt: 1300, eventCount: 5, toolErrorCount: 0, events: [])
        let s4 = TimelineSession(key: "s4", harness: "agy", machine: "m4", title: "D", model: nil, parentKey: nil, startedAt: 1250, endedAt: 1400, eventCount: 5, toolErrorCount: 0, events: [])

        let packed = LanePacker.pack([s1, s2, s3, s4])
        let byKey = Dictionary(uniqueKeysWithValues: packed.sessions.map { ($0.key, $0) })

        XCTAssertEqual(byKey["s1"]?.laneIndex, 0)
        XCTAssertEqual(byKey["s2"]?.laneIndex, 1)
        XCTAssertEqual(byKey["s3"]?.laneIndex, -1)
        // s4 starts after s1 ends + 10s padding, so it reuses lane 0
        XCTAssertEqual(byKey["s4"]?.laneIndex, 0)
        XCTAssertTrue(packed.tethers.isEmpty)
    }

    func testLanePackerClustersSubagentAdjacentToParentWithTether() {
        let parent = TimelineSession(key: "p1", harness: "claude-code", machine: "m4", title: "Parent", model: nil, parentKey: nil, startedAt: 1000, endedAt: 1500, eventCount: 10, toolErrorCount: 0, events: [])
        let child = TimelineSession(key: "c1", harness: "claude-code", machine: "m4", title: "Subagent", model: nil, parentKey: "p1", startedAt: 1100, endedAt: 1300, eventCount: 4, toolErrorCount: 0, events: [])
        let other = TimelineSession(key: "o1", harness: "codex", machine: "m4", title: "Other", model: nil, parentKey: nil, startedAt: 1050, endedAt: 1400, eventCount: 6, toolErrorCount: 0, events: [])

        let packed = LanePacker.pack([parent, child, other])
        let byKey = Dictionary(uniqueKeysWithValues: packed.sessions.map { ($0.key, $0) })

        XCTAssertEqual(byKey["p1"]?.laneIndex, 0)
        XCTAssertEqual(byKey["c1"]?.laneIndex, 1)
        XCTAssertEqual(byKey["o1"]?.laneIndex, -1)
        XCTAssertEqual(packed.tethers.count, 1)
        XCTAssertEqual(packed.tethers[0].parentKey, "p1")
        XCTAssertEqual(packed.tethers[0].childKey, "c1")
        XCTAssertEqual(packed.tethers[0].spawnTs, 1100)
    }

    func testTimelineStoreWindowQueryAndEventClassification() throws {
        let db = try VaultDatabase.inMemory()
        try db.dbPool.write { conn in
            var s = SessionRecord(
                key: "sess-1",
                harness: HarnessKind.claudeCode.rawValue,
                machine: "m4",
                nativeId: "n1",
                title: "Build 3D Timeline",
                startedAt: 2000,
                endedAt: 2120,
                eventCount: 5,
                toolCallCount: 2,
                toolErrorCount: 1
            )
            try s.insert(conn)

            let events: [EventRecord] = [
                EventRecord(key: "e1", sessionKey: "sess-1", seq: 1, ts: 2005, kind: "user", text: "Build timeline"),
                EventRecord(key: "e2", sessionKey: "sess-1", seq: 2, ts: 2010, kind: "thinking", text: "Planning Metal shaders"),
                EventRecord(key: "e3", sessionKey: "sess-1", seq: 3, ts: 2015, kind: "tool_call", text: String(repeating: "swift test\n", count: 100), toolName: "Bash"),
                EventRecord(key: "e4", sessionKey: "sess-1", seq: 4, ts: 2020, kind: "tool_result", text: "compile error", toolName: "Bash", isError: 1),
                EventRecord(key: "e5", sessionKey: "sess-1", seq: 5, ts: 2030, kind: "assistant", text: "Fixed and built!")
            ]
            for var ev in events {
                try ev.insert(conn)
            }
        }

        let store = TimelineStore(db: db)
        let snap = try store.fetchSnapshot(start: 1990, end: 2200)
        XCTAssertEqual(snap.sessions.count, 1)
        XCTAssertEqual(snap.totalEvents, 5)
        // Session ribbon must start at first message (2005) and end at last message (2030), not sessions.started_at/ended_at (2000..2120)
        XCTAssertEqual(snap.sessions[0].startedAt, 2005)
        XCTAssertEqual(snap.sessions[0].endedAt, 2030)

        let cats = snap.sessions[0].events.map(\.category)
        XCTAssertEqual(cats, [.user, .thinking, .toolCall, .error, .assistant])

        let lines = try store.fetchTranscriptLines(sessionKey: "sess-1")
        XCTAssertEqual(lines.count, 5)
        XCTAssertEqual(lines[3].category, .error)
        XCTAssertEqual(lines[3].toolName, "Bash")
        let fullText = try store.fetchEventTexts(sessionKey: "sess-1", sequences: [3, 999])
        XCTAssertEqual(fullText[3], String(repeating: "swift test\n", count: 100))
        XCTAssertNil(fullText[999])
        try db.dbPool.write { sql in
            try sql.execute(sql: "UPDATE events SET timeline_text_length = 5000 WHERE session_key = ? AND seq = 3",
                            arguments: ["sess-1"])
        }
        XCTAssertNil(try store.fetchEventTexts(sessionKey: "sess-1", sequences: [3])[3])
    }

    @MainActor
    func testPlaybackTrueWallClockProgression() {
        let pb = TimelinePlayback(windowStart: 1000, windowEnd: 1100)
        pb.speed = .x10
        pb.play()
        let t0: CFAbsoluteTime = 10.0
        _ = pb.advanceFrame(now: t0)
        let after = pb.advanceFrame(now: t0 + 0.05) // 0.05s * 10x = 0.5s
        XCTAssertEqual(after, 1000.5, accuracy: 0.01)
    }
}
