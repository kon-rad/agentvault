import Foundation
import GRDB

public final class VoiceInteractionStore: Sendable {
    private let db: VaultDatabase

    public init(db: VaultDatabase) {
        self.db = db
    }

    public func insert(_ record: VoiceInteractionRecord) throws {
        try db.dbPool.write { db in
            try record.insert(db)
        }
    }

    public func markUndone(id: String) throws {
        try db.dbPool.write { db in
            try db.execute(
                sql: "UPDATE voice_interactions SET execution_status = ? WHERE id = ?",
                arguments: [VoiceInteractionStatus.undone.rawValue, id]
            )
        }
    }

    public func recent(limit: Int = 50) throws -> [VoiceInteractionRecord] {
        try db.dbPool.read { db in
            try VoiceInteractionRecord
                .order(Column("created_at").desc)
                .limit(max(1, limit))
                .fetchAll(db)
        }
    }

    public func fetch(id: String) throws -> VoiceInteractionRecord? {
        try db.dbPool.read { db in
            try VoiceInteractionRecord.fetchOne(db, key: id)
        }
    }
}
