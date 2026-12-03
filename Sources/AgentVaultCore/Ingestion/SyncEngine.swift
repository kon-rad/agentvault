import Foundation
import GRDB

public struct SyncProgress: Sendable {
    public let current: Int
    public let total: Int
    public let harness: String
    public let fileName: String
}

public struct SyncSummary: Sendable {
    public var sourcesScanned: Int = 0
    public var sessionsUpserted: Int = 0
    public var eventsInserted: Int = 0
    public var chunksEmbedded: Int = 0
    public var chunksSkippedJunk: Int = 0
    public var embeddingOffline: Bool = false
}

public final class SyncEngine: Sendable {
    private let db: VaultDatabase
    private let adapters: [any SourceAdapter]
    private let redactor: Redactor
    private let embedder: any EmbeddingProvider
    private let machineId: String

    public init(
        db: VaultDatabase,
        adapters: [any SourceAdapter] = [
            ClaudeCodeAdapter(),
            CodexAdapter(),
            HermesAdapter(),
            PiAgentAdapter(),
            AntigravityAdapter()
        ],
        redactor: Redactor = Redactor(),
        embedder: any EmbeddingProvider = LocalEmbeddingClient.forIndexing(),
        machineId: String = Host.current().localizedName ?? "mac"
    ) {
        self.db = db
        self.adapters = adapters
        self.redactor = redactor
        self.embedder = embedder
        self.machineId = machineId
    }

    public func sync(
        rebuild: Bool = false,
        embed: Bool = true,
        onProgress: (@Sendable (SyncProgress) -> Void)? = nil
    ) async throws -> SyncSummary {
        var summary = SyncSummary()
        let now = Int64(Date().timeIntervalSince1970)

        let allDiscovered: [(adapter: any SourceAdapter, source: DiscoveredSource)] = adapters.flatMap { adapter in
            adapter.discover().map { (adapter, $0) }
        }
        let total = allDiscovered.count

        for (idx, item) in allDiscovered.enumerated() {
            let adapter = item.adapter
            let src = item.source
            let name = URL(fileURLWithPath: src.path).lastPathComponent
            onProgress?(SyncProgress(current: idx + 1, total: total, harness: adapter.harness.rawValue, fileName: name))
            summary.sourcesScanned += 1
                let existingSource = try await db.dbPool.read { db in
                    try SourceRecord.filter(Column("path") == src.path).fetchOne(db)
                }

                let cursor: String
                if rebuild || existingSource == nil || existingSource?.fingerprint != src.fingerprint {
                    cursor = (existingSource?.fingerprint != src.fingerprint || rebuild) ? "0" : (existingSource?.cursor ?? "0")
                } else {
                    continue
                }

                let batch = try adapter.read(source: src, fromCursor: cursor, machineId: machineId, redactor: redactor)

                let (sessionsAdded, eventsAdded) = try await db.dbPool.write { db -> (Int, Int) in
                    var sAdded = 0
                    var eAdded = 0
                    var sourceRec = existingSource ?? SourceRecord(
                        harness: src.harness.rawValue,
                        path: src.path,
                        fingerprint: src.fingerprint,
                        cursor: batch.newCursor,
                        status: "ok",
                        lastIngestedAt: now
                    )
                    sourceRec.fingerprint = src.fingerprint
                    sourceRec.cursor = batch.newCursor
                    sourceRec.lastIngestedAt = now
                    try sourceRec.save(db)

                    for var sess in batch.sessions {
                        sess.sourceId = sourceRec.id
                        try sess.save(db)
                        sAdded += 1
                    }

                    for evt in batch.events {
                        let exists = try EventRecord.filter(Column("key") == evt.key).fetchOne(db) != nil
                        if !exists {
                            try evt.insert(db)
                            eAdded += 1
                        }
                    }

                    for u in batch.usage {
                        try u.save(db)
                    }
                    for l in batch.limitSnapshots {
                        try l.save(db)
                    }
                    for issue in batch.issues {
                        try db.execute(sql: """
                            INSERT INTO ingest_issues (harness, harness_version, kind, native_type, count, last_seen)
                            VALUES (?, ?, ?, ?, ?, ?)
                            ON CONFLICT(harness, harness_version, kind, native_type) DO UPDATE SET
                                count = ingest_issues.count + excluded.count,
                                last_seen = excluded.last_seen
                            """, arguments: [issue.harness, issue.harnessVersion, issue.kind, issue.nativeType, issue.count, issue.lastSeen])
                    }
                    return (sAdded, eAdded)
                }
                summary.sessionsUpserted += sessionsAdded
                summary.eventsInserted += eventsAdded
        }

        if embed {
            let embedResult = try await embedPending()
            summary.chunksEmbedded = embedResult.embedded
            summary.chunksSkippedJunk = embedResult.skippedJunk
            summary.embeddingOffline = embedResult.offline
        }

        return summary
    }

    /// Process at most one deterministic page after ingestion.
    public func embedPending(batchSize: Int = 32) async throws -> EmbeddingPassResult {
        try await EmbeddingWorker(db: db, provider: embedder).page(batchSize: batchSize)
    }

    public func drainEmbeddings(
        batchSize: Int = 32,
        onProgress: (@Sendable (EmbeddingPassResult) -> Void)? = nil
    ) async throws -> EmbeddingPassResult {
        var total = EmbeddingPassResult()
        let worker = EmbeddingWorker(db: db, provider: embedder)
        var cursor: Int64?
        while true {
            try Task.checkCancellation()
            let page = try await worker.page(batchSize: batchSize, after: cursor)
            if page.examined == 0 {
                // Recheck once from the beginning for work invalidated during this sweep.
                if cursor == nil { return total }
                cursor = nil
                continue
            }
            cursor = page.lastEventID
            total.embedded += page.embedded
            total.skippedJunk += page.skippedJunk
            total.examined += page.examined
            total.pages += page.pages
            total.offline = page.offline
            onProgress?(total)
            if page.offline { return total }
        }
    }
}
