import XCTest
import GRDB
import AgentVaultCore
@testable import AgentVaultApp

final class EmbeddingRouteTests: XCTestCase {
    @MainActor
    func testOpenSessionRevealsArchivedSessionOutsideListLimitAndFilters() async throws {
        let db = try VaultDatabase.inMemory()
        try await db.dbPool.write { db in
            try db.execute(sql: """
                WITH RECURSIVE n(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM n WHERE i < 550)
                INSERT INTO sessions(key,harness,machine,native_id,started_at)
                SELECT 'session-'||i, CASE WHEN i=0 THEN 'codex' ELSE 'hermes' END, 'test', 'id-'||i, i FROM n
                """)
        }
        let state = AppState(database: db, automaticallySync: false)
        state.harnessFilter = "hermes"
        state.loadSessions()
        XCTAssertEqual(state.sessions.count, 500)
        XCTAssertFalse(state.sessions.contains { $0.key == "session-0" })
        state.openSession(sessionKey: "session-0")
        XCTAssertEqual(state.selectedTab, .list)
        XCTAssertEqual(state.selectedSessionKey, "session-0")
        XCTAssertEqual(state.revealedSessionKey, "session-0")
        XCTAssertEqual(state.sessions.first?.key, "session-0")
        state.loadSessions()
        XCTAssertEqual(state.sessions.first?.key, "session-0")
        state.closeSessionDetail()
        XCTAssertEqual(state.sessions.count, 500)
        XCTAssertEqual(state.harnessFilter, "hermes")
    }

    @MainActor
    func testTranscriptRouteLoadsAndSelectsExactLateOffBranchEvent() async throws {
        let db = try VaultDatabase.inMemory()
        try await db.dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO sessions(key,harness,machine,native_id,started_at)
                VALUES ('late','codex','test','late',0);
                WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i < 720)
                INSERT INTO events(key,session_key,seq,ts,kind,text,on_active_branch)
                SELECT 'e-'||i,'late',i,i,'tool_result','result',CASE WHEN i=680 THEN 0 ELSE 1 END FROM n
                """)
        }
        let state = AppState(database: db, automaticallySync: false)
        state.openChat(sessionKey: "late", scrollToSeq: 680)
        XCTAssertEqual(state.selectedTab, .chat)
        XCTAssertEqual(state.selectedSessionKey, "late")
        let chat = ChatViewModel(store: state.sessionDetailStore)
        chat.filterMode = .proseOnly
        chat.loadSession("late", targetSeq: state.pendingScrollSeq)
        let deadline = ContinuousClock.now + .seconds(5)
        while chat.isLoading && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let event = try XCTUnwrap(chat.events.first { $0.seq == 680 })
        XCTAssertFalse(event.onActiveBranch)
        XCTAssertEqual(chat.scrollTargetEventId, event.id)
        XCTAssertEqual(chat.highlightedSeq, event.seq)
    }
}
