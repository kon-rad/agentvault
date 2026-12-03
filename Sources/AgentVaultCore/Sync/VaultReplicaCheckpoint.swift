import Foundation
import CryptoKit
import GRDB

/// Cursor belongs to the replica itself, never to preferences that can outlive it.
/// Hashing the pairing token identifies the authenticated source without storing a credential.
public struct VaultReplicaCheckpoint: Equatable, Sendable {
    public let sinceTs: Int64
    public let graphRevision: Int64
    public let eventID: Int64?

    public init(sinceTs: Int64, graphRevision: Int64, eventID: Int64? = nil) {
        self.sinceTs = sinceTs
        self.graphRevision = graphRevision
        self.eventID = eventID
    }

    private static func sourceID(_ endpoint: VaultRemoteEndpoint) -> String {
        SHA256.hash(data: Data(endpoint.token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func load(from database: VaultDatabase, endpoint: VaultRemoteEndpoint) throws -> Self? {
        try database.dbPool.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT since_ts, graph_revision, event_id FROM replica_checkpoint
                WHERE singleton = 1 AND source_id = ? AND since_ts > 0
                """, arguments: [sourceID(endpoint)]) else { return nil }
            return Self(sinceTs: row["since_ts"], graphRevision: row["graph_revision"], eventID: row["event_id"])
        }
    }

    public func save(in database: VaultDatabase, endpoint: VaultRemoteEndpoint) throws {
        try database.dbPool.write { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO replica_checkpoint(singleton, source_id, since_ts, graph_revision, event_id)
                VALUES (1, ?, ?, ?, ?)
                """, arguments: [Self.sourceID(endpoint), sinceTs, graphRevision, eventID])
        }
    }

    /// Only a builder-created cursor (unbound source) may replace the fallback.
    static func snapshotCursor(in database: VaultDatabase) throws -> Self? {
        try database.dbPool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM replica_checkpoint WHERE singleton = 1 AND source_id = ''") else { return nil }
            return Self(sinceTs: row["since_ts"], graphRevision: row["graph_revision"], eventID: row["event_id"])
        }
    }

    public static func clear(in database: VaultDatabase) throws {
        try database.dbPool.write { try $0.execute(sql: "DELETE FROM replica_checkpoint") }
    }
}
