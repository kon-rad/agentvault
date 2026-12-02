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

    func testBasisCompletionAndRoundTrip() throws {
        for samples: [[Float]] in [[[1]], [[1, 0], [-1, 0]], [[1, 0, 0], [0, 1, 0], [-1, 0, 0]]] {
            let fitted = try FrozenPCABasis.fit(samples)
            let saved = try FrozenPCABasis(encoded: fitted.encoded, dims: samples[0].count)
            XCTAssertEqual(fitted.axes, saved.axes)
            XCTAssertEqual(fitted.project(samples[0]), saved.project(samples[0]))
            XCTAssertEqual(fitted.axes[0][0], 1, accuracy: 1e-5)
            if samples.count == 1 { XCTAssertEqual(fitted.project(samples[0]), .zero) }
        }
    }

    func testFrozenPositionsAcrossChangesAndCorruptBasisRecovery() throws {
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
        XCTAssertEqual(initial.points[2].position, SIMD3<Float>(5, 0, 0))
        try db.dbPool.write { sql in
            try sql.execute(sql: "DELETE FROM event_embeddings WHERE id=2")
            try vector([0, 0, 1], id: 8).insert(sql)
            try sql.execute(sql: "UPDATE sessions SET title='Changed'")
        }
        let reopened = EmbeddingSpaceStore(db: try VaultDatabase(path: db.path))
        let after = try reopened.overview()
        XCTAssertEqual(after.points[0].position, initial.points[0].position)
        XCTAssertEqual(after.points[1].position, initial.points[2].position)
        try db.dbPool.write { sql in
            try sql.execute(sql: "UPDATE embedding_space_bases SET transform=X'00' WHERE model='model'")
        }
        let damaged = try reopened.overview()
        XCTAssertEqual(damaged.groupErrors.keys.first?.model, "model")
        XCTAssertEqual(damaged.points.map(\.id), [3])
        try reopened.rebuild(group: .init(model: "model", dims: 3))
        XCTAssertEqual(try reopened.overview().points.map(\.id), [1, 3, 8])
        try db.dbPool.write { sql in try sql.execute(sql: "DELETE FROM sessions") }
        XCTAssertNil(try store.detail(id: 1))
        XCTAssertTrue(try store.overview().points.isEmpty)
        XCTAssertEqual(try db.dbPool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM embedding_space_bases") }, 2)
    }

    func testConcurrentFirstFitPublishesOneBasis() async throws {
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
        let count = try await db.dbPool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM embedding_space_bases") }
        XCTAssertEqual(count, 1)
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
