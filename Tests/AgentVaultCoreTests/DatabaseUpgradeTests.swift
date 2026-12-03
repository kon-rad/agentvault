import GRDB
import XCTest
@testable import AgentVaultCore

final class DatabaseUpgradeTests: XCTestCase {
    func testEmbeddingReleaseReceivesMissingVoiceSchemaWithoutLosingSessions() throws {
        try verifyUpgrade(removing: "v7_voice_interactions", schema: "DROP TABLE voice_interactions")
    }

    func testVoicePreviewReceivesEmbeddingProgressWithoutLosingSessions() throws {
        try verifyUpgrade(removing: "v8_embedding_progress", schema: """
            DROP TRIGGER embedding_skip_input_changed;
            DROP TABLE embedding_skips;
            DROP TABLE embedding_legacy_review;
            DROP INDEX embedding_candidates;
            """)
    }

    func testReplicaCheckpointUpgradePreservesExistingArchive() throws {
        try verifyUpgrade(removing: "v9_replica_checkpoint", schema: """
            DROP TABLE replica_checkpoint;
            ALTER TABLE events DROP COLUMN timeline_text_length;
            """)
    }

    private func verifyUpgrade(removing identifier: String, schema: String) throws {
        let vault = try VaultDatabase.inMemory()
        try vault.dbPool.write { db in
            try SessionRecord(key: "preserved-session", harness: "codex", machine: "test",
                              nativeId: "preserved-session", title: "Keep this archive",
                              startedAt: 1).insert(db)
            // Recreate the schema/history of either independently shipped branch.
            try db.execute(sql: schema)
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = ?", arguments: [identifier])
        }

        try VaultDatabase.migrator().migrate(vault.dbPool)

        try vault.dbPool.read { db in
            XCTAssertTrue(try db.tableExists("voice_interactions"))
            XCTAssertTrue(try db.tableExists("embedding_skips"))
            XCTAssertTrue(try db.tableExists("embedding_legacy_review"))
            XCTAssertEqual(try SessionRecord.fetchOne(db, key: "preserved-session")?.title, "Keep this archive")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT identifier FROM grdb_migrations WHERE identifier = ?",
                                              arguments: [identifier]), identifier)
        }
    }
}
