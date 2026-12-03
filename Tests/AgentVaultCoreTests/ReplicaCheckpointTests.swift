import Foundation
import Testing
import GRDB
@testable import AgentVaultCore

@Suite("Replica resume and timeline history")
struct ReplicaCheckpointTests {
    @Test("A cursor survives a database reopen and belongs only to its authenticated Mac")
    func checkpointRestart() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("replica.sqlite").path
        let endpoint = VaultRemoteEndpoint(host: "first.local", token: "fixture-a")
        let checkpoint = VaultReplicaCheckpoint(sinceTs: 12345, graphRevision: 7, eventID: 42)
        let first = try VaultDatabase(path: path)
        #expect(try VaultReplicaCheckpoint.load(from: first, endpoint: endpoint) == nil)
        try checkpoint.save(in: first, endpoint: endpoint)
        try first.dbPool.close()
        let reopened = try VaultDatabase(path: path)
        #expect(try VaultReplicaCheckpoint.load(from: reopened, endpoint: endpoint) == checkpoint)
        // Address changes are allowed only with the same authenticated token.
        #expect(try VaultReplicaCheckpoint.load(from: reopened,
            endpoint: .init(host: "new.local", token: "fixture-a")) == checkpoint)
        #expect(try VaultReplicaCheckpoint.load(from: reopened,
            endpoint: .init(host: "first.local", token: "fixture-b")) == nil)
        let fresh = try VaultDatabase.inMemory()
        #expect(try VaultReplicaCheckpoint.load(from: fresh, endpoint: endpoint) == nil)
        try VaultReplicaCheckpoint.clear(in: reopened)
        #expect(try VaultReplicaCheckpoint.load(from: reopened, endpoint: endpoint) == nil)
    }

    @Test("Invalid downloads leave the existing replica usable; valid installs retain source cursors")
    func replicaInstallation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("replica.sqlite")
        let incoming = directory.appendingPathComponent("incoming.sqlite")
        let current = try VaultDatabase(path: destination.path)
        try current.dbPool.write { try SessionRecord(key: "keep", harness: "codex", machine: "fixture", nativeId: "k", startedAt: 1).insert($0) }
        try Data("invalid sqlite".utf8).write(to: incoming)
        let endpoint = VaultRemoteEndpoint(host: "fixture.local", token: "fixture")
        let fallback = VaultReplicaCheckpoint(sinceTs: 123, graphRevision: -1)
        #expect(throws: (any Error).self) {
            _ = try VaultReplicaInstaller.install(downloadedURL: incoming, at: destination,
                replacing: current, endpoint: endpoint, checkpoint: fallback)
        }
        #expect(try current.dbPool.read { try SessionRecord.fetchCount($0) } == 1)
        let source = try VaultDatabase.inMemory()
        _ = try VaultThinSnapshotBuilder().buildThinSnapshot(from: source, to: incoming)
        let installed = try VaultReplicaInstaller.install(downloadedURL: incoming, at: destination,
            replacing: current, endpoint: endpoint, checkpoint: fallback)
        let savedCheckpoint = try VaultReplicaCheckpoint.load(from: installed, endpoint: endpoint)
        let checkpoint = try #require(savedCheckpoint)
        #expect(checkpoint.sinceTs > 123)
        #expect(checkpoint.eventID == 0)
        #expect(try installed.dbPool.read { try SessionRecord.fetchCount($0) } == 0)
    }

    @Test("Pairing stores a validated durable Bonjour name and reads older payloads")
    func durablePairingHostname() throws {
        func payload(_ name: String?) -> VaultSyncPairingPayload {
            VaultSyncPairingPayload(host: "Fixture", tailscaleHost: nil, port: 8742,
                token: "fixture", shortCode: "123456", createdAt: 1, localHostname: name)
        }
        #expect(payload("Studio-Mac.local").preferredConnectionHost(fallback: "192.0.2.1") == "studio-mac.local")
        for name in [nil, "https://evil.example", "elsewhere.example", "bad name.local", "bad..local", "-bad.local"] {
            #expect(payload(name).preferredConnectionHost(fallback: "192.0.2.1") == "192.0.2.1")
        }
        let old = Data(#"{"host":"Fixture","port":8742,"token":"fixture","shortCode":"123456","createdAt":1}"#.utf8)
        let decoded = try JSONDecoder().decode(VaultSyncPairingPayload.self, from: old)
        #expect(decoded.localHostname == nil)
        #expect(decoded.preferredConnectionHost(fallback: "192.0.2.1") == "192.0.2.1")
    }

    @Test("Dense same-second timeline pages preserve all events and full text lengths")
    func denseTimelinePages() async throws {
        let source = try VaultDatabase.inMemory()
        let replica = try VaultDatabase.inMemory()
        try await source.dbPool.write { db in
            try SessionRecord(key: "s", harness: "codex", machine: "fixture", nativeId: "s", startedAt: 100).insert(db)
            for id in 1...7 {
                try EventRecord(id: Int64(id), key: "e\(id)", sessionKey: "s", seq: id, ts: 100,
                    kind: "assistant", text: String(repeating: "Z", count: 800)).insert(db)
            }
        }
        var after: Int64 = 0
        var pages = 0
        while true {
            let page = try VaultTimelinePage.read(from: source, start: 100, end: 100, afterID: after, limit: 3)
            #expect(page.events.count <= 3)
            #expect(page.events.allSatisfy { $0.text?.count == 200 })
            try await page.merge(into: replica)
            pages += 1
            guard let next = page.nextAfterID else { break }
            #expect(next > after)
            after = next
        }
        #expect(pages == 3)
        let counts = try await replica.dbPool.read { db in
            (try EventRecord.fetchCount(db), try Int.fetchOne(db, sql: "SELECT MIN(timeline_text_length) FROM events"))
        }
        #expect(counts.0 == 7)
        #expect(counts.1 == 800)
        // Fetching compact history never truncates a previously cached full transcript.
        try await replica.dbPool.write { try $0.execute(sql: "UPDATE events SET text = ? WHERE key = 'e1'", arguments: [String(repeating: "Z", count: 800)]) }
        let page = try VaultTimelinePage.read(from: source, start: 100, end: 100)
        try await page.merge(into: replica)
        #expect(try await replica.dbPool.read { try String.fetchOne($0, sql: "SELECT text FROM events WHERE key = 'e1'")?.count } == 800)
        // Branch changes are carried by a subsequent page, not left active forever.
        try await source.dbPool.write { try $0.execute(sql: "UPDATE events SET active = 0 WHERE key = 'e1'") }
        try await VaultTimelinePage.read(from: source, start: 100, end: 100).merge(into: replica)
        #expect(try await replica.dbPool.read { try Int.fetchOne($0, sql: "SELECT active FROM events WHERE key = 'e1'") } == 0)
    }
}
