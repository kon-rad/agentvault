import Foundation
import GRDB
import XCTest
@testable import AgentVaultCore

final class EmbeddingSpaceTests: XCTestCase {
    private let session = SessionRecord(key: "s1", harness: "codex", machine: "mac", nativeId: "1",
                                        title: "Original title", projectRoot: "/tmp/project", startedAt: 100)
    private var event: EventRecord {
        EventRecord(id: 1, key: "first", sessionKey: session.key, seq: 470, ts: 123,
                    kind: "user", text: (0..<420).map { "word\($0)" }.joined(separator: " "))
    }

    private func vector(_ values: [Float], id: Int64, event: Int64 = 1,
                        model: String = "model", dims: Int? = nil) -> EventEmbeddingRecord {
        EventEmbeddingRecord(id: id, eventId: event, sessionKey: session.key, chunkIndex: Int(id),
                             contentHash: "hash\(id)", model: model, dims: dims ?? values.count,
                             vector: LocalEmbeddingClient.packFloat16(values), createdAt: 1)
    }

    func testGraphPersistenceInvalidationAndCorruptionRecovery() throws {
        let db = try VaultDatabase.inMemory()
        let store = EmbeddingSpaceStore(db: db)
        XCTAssertTrue(try store.overview().points.isEmpty)
        try db.dbPool.write { sql in
            try session.insert(sql)
            try event.insert(sql)
            try vector([1, 0, 0], id: 1).insert(sql)
            try vector([0, 1, 0], id: 2).insert(sql)
            try vector([1, 0, 0], id: 3, model: "other").insert(sql)
            try vector([.nan, 0, 0], id: 4).insert(sql)
            try vector([0, 0, 0], id: 5).insert(sql)
            try vector([1, 2], id: 6, dims: 3).insert(sql)
            try vector([], id: 7, dims: -1).insert(sql)
        }
        let initial = try store.overview()
        XCTAssertEqual(initial.points.map(\.id), [1, 2, 3])
        XCTAssertEqual(initial.invalidCount, 4)
        XCTAssertGreaterThan(initial.points[2].position.x, 1)
        XCTAssertEqual(try store.neighbors(id: 1).map(\.id), [2])
        XCTAssertEqual(try store.neighbors(id: 1).first?.score, 0)
        XCTAssertNil(try store.cosineScore(from: 1, to: 3), "Separate embedding models")
        XCTAssertNil(try store.cosineScore(from: 1, to: 4), "Malformed vector")
        XCTAssertNil(try store.cosineScore(from: 1, to: 999), "Missing passage")
        XCTAssertEqual(try store.cosineScore(from: 1, to: 2), 0)
        let reopened = EmbeddingSpaceStore(db: try VaultDatabase(path: db.path))
        XCTAssertEqual(try reopened.overview().points.map(\.position), initial.points.map(\.position))
        try db.dbPool.write { sql in
            try vector([1, 0, 0], id: 8).insert(sql)
            try sql.execute(sql: "UPDATE sessions SET title='Changed'")
        }
        _ = try reopened.overview()
        XCTAssertEqual(try store.neighbors(id: 1).map(\.id), [8, 2])
        XCTAssertEqual(try store.neighbors(id: 1).first?.score, 1)
        try db.dbPool.write { sql in
            try sql.execute(sql: "UPDATE event_embeddings SET vector=? WHERE id=8",
                            arguments: [LocalEmbeddingClient.packFloat16([-1,0,0])])
        }
        // The embedding ID and content hash still match; the bytes changed.
        XCTAssertEqual(try store.neighbors(id: 1).map(\.id), [2, 8])
        _ = try store.overview()
        XCTAssertEqual(try store.neighbors(id: 1).map(\.id), [2, 8])
        try db.dbPool.write { sql in try sql.execute(sql: "DELETE FROM passage_graph_points WHERE embedding_id=1") }
        let damaged = try reopened.overview()
        XCTAssertEqual(damaged.groupErrors.keys.first?.model, "model")
        XCTAssertEqual(damaged.points.map(\.id), [3])
        try reopened.rebuild(group: .init(model: "model", dims: 3))
        XCTAssertEqual(try reopened.overview().points.map(\.id), [1, 2, 3, 8])
        try db.dbPool.write { sql in try sql.execute(sql: "DELETE FROM event_embeddings WHERE id=2") }
        _ = try reopened.overview()
        XCTAssertEqual(try store.neighbors(id: 1).map(\.id), [8])
        try db.dbPool.write { sql in try sql.execute(sql: "DELETE FROM sessions") }
        XCTAssertNil(try store.detail(id: 1))
        XCTAssertTrue(try store.overview().points.isEmpty)
    }

    func testFilteredNeighborsRankAllEligiblePassagesBeforeLimiting() throws {
        let db = try VaultDatabase.inMemory()
        try db.dbPool.write { sql in
            try session.insert(sql)
            try event.insert(sql)
            for i in 1...18 {
                try vector([1,0], id: Int64(i)).insert(sql)
            }
            try SessionRecord(key: "s2", harness: "hermes", machine: "m", nativeId: "2", startedAt: 100).insert(sql)
            for (id,kind,values) in [(20, "tool_call", [0,1] as [Float]), (21, "user", [-1,0])] {
                try EventRecord(id: Int64(id), key: "e\(id)", sessionKey: "s2", seq: id, ts: 1,
                                kind: kind, text: "body").insert(sql)
                try EventEmbeddingRecord(id: Int64(id), eventId: Int64(id), sessionKey: "s2", chunkIndex: 0,
                    contentHash: "hash", model: "model", dims: 2, vector: LocalEmbeddingClient.packFloat16(values),
                    createdAt: 1, indexedText: "indexed payload \(id)").insert(sql)
            }
        }
        let store = EmbeddingSpaceStore(db: db)
        _ = try store.overview()
        XCTAssertEqual(try store.neighbors(id: 1).map(\.id), Array(2...16).map(Int64.init))
        XCTAssertEqual(try store.neighbors(id: 1, otherSessionsOnly: true).map(\.id), [20,21])
        let matches = try store.neighbors(id: 1, otherSessionsOnly: true, showTools: false, limit: 1)
        XCTAssertEqual(matches.map(\.id), [21])
        XCTAssertEqual(matches.first?.indexedText, "indexed payload 21")
        XCTAssertEqual(matches.first?.score, -1)
        XCTAssertEqual(try store.cosineScore(from: 1, to: 21), -1, "Compare across the top-k cutoff")
    }

    func testConcurrentFirstFitPublishesOneGraph() async throws {
        let db = try VaultDatabase.inMemory()
        let session = self.session, event = self.event, row = vector([1, 0, -1], id: 100)
        try await db.dbPool.write { sql in
            try session.insert(sql)
            try event.insert(sql)
            try row.insert(sql)
        }
        let store = EmbeddingSpaceStore(db: db)
        let coordinates = try await withThrowingTaskGroup(of: SIMD3<Float>.self) { group in
            for _ in 0..<8 {
                group.addTask { try XCTUnwrap(store.overview().points.first).position }
            }
            var coordinates = [SIMD3<Float>]()
            for try await position in group { coordinates.append(position) }
            return coordinates
        }
        XCTAssertEqual(coordinates, Array(repeating: .zero, count: 8))
        let count = try await db.dbPool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM passage_graph_points") }
        XCTAssertEqual(count, 1)
    }

    func testReplacingAcrossModelGroupsInvalidatesDisplacedGroup() throws {
        let db = try VaultDatabase.inMemory()
        let store = EmbeddingSpaceStore(db: db)
        try db.dbPool.write { sql in
            try session.insert(sql)
            try event.insert(sql)
            try vector([1,0], id: 1).insert(sql)
            try vector([0,1], id: 2).insert(sql)
        }
        _ = try store.overview()
        try db.dbPool.write { sql in
            try sql.execute(sql: """
                INSERT OR REPLACE INTO event_embeddings
                (id,event_id,session_key,chunk_index,content_hash,model,dims,vector,created_at)
                SELECT id,event_id,session_key,chunk_index,content_hash,'other',dims,vector,created_at
                FROM event_embeddings WHERE id=1
                """)
        }
        XCTAssertTrue(try store.neighbors(id: 2).isEmpty)
        let updated = try store.overview()
        XCTAssertTrue(updated.groupErrors.isEmpty)
        XCTAssertEqual(updated.points.map(\.id), [1,2])
        XCTAssertTrue(try store.neighbors(id: 2).isEmpty)
    }

    func testLegacyMigrationAndHashVerification() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("archive.sqlite").path
        let chunks = EmbeddingHygiene.prepare(event: event, session: session, model: "legacy")
        XCTAssertEqual(chunks.count, 2)
        do {
            let old = try DatabaseQueue(path: path)
            try VaultDatabase.migrator().migrate(old, upTo: "v4_repair_claude_code_null_raw_timestamps")
            try old.write { sql in
                try session.insert(sql)
                try event.insert(sql)
                try sql.execute(sql: """
                    INSERT INTO event_embeddings VALUES(17,1,'s1',1,?,'legacy',1,?,123)
                    """, arguments: [chunks[1].contentHash, LocalEmbeddingClient.packFloat16([1])])
            }
        }
        let db = try VaultDatabase(path: path)
        let store = EmbeddingSpaceStore(db: db)
        let selected = try XCTUnwrap(store.detail(id: 17))
        XCTAssertEqual(selected.indexedText, chunks[1].textForEmbedding)
        XCTAssertEqual(selected.timestamp, Date(timeIntervalSince1970: 123))
        XCTAssertEqual(selected.seq, 470)
        try db.dbPool.write { sql in try sql.execute(sql: "UPDATE sessions SET title='Renamed'") }
        XCTAssertNil(try store.detail(id: 17)?.indexedText)
        try db.dbPool.write { sql in
            try sql.execute(sql: "UPDATE events SET kind='tool_result', ts=0")
            try sql.execute(sql: "UPDATE event_embeddings SET indexed_text='stored tool string'")
        }
        XCTAssertEqual(try store.detail(id: 17)?.indexedText, "stored tool string")
        XCTAssertNil(try store.detail(id: 17)?.timestamp)
        XCTAssertTrue(try XCTUnwrap(store.overview().points.first).isTool)
    }

    private actor RecordingProvider: EmbeddingProvider {
        nonisolated let modelName = "recorder"
        var submitted = [String]()
        func embed(texts: [String]) async throws -> [[Float]] {
            submitted += texts
            return texts.map { _ in [1, 2, 3] }
        }
    }

    func testSyncStoresExactlyWhatWasSubmitted() async throws {
        let db = try VaultDatabase.inMemory()
        let session = self.session, event = self.event
        try await db.dbPool.write { sql in
            try session.insert(sql)
            try event.insert(sql)
        }
        let recorder = RecordingProvider()
        let engine = SyncEngine(db: db, adapters: [], embedder: recorder)
        let result = try await engine.embedPending(batchSize: 1)
        XCTAssertEqual(result.embedded, 2)
        try await db.dbPool.write { sql in try sql.execute(sql: "UPDATE sessions SET title='Renamed'") }
        let submitted = await recorder.submitted
        let store = EmbeddingSpaceStore(db: db)
        let payloads = try store.overview().points.compactMap { try store.detail(id: $0.id)?.indexedText }
        XCTAssertEqual(submitted, payloads)
    }
}
