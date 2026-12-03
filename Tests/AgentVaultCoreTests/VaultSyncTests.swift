import Foundation
import Network
import Testing
import GRDB
@testable import AgentVaultCore

@Suite("Vision Pro Companion Sync (P1)")
struct VaultSyncTests {
    @Test("Voice translation is authenticated and runs on the paired Mac without exporting model credentials")
    func pairedVoiceTranslation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = VaultSyncServer(db: try VaultDatabase.inMemory(), config: .init(
            port: 0, tailscaleHost: nil, pairingFileURL: directory.appendingPathComponent("pairing.json"),
            snapshotCacheDirectory: directory, advertiseBonjour: false,
            voiceConfig: VoiceConfig(llmEndpoint: URL(string: "http://127.0.0.1:9/private-fixture")!, llmApiKey: "fixture-private-key", llmTimeoutSeconds: 1)))
        try server.start()
        defer { server.stop() }
        let context = VoiceContextSnapshot(activeTab: "timeline")
        let client = VaultRemoteClient(endpoint: .init(host: "127.0.0.1", tailscaleHost: nil,
            port: server.actualPort, token: server.pairingPayload.token))
        let result = try await client.translateVoice(transcript: "pause", context: context)
        do {
            _ = try await client.translateVoice(transcript: "Show only yesterday's error sessions", context: context)
            Issue.record("Unavailable model unexpectedly succeeded")
        } catch VaultRemoteClient.ClientError.serverError(let code, let message) {
            #expect(code == 502)
            #expect(message.contains("Mac voice model unavailable"))
            #expect(!message.contains("private-fixture"))
            #expect(!message.contains("fixture-private-key"))
        }
        #expect(result.usedFastPath)
        #expect(result.response.commands == [.timelinePlayback(action: "pause", speed: nil, autoSkipIdle: nil)])
        let unauthorized = VaultRemoteClient(endpoint: .init(host: "127.0.0.1", tailscaleHost: nil,
            port: server.actualPort, token: "invalid"))
        do {
            _ = try await unauthorized.translateVoice(transcript: "pause", context: context)
            Issue.record("Unauthenticated voice translation was accepted")
        } catch VaultRemoteClient.ClientError.unauthorized { }
        do {
            _ = try await client.translateVoice(transcript: String(repeating: "x", count: 8001), context: context)
            Issue.record("Oversized transcript was accepted")
        } catch VaultRemoteClient.ClientError.serverError(let code, _) { #expect(code == 400) }
    }

    @Test("A remote endpoint only contacts the configured Mac and explicit fallback")
    func endpointHasNoSharedMachineFallback() {
        let endpoint = VaultRemoteEndpoint(host: "studio.local", token: "test-token")
        #expect(endpoint.candidateBaseURLs().map(\.host) == ["studio.local"])
        let withFallback = VaultRemoteEndpoint(host: "studio.local", tailscaleHost: "studio.example.ts.net", token: "test-token")
        #expect(withFallback.candidateBaseURLs().map(\.host) == ["studio.local", "studio.example.ts.net"])
    }

    @Test("Local pairing errors explain LAN permission rather than requiring internet")
    func localPairingErrors() {
        let offline = VaultRemoteClient.connectionErrorDescription(URLError(.notConnectedToInternet), host: "example.local")
        #expect(offline.contains("Local Network"))
        #expect(offline.contains("example.local"))
        #expect(offline.contains("not required"))
        let timeout = VaultRemoteClient.connectionErrorDescription(URLError(.timedOut), host: "example.local")
        #expect(timeout.contains("Find Macs Again"))
        #expect(VaultDiscoveryStatus.localNetworkDenied.message.contains("Settings"))
    }

    @Test("Discovered IPv4 addresses remove interface suffixes that break HTTP URLs")
    func scopedIPv4Endpoint() throws {
        let discovered = DiscoveredVaultHost(name: "Fixture Mac", host: "192.0.2.42%en0", port: 8742)
        #expect(discovered.host == "192.0.2.42")
        let endpoint = VaultRemoteEndpoint(host: discovered.host, tailscaleHost: nil, token: "fixture")
        #expect(try #require(endpoint.candidateBaseURLs().first).host == "192.0.2.42")
    }

    @Test("IPv6 link-local pairing URLs retain their interface scope")
    func scopedIPv6Endpoint() throws {
        let endpoint = VaultRemoteEndpoint(host: "fe80::1234%en0", tailscaleHost: nil, token: "fixture")
        let url = try #require(endpoint.candidateBaseURLs().first)
        #expect(url.absoluteString.contains("fe80::1234%25en0"))
    }

    @Test("Bonjour discovers a reachable advertised Mac without Tailscale",
          .enabled(if: ProcessInfo.processInfo.environment["AGENTVAULT_TEST_BONJOUR"] == "1"))
    func liveBonjourDiscovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = VaultSyncServer(db: try VaultDatabase.inMemory(), config: .init(
            port: 0, tailscaleHost: nil,
            pairingFileURL: directory.appendingPathComponent("pairing.json"),
            snapshotCacheDirectory: directory, advertiseBonjour: true
        ))
        try server.start()
        defer { server.stop() }
        let (updates, continuation) = AsyncStream<[DiscoveredVaultHost]>.makeStream()
        let browser = VaultBonjourBrowser { continuation.yield($0) }
        browser.start()
        defer { browser.stop(); continuation.finish() }
        let port = server.actualPort
        let discovered = try await withThrowingTaskGroup(of: DiscoveredVaultHost.self) { group in
            group.addTask {
                for await hosts in updates {
                    if let host = hosts.first(where: { $0.port == port }) { return host }
                }
                throw URLError(.cannotFindHost)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(12))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            return try await #require(group.next())
        }
        let paired = try await VaultRemoteClient.pair(host: discovered.host, port: discovered.port, code: server.pairingPayload.shortCode)
        #expect(paired.token == server.pairingPayload.token)
        do {
            _ = try await VaultRemoteClient.pair(host: discovered.host, port: discovered.port, code: "invalid")
            Issue.record("An invalid pairing code was accepted")
        } catch VaultRemoteClient.ClientError.invalidPairingCode {
            // Expected: report code rejection separately from connectivity.
        }
    }

    @Test("A valid size header for a real 516.5 MiB replica reaches decompression")
    func largeReplicaHeader() {
        var size = UInt64(541_589_504).littleEndian
        let header = withUnsafeBytes(of: &size) { Data($0) }
        // Missing compressed data must fail decoding, not reject a supported size.
        #expect(throws: VaultSyncCompression.CompressionError.decompressionFailed) {
            _ = try VaultSyncCompression.decompress(header)
        }
    }

    @Test("Oversized and overflowing replica sizes are rejected before allocation")
    func oversizedReplicaHeaders() throws {
        for value in [VaultSyncCompression.maxUncompressedBytes + 1, UInt64.max] {
            var size = value.littleEndian
            let header = withUnsafeBytes(of: &size) { Data($0) }
            #expect(throws: VaultSyncCompression.CompressionError.payloadTooLarge(value)) {
                _ = try VaultSyncCompression.decompress(header)
            }
        }
        #expect(throws: VaultSyncCompression.CompressionError.invalidHeader) {
            _ = try VaultSyncCompression.decompress(Data([1, 2, 3]))
        }
        #expect(throws: VaultSyncCompression.CompressionError.invalidHeader) {
            _ = try VaultSyncCompression.decompress(Data(repeating: 0, count: 9))
        }
        #expect(try VaultSyncCompression.decompress(Data(repeating: 0, count: 8)).isEmpty)
    }

    @Test("LZFSE compression round-trips binary payloads cleanly")
    func compressionRoundTrip() throws {
        let sample = Data(String(repeating: "AgentVault spatial timeline data 1234567890\n", count: 500).utf8)
        let compressed = try VaultSyncCompression.compress(sample)
        #expect(compressed.count < sample.count)
        let restored = try VaultSyncCompression.decompress(compressed)
        #expect(restored == sample)
    }

    @Test("Thin snapshot builder strips raw_json/body_z/vectors while preserving sessions, usage, and embedding graph")
    func thinSnapshotBuilderStripsBloat() throws {
        let source = try VaultDatabase.inMemory()
        let now = Int64(Date().timeIntervalSince1970)
        let oldTs = now - 60 * 86_400

        try source.dbPool.write { db in
            let s1 = SessionRecord(
                key: "claude-code:m1max:s1",
                harness: "claude-code",
                machine: "m1max",
                nativeId: "s1",
                title: "Recent Vision Pro Session",
                startedAt: now - 3600,
                endedAt: now - 100,
                eventCount: 2,
                inputTokens: 1200,
                outputTokens: 800
            )
            try s1.insert(db)

            let longText = String(repeating: "A", count: 5000)
            let eRecent = EventRecord(
                id: 10,
                key: "e-recent",
                sessionKey: s1.key,
                seq: 1,
                ts: now - 1800,
                kind: "user",
                text: longText,
                bodyZ: Data(repeating: 7, count: 1024),
                rawJson: "{\"huge\": \"\(longText)\"}"
            )
            try eRecent.insert(db)

            let eOldUnreferenced = EventRecord(
                id: 11,
                key: "e-old-unreferenced",
                sessionKey: s1.key,
                seq: 2,
                ts: oldTs,
                kind: "assistant",
                text: "old unreferenced event",
                rawJson: "{\"old\": true}"
            )
            try eOldUnreferenced.insert(db)

            let u1 = UsageRecord(key: "u1", sessionKey: s1.key, ts: now - 1800, model: "claude-sonnet-4", inputTokens: 1200, outputTokens: 800)
            try u1.insert(db)

            // Add one graphed passage with a 4-dim vector
            var vecBytes = Data()
            for v: Float in [1, 0, 0, 0] {
                withUnsafeBytes(of: v.bitPattern.littleEndian) { vecBytes.append(contentsOf: $0) }
            }
            try db.execute(sql: """
                INSERT INTO event_embeddings(id, event_id, session_key, chunk_index, content_hash, model, dims, vector, created_at, indexed_text)
                VALUES (100, 10, ?, 0, 'hash1', 'test-model', 4, ?, ?, 'Recent Vision Pro passage')
                """, arguments: [s1.key, vecBytes, now])
            try db.execute(sql: """
                UPDATE passage_graph_groups SET fitted_revision = revision, valid_count = 1 WHERE model = 'test-model' AND dims = 4
                """)
            let groupId = try Int64.fetchOne(db, sql: "SELECT id FROM passage_graph_groups WHERE model = 'test-model' AND dims = 4")!
            try db.execute(sql: """
                INSERT INTO passage_graph_points(embedding_id, group_id, x, y, z, neighbors)
                VALUES (100, ?, 0.25, -0.5, 0.75, ?)
                """, arguments: [groupId, Data()])
        }

        let outURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("thin-snapshot-test-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: outURL) }

        let stats = try VaultThinSnapshotBuilder().buildThinSnapshot(from: source, to: outURL, windowDays: 30)
        #expect(stats.sessionCount == 1)
        #expect(stats.eventCount == 1) // old unreferenced event excluded
        #expect(stats.usageCount == 1)
        #expect(stats.graphPointCount == 1)
        #expect(stats.uncompressedBytes > 0)

        let replica = try VaultDatabase(path: outURL.path)
        try replica.dbPool.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT text, raw_json, body_z FROM events WHERE key = 'e-recent'")!
            let txt: String = row["text"]
            #expect(txt.count == VaultThinSnapshotBuilder.maxPreviewChars)
            #expect(row["raw_json"] == nil)
            #expect(row["body_z"] == nil)

            let vec: Data = try Data.fetchOne(db, sql: "SELECT vector FROM event_embeddings WHERE id = 100")!
            #expect(vec.isEmpty)
        }

        // Verify EmbeddingSpaceStore reads the thin replica cleanly without refitting UMAP
        let overview = try EmbeddingSpaceStore(db: replica).overview()
        #expect(overview.points.count == 1)
        #expect(overview.points[0].id == 100)
        #expect(overview.points[0].position == SIMD3<Float>(0.25, -0.5, 0.75))
    }

    @Test("VaultSyncServer and VaultRemoteClient complete pairing, thin snapshot, delta merge, on-demand transcript, and search")
    func serverClientEndToEnd() async throws {
        let serverDB = try VaultDatabase.inMemory()
        let now = Int64(Date().timeIntervalSince1970)
        try await serverDB.dbPool.write { db in
            let s1 = SessionRecord(
                key: "codex:m1max:sess-alpha",
                harness: "codex",
                machine: "m1max",
                nativeId: "sess-alpha",
                title: "Build VisionOS Spatial Timeline",
                startedAt: now - 600,
                endedAt: now - 60,
                eventCount: 1
            )
            try s1.insert(db)
            let e1 = EventRecord(
                id: 1,
                key: "ev-1",
                sessionKey: s1.key,
                seq: 1,
                ts: now - 300,
                kind: "user",
                text: "Implement RealityKit LowLevelMesh timeline for Vision Pro with full transcript body " + String(repeating: "X", count: 400)
            )
            try e1.insert(db)
        }

        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sync-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let server = VaultSyncServer(
            db: serverDB,
            config: VaultSyncServer.Config(
                port: 0,
                defaultWindowDays: 30,
                tailscaleHost: nil,
                pairingFileURL: tmpDir.appendingPathComponent("pairing.json"),
                snapshotCacheDirectory: tmpDir.appendingPathComponent("cache", isDirectory: true),
                advertiseBonjour: false
            )
        )
        try server.start()
        defer { server.stop() }

        let port = server.actualPort
        #expect(port > 0)

        // 1. Pair using 6-digit short code
        let paired = try await VaultRemoteClient.pair(host: " 127.0.0.1\n", port: port, code: server.pairingPayload.shortCode)
        #expect(paired.token == server.pairingPayload.token)

        let client = VaultRemoteClient(endpoint: VaultRemoteEndpoint(host: "127.0.0.1", tailscaleHost: nil, port: port, token: paired.token))

        // 2. Health check
        let health = try await client.health()
        #expect(health.status == "ok")
        #expect(health.sessionCount == 1)

        // 3. Download thin snapshot
        let replicaURL = tmpDir.appendingPathComponent("replica.sqlite")
        let bytes = try await client.downloadThinSnapshot(windowDays: 30, into: replicaURL)
        #expect(bytes > 0)

        let replicaDB = try VaultDatabase(path: replicaURL.path)
        let replicaSessions = try await replicaDB.dbPool.read { db in try SessionRecord.fetchAll(db) }
        #expect(replicaSessions.count == 1)
        let previewLength = try await replicaDB.dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT LENGTH(text) FROM events WHERE session_key = ? AND seq = 1",
                             arguments: ["codex:m1max:sess-alpha"])
        }
        #expect((previewLength ?? 0) <= VaultThinSnapshotBuilder.maxPreviewChars)
        let selectedTexts = try await client.fetchEventTexts(
            sessionKey: "codex:m1max:sess-alpha", sequences: [1], cacheInto: replicaDB)
        #expect(selectedTexts.count == 1)
        #expect(selectedTexts[0].text?.hasSuffix(String(repeating: "X", count: 400)) == true)
        let cachedFullText = try await replicaDB.dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT text FROM events WHERE session_key = ? AND seq = 1",
                                arguments: ["codex:m1max:sess-alpha"])
        }
        #expect(cachedFullText == selectedTexts[0].text)

        // 4. Insert a new session + event on server and pull delta
        try await serverDB.dbPool.write { db in
            let s2 = SessionRecord(
                key: "hermes:m1max:sess-beta",
                harness: "hermes",
                machine: "m1max",
                nativeId: "sess-beta",
                title: "Live Delta Session",
                startedAt: now + 5,
                endedAt: now + 10,
                eventCount: 1
            )
            try s2.insert(db)
            let e2 = EventRecord(
                id: 2,
                key: "ev-2",
                sessionKey: s2.key,
                seq: 1,
                ts: now + 10,
                kind: "assistant",
                text: "Delta synced cleanly"
            )
            try e2.insert(db)
        }

        let delta = try await client.pullDelta(sinceTs: now, graphRevision: health.embeddingGraphRevision, into: replicaDB)
        #expect(delta.sessionsMerged >= 1)
        #expect(delta.eventsMerged >= 1)

        let countAfterDelta = try await replicaDB.dbPool.read { db in try SessionRecord.fetchCount(db) }
        #expect(countAfterDelta == 2)

        // 5. On-demand full transcript fetch restores untruncated text
        let fullEvents = try await client.fetchSessionEvents(sessionKey: "codex:m1max:sess-alpha", cacheInto: replicaDB)
        #expect(fullEvents.events.count == 1)
        #expect((fullEvents.events[0].text?.count ?? 0) > 400)

        // Requested history uses the live endpoint and retains full cached text.
        try await client.pullTimelineWindow(start: now - 1000, end: now + 100, into: replicaDB)
        let cachedLength = try await replicaDB.dbPool.read {
            try Int.fetchOne($0, sql: "SELECT LENGTH(text) FROM events WHERE key = 'ev-1'")
        }
        #expect(cachedLength == fullEvents.events[0].text?.count)

        // 6. Remote exact FTS5 search
        let searchResp = try await client.search(request: VaultSyncSearchRequest(query: "LowLevelMesh", mode: .exact))
        #expect(searchResp.hits.count == 1)
        #expect(searchResp.hits[0].sessionKey == "codex:m1max:sess-alpha")
        // Resuming after a long offline interval must not skip capped or backdated events.
        try await serverDB.dbPool.write { db in
            try SessionRecord(key: "history", harness: "codex", machine: "fixture", nativeId: "history",
                startedAt: now - 60 * 86400, endedAt: now - 60 * 86400).insert(db)
            let statement = try db.makeStatement(sql: "INSERT INTO events(id, key, session_key, seq, ts, kind, text) VALUES (?, ?, 'history', ?, ?, 'assistant', 'older imported text')")
            for id in 3...10007 {
                try statement.execute(arguments: [id, "history-\(id)", id - 2, now - 60 * 86400])
            }
        }
        let firstPage = try await client.pullDelta(sinceTs: now, graphRevision: health.embeddingGraphRevision,
            into: replicaDB, afterEventID: 2)
        #expect(firstPage.eventsMerged == 10000)
        #expect(firstPage.hasMoreEvents)
        let finalPage = try await client.pullDelta(sinceTs: now, graphRevision: health.embeddingGraphRevision,
            into: replicaDB, afterEventID: firstPage.eventCursor)
        #expect(finalPage.eventsMerged == 5)
        #expect(!finalPage.hasMoreEvents)
        #expect(finalPage.eventCursor == 10007)
        let all = try await client.fetchAllSessionEvents(sessionKey: "history")
        #expect(all.count == 10005)
        #expect(all.last?.seq == 10005)

    }
}
