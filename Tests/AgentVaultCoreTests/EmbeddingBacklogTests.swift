import Foundation
import GRDB
import XCTest
@testable import AgentVaultCore

private actor BacklogProvider: EmbeddingProvider {
    enum Fault { case unavailable, shortResponse, emptyVector, nonfinite, inconsistentDimensions }
    enum Unavailable: Error { case offline }

    nonisolated let modelName: String
    private let fault: Fault?
    private let failOnCall: Int
    private(set) var submissions: [[String]] = []

    init(model: String = "fixture", fault: Fault? = nil, failOnCall: Int = 1) {
        modelName = model
        self.fault = fault
        self.failOnCall = failOnCall
    }

    func embed(texts: [String]) async throws -> [[Float]] {
        submissions.append(texts)
        let vectors: [[Float]] = texts.map { _ in [1, 2] }
        guard submissions.count == failOnCall, let fault else { return vectors }
        switch fault {
        case .unavailable: throw Unavailable.offline
        case .shortResponse: return Array(vectors.dropLast())
        case .emptyVector: return texts.map { _ in [] }
        case .nonfinite: return texts.map { _ in [.nan, 1] }
        case .inconsistentDimensions: return vectors.dropLast() + [[1]]
        }
    }
}

final class EmbeddingBacklogTests: XCTestCase {
    private static let prose = "This passage describes how to preserve data through a migration."
    private static let longProse = (0..<470).map { "word\($0)" }.joined(separator: " ")

    private static func session(_ harness: String) -> SessionRecord {
        SessionRecord(key: harness, harness: harness, machine: "fixture", nativeId: harness, startedAt: 1)
    }

    private static func event(_ id: Int, harness: String = "codex", text: String) -> EventRecord {
        EventRecord(id: Int64(id), key: "event-\(id)", sessionKey: harness,
                    seq: id, ts: Int64(id), kind: "user", text: text)
    }

    func testDrainPassesSkippedPageAndRerunsOnlyChangedWork() async throws {
        let db = try VaultDatabase.inMemory()
        try await db.dbPool.write { sql in
            for harness in ["claude_code", "codex", "hermes"] { try Self.session(harness).insert(sql) }
            for id in 1...500 { try Self.event(id, harness: "claude_code", text: "OK").insert(sql) }
            try Self.event(501, text: Self.prose).insert(sql)
            try Self.event(502, harness: "hermes", text: Self.prose).insert(sql)
        }
        let provider = BacklogProvider()
        let engine = SyncEngine(db: db, adapters: [], embedder: provider)
        let run = try await engine.drainEmbeddings()
        XCTAssertEqual(run.examined, 502)
        XCTAssertEqual(run.pages, 2)
        XCTAssertEqual(run.skippedJunk, 500)
        XCTAssertEqual(run.embedded, 2)
        let snapshot = await provider.submissions
        let rows = try await db.dbPool.read { sql in
            try EventEmbeddingRecord.order(Column("event_id")).fetchAll(sql)
        }
        XCTAssertEqual(rows.map(\.sessionKey), ["codex", "hermes"])
        XCTAssertEqual(rows.compactMap(\.indexedText), snapshot.flatMap { $0 })

        let repeatRun = try await engine.drainEmbeddings()
        XCTAssertEqual(repeatRun.examined, 0)
        let afterRepeat = await provider.submissions
        XCTAssertEqual(afterRepeat, snapshot)

        try await db.dbPool.write { sql in
            try sql.execute(sql: "UPDATE events SET text = ? WHERE id = 1", arguments: [Self.prose])
        }
        let changed = try await engine.drainEmbeddings()
        XCTAssertEqual(changed.examined, 1)
        XCTAssertEqual(changed.embedded, 1)
        let ids = try await db.dbPool.read { sql in
            try Int.fetchAll(sql, sql: "SELECT event_id FROM event_embeddings ORDER BY event_id")
        }
        XCTAssertEqual(ids, [1, 501, 502])
    }

    func testFailedSecondBatchLeavesNoPartialEventAndRetriesBothPassages() async throws {
        let db = try VaultDatabase.inMemory()
        try await db.dbPool.write { sql in
            try Self.session("codex").insert(sql)
            try Self.event(1, text: Self.longProse).insert(sql)
        }
        let provider = BacklogProvider(fault: .unavailable, failOnCall: 2)
        let engine = SyncEngine(db: db, adapters: [], embedder: provider)
        let failed = try await engine.drainEmbeddings(batchSize: 1)
        XCTAssertTrue(failed.offline)
        let remaining = try await db.dbPool.read { try EventEmbeddingRecord.fetchCount($0) }
        XCTAssertEqual(remaining, 0)
        let retry = try await engine.drainEmbeddings(batchSize: 1)
        XCTAssertFalse(retry.offline)
        XCTAssertEqual(retry.embedded, 2)
        let calls = await provider.submissions
        XCTAssertEqual(calls.count, 4)
        XCTAssertEqual(Array(calls.prefix(2)), Array(calls.suffix(2)))
    }

    func testMalformedRepliesLeaveEventRetryable() async throws {
        for fault in [BacklogProvider.Fault.shortResponse, .emptyVector, .nonfinite, .inconsistentDimensions] {
            let db = try VaultDatabase.inMemory()
            try await db.dbPool.write { sql in
                try Self.session("codex").insert(sql)
                try Self.event(1, text: Self.longProse).insert(sql)
            }
            let engine = SyncEngine(db: db, adapters: [], embedder: BacklogProvider(fault: fault))
            let failed = try await engine.embedPending()
            XCTAssertTrue(failed.offline, "\(fault)")
            let count = try await db.dbPool.read { try EventEmbeddingRecord.fetchCount($0) }
            XCTAssertEqual(count, 0, "\(fault)")
            let retry = try await engine.embedPending()
            XCTAssertEqual(retry.embedded, 2, "\(fault)")
        }
    }

    func testConcurrentEditDuringProviderCallCannotPublishObsoleteText() async throws {
        actor EditingProvider: EmbeddingProvider {
            nonisolated let modelName = "fixture"
            let db: VaultDatabase
            let replacement: String
            var calls = 0

            init(_ db: VaultDatabase, replacement: String) {
                self.db = db
                self.replacement = replacement
            }

            func embed(texts: [String]) async throws -> [[Float]] {
                calls += 1
                if calls == 1 {
                    let replacement = self.replacement
                    try await db.dbPool.write { sql in
                        try sql.execute(sql: "UPDATE events SET text = ? WHERE id = 1", arguments: [replacement])
                    }
                }
                return texts.map { _ in [1, 2] }
            }
        }

        let db = try VaultDatabase.inMemory()
        let updated = "Index this replacement passage about a completely different subject."
        let provider = EditingProvider(db, replacement: updated)
        let engine = SyncEngine(db: db, adapters: [], embedder: provider)
        try await db.dbPool.write { sql in
            try Self.session("codex").insert(sql)
            try Self.event(1, text: Self.prose).insert(sql)
        }
        _ = try await engine.embedPending()
        let obsolete = try await db.dbPool.read { sql in
            try Int.fetchOne(sql, sql: "SELECT COUNT(*) FROM event_embeddings WHERE instr(indexed_text, ?) > 0",
                             arguments: [Self.prose])
        }
        XCTAssertEqual(obsolete, 0)
        _ = try await engine.drainEmbeddings()
        let rows = try await db.dbPool.read { try EventEmbeddingRecord.fetchAll($0) }
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.indexedText?.hasSuffix(updated), true)
    }

    func testMigrationBackfillsOnlyMissingChunksForMatchingModel() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("legacy.sqlite").path
        let session = Self.session("codex")
        let event = Self.event(1, text: Self.longProse)
        let expected = EmbeddingHygiene.prepare(event: event, session: session, model: "fixture")
        XCTAssertEqual(expected.count, 2)
        let original = LocalEmbeddingClient.packFloat16([5, 6])
        do {
            let old = try DatabaseQueue(path: path)
            try VaultDatabase.migrator().migrate(old, upTo: "v6_cosine_umap_graph")
            try await old.write { sql in
                try session.insert(sql)
                try event.insert(sql)
                for (id, model) in [(11, "fixture"), (12, "other")] {
                    let chunk = EmbeddingHygiene.prepare(event: event, session: session, model: model)[0]
                    try EventEmbeddingRecord(id: Int64(id), eventId: 1, sessionKey: session.key,
                                             chunkIndex: 0, contentHash: chunk.contentHash,
                                             model: model, dims: 2, vector: original, createdAt: 7).insert(sql)
                }
            }
        }
        let db = try VaultDatabase(path: path)
        let provider = BacklogProvider()
        let engine = SyncEngine(db: db, adapters: [], embedder: provider)
        let repaired = try await engine.drainEmbeddings()
        XCTAssertEqual(repaired.embedded, 1)
        let sent = await provider.submissions
        XCTAssertEqual(sent, [[expected[1].textForEmbedding]])
        let rows = try await db.dbPool.read { try EventEmbeddingRecord.order(Column("id")).fetchAll($0) }
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.prefix(2).compactMap(\.id), [11, 12])
        XCTAssertEqual(rows.prefix(2).map(\.vector), [original, original])
        XCTAssertEqual(rows.prefix(2).map(\.createdAt), [7, 7])
        let next = try await engine.drainEmbeddings()
        XCTAssertEqual(next.examined, 0)
    }
}
