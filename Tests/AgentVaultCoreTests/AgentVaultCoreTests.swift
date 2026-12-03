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

    func testPriceCatalogMarksUnpricedAsIncomplete() {
        let catalog = PriceCatalog(models: [
            "claude-sonnet-4": ModelPrice(inputPerMillion: 3.0, outputPerMillion: 15.0, cacheReadPerMillion: 0.3, cacheWritePerMillion: 3.75)
        ])

        let priced = catalog.calculate(model: "anthropic/claude-sonnet-4-20260101", input: 1_000_000, output: 100_000, cacheRead: 0, cacheWrite: 0, reasoning: 0)
        XCTAssertEqual(priced.usd ?? -1, 4.5, accuracy: 0.001)

        let unpriced = catalog.calculate(model: "mystery-model-9000", input: 500_000, output: 50_000, cacheRead: 0, cacheWrite: 0, reasoning: 0)
        XCTAssertNil(unpriced.usd)
        XCTAssertEqual(unpriced.totalTokens, 550_000)

        let breakdown = CostBreakdown(pricedUsd: 0, unpricedTokens: unpriced.totalTokens, unpricedModels: ["mystery-model-9000"])
        XCTAssertTrue(breakdown.isIncomplete)
        XCTAssertEqual(breakdown.formattedPrimary, "incomplete")
        XCTAssertFalse(breakdown.formattedPrimary.contains("$0.00"))
    }

    func testDashboardAnalyticsAggregatesKPIsAndCharts() async throws {
        let db = try VaultDatabase.inMemory()
        let now = Int64(Date().timeIntervalSince1970)

        let s1 = SessionRecord(
            key: "claude-code:mac:d1",
            harness: "claude-code",
            machine: "mac",
            nativeId: "d1",
            title: "Build dashboard",
            projectRoot: "/Users/example/Projects/agentvault",
            model: "claude-sonnet-4",
            startedAt: now - 3600,
            endedAt: now - 1800,
            eventCount: 4,
            toolCallCount: 2,
            toolErrorCount: 1,
            inputTokens: 100_000,
            outputTokens: 20_000
        )
        let s2 = SessionRecord(
            key: "hermes:mac:d2",
            harness: "hermes",
            machine: "mac",
            nativeId: "d2",
            title: "Unpriced model run",
            projectRoot: "/Users/example/Projects/other",
            model: "custom-unpriced-70b",
            startedAt: now - 1200,
            endedAt: now - 600,
            eventCount: 2,
            toolCallCount: 1,
            toolErrorCount: 0,
            inputTokens: 50_000,
            outputTokens: 10_000,
            costReportedUsd: 0.42
        )

        let u1 = UsageRecord(key: "u1", sessionKey: s1.key, ts: now - 3500, model: "claude-sonnet-4", inputTokens: 100_000, outputTokens: 20_000)
        let e1 = EventRecord(key: "e1", sessionKey: s1.key, seq: 0, ts: now - 3500, kind: "tool_call", text: "run bash", toolName: "bash", isError: 0)
        let e2 = EventRecord(key: "e2", sessionKey: s1.key, seq: 1, ts: now - 3400, kind: "tool_result", text: "error!", toolName: "bash", isError: 1)
        let lim = LimitSnapshotRecord(observedAt: now - 600, window: "primary", windowMinutes: 10080, usedPercent: 42.5, resetsAt: now + 86400, planType: "prolite")

        try await db.dbPool.write { database in
            try s1.save(database)
            try s2.save(database)
            try u1.save(database)
            try e1.insert(database)
            try e2.insert(database)
            try lim.save(database)
        }

        let catalog = PriceCatalog(models: [
            "claude-sonnet-4": ModelPrice(inputPerMillion: 3.0, outputPerMillion: 15.0)
        ])
        let analytics = AnalyticsEngine(db: db, prices: catalog)
        let snap = try await analytics.loadDashboard(range: .d7, checkEmbeddingServer: false)

        XCTAssertEqual(snap.totalSessions, 2)
        XCTAssertEqual(snap.activeProjects, 2)
        XCTAssertEqual(snap.totalTokens, 180_000)
        XCTAssertTrue(snap.cost.isIncomplete)
        XCTAssertEqual(snap.cost.unpricedTokens, 60_000)
        XCTAssertEqual(snap.cost.pricedUsd, 0.60, accuracy: 0.001)
        XCTAssertEqual(snap.reportedCostUsd, 0.42, accuracy: 0.001)
        XCTAssertEqual(snap.topTools.first?.toolName, "bash")
        XCTAssertEqual(snap.topTools.first?.errorCount, 1)
        XCTAssertEqual(snap.latestLimits.first?.window, "primary")
        XCTAssertEqual(snap.sparkline30D.count, 30)
        XCTAssertEqual(snap.heatmap.count, 168)
    }

    func testSessionDetailStorePagingAndLazyBodyZ() async throws {
        let db = try VaultDatabase.inMemory()
        let now = Int64(Date().timeIntervalSince1970)
        let sess = SessionRecord(
            key: "codex:mac:big-5000",
            harness: "codex",
            machine: "mac",
            nativeId: "big-5000",
            title: "5000 Event Stress Test",
            model: "gpt-5",
            startedAt: now
        )

        let hugePayload = String(repeating: "LARGE_TOOL_OUTPUT_LINE_1234567890\n", count: 3000) // > 64KB
        let (inlinePrefix, compressedBlob) = AdapterHelpers.splitTextAndBody(hugePayload)
        XCTAssertNotNil(compressedBlob)

        try await db.dbPool.write { database in
            try sess.save(database)
            for i in 0..<5000 {
                let isBig = (i == 4999)
                let evt = EventRecord(
                    key: "big-\(i)",
                    sessionKey: sess.key,
                    seq: i,
                    ts: now + Int64(i),
                    kind: i % 2 == 0 ? "user" : "tool_result",
                    text: isBig ? inlinePrefix : "Turn \(i)",
                    bodyZ: isBig ? compressedBlob : nil,
                    toolName: i % 2 == 1 ? "shell" : nil,
                    isError: i == 100 ? 1 : 0
                )
                try evt.insert(database)
            }
        }

        let store = SessionDetailStore(db: db)
        let meta = try store.loadSessionMetadata(sessionKey: sess.key, filterMode: .everything, activeBranchOnly: true)
        XCTAssertEqual(meta?.totalEventCount, 5000)
        XCTAssertEqual(meta?.minimap.count, 5000)

        let firstPage = try store.loadEventsPage(sessionKey: sess.key, filterMode: .everything, activeBranchOnly: true, offset: 0, limit: 150)
        XCTAssertEqual(firstPage.count, 150)
        XCTAssertEqual(firstPage.first?.seq, 0)

        let lastPage = try store.loadEventsPage(sessionKey: sess.key, filterMode: .everything, activeBranchOnly: true, offset: 4950, limit: 150)
        XCTAssertEqual(lastPage.count, 50)
        let bigEvent = try XCTUnwrap(lastPage.last)
        XCTAssertTrue(bigEvent.hasBodyZ)

        let decompressed = try store.loadFullBody(eventId: bigEvent.id)
        XCTAssertEqual(decompressed, hugePayload)
        XCTAssertEqual(SessionDetailStore.resumeCommand(for: sess), "codex resume big-5000")
    }

    func testVaultConfigSaveAndLoadRoundtrip() throws {
        let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agentvault-cfg-\(UUID().uuidString).yaml")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let original = VaultConfig(
            embeddingMode: .remote,
            embeddingEndpoint: URL(string: "https://api.openai.com/v1/embeddings")!,
            embeddingModel: "text-embedding-3-small",
            embeddingOpenAICompatible: true,
            embeddingApiKey: "sk-test-12345",
            machines: [
                "devbox": "Linux Build Box",
                "laptop": "MacBook Pro"
            ],
            externalSources: [
                ExternalSourceConfig(
                    name: "remote-archive",
                    command: "~/.local/share/agentvault/sync_remote.py",
                    args: ["--host", "devbox"],
                    enabled: true,
                    intervalSeconds: 600
                )
            ]
        )
        try original.save(to: tmpURL)

        let loaded = VaultConfig.load(from: tmpURL)
        XCTAssertEqual(loaded, original)
        XCTAssertEqual(loaded.machineDisplayName(for: "devbox"), "Linux Build Box")
        XCTAssertEqual(loaded.machineDisplayName(for: "unknown-host"), "unknown-host")
    }
}
