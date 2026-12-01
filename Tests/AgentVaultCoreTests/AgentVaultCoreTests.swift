import XCTest
@testable import AgentVaultCore

final class AgentVaultCoreTests: XCTestCase {
    func testRedactorMasksPlantedSecrets() {
        let redactor = Redactor(knownSecrets: ["super_secret_env_value_123"])
        let input = "Here is my key sk-ant-api03-abcdefghijklmnopqrstuvwxyz123456 and super_secret_env_value_123 and user@example.com"
        let result = redactor.redact(input)
        XCTAssertFalse(result.text.contains("sk-ant-api03"))
        XCTAssertFalse(result.text.contains("super_secret_env_value_123"))
        XCTAssertFalse(result.text.contains("user@example.com"))
        XCTAssertGreaterThanOrEqual(result.count, 3)
    }

    func testEmbeddingHygieneFiltersJunk() {
        let session = SessionRecord(
            key: "claude-code:mac:s1",
            harness: "claude-code",
            machine: "mac",
            nativeId: "s1",
            title: "Fix SQLite WAL",
            projectRoot: "/tmp/agentvault",
            startedAt: 1000
        )

        let toolEvent = EventRecord(key: "e1", sessionKey: session.key, seq: 0, ts: 1000, kind: "tool_result", text: "huge tool output")
        XCTAssertTrue(EmbeddingHygiene.prepare(event: toolEvent, session: session, model: "nomic-embed-text").isEmpty)

        let ackEvent = EventRecord(key: "e2", sessionKey: session.key, seq: 1, ts: 1001, kind: "user", text: "ok")
        XCTAssertTrue(EmbeddingHygiene.prepare(event: ackEvent, session: session, model: "nomic-embed-text").isEmpty)

        let slashEvent = EventRecord(key: "e3", sessionKey: session.key, seq: 2, ts: 1002, kind: "user", text: "/compact")
        XCTAssertTrue(EmbeddingHygiene.prepare(event: slashEvent, session: session, model: "nomic-embed-text").isEmpty)

        let goodEvent = EventRecord(
            key: "e4",
            sessionKey: session.key,
            seq: 3,
            ts: 1003,
            kind: "assistant",
            text: "We switched the SQLite database to WAL mode and enabled busy_timeout so concurrent reads never block."
        )
        let chunks = EmbeddingHygiene.prepare(event: goodEvent, session: session, model: "nomic-embed-text")
        XCTAssertEqual(chunks.count, 1)
        XCTAssertTrue(chunks[0].textForEmbedding.contains("Project: agentvault"))
    }

    func testDatabaseAndExactSearch() async throws {
        let db = try VaultDatabase.inMemory()
        let sess = SessionRecord(
            key: "agy:mac:test-1",
            harness: "agy",
            machine: "mac",
            nativeId: "test-1",
            title: "AgentVault Hybrid Search",
            projectRoot: "/tmp/agentvault",
            startedAt: 1000
        )
        let evt = EventRecord(
            key: "agy:mac:test-1:0",
            sessionKey: sess.key,
            seq: 0,
            ts: 1000,
            kind: "assistant",
            text: "Reciprocal rank fusion combines BM25 lexical hits with cosine similarity."
        )
        try await db.dbPool.write { database in
            try sess.save(database)
            try evt.insert(database)
        }

        let engine = HybridSearchEngine(db: db)
        let res = try await engine.search(query: "reciprocal rank fusion", mode: .exact)
        XCTAssertEqual(res.hits.count, 1)
        XCTAssertEqual(res.hits.first?.sessionKey, sess.key)
    }
}
