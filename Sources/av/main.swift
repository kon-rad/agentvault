import Foundation
import ArgumentParser
import AgentVaultCore
import GRDB

@main
struct AgentVaultCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "av",
        abstract: "AgentVault — local AI session vault and hybrid search",
        subcommands: [
            Sync.self,
            Embed.self,
            Status.self,
            Query.self,
            Show.self,
            Project.self,
            Stats.self,
            Serve.self
        ]
    )
}

extension AgentVaultCLI {
    struct Sync: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Ingest local and configured external sessions and embed new prose")
        @Flag(help: "Re-read all sources from scratch") var rebuild = false
        @Flag(help: "Skip embedding pass") var noEmbed = false
        @Flag(help: "Skip external_sources configured in config.yaml") var localOnly = false
        @Flag(help: "Output JSON") var json = false

        func run() async throws {
            let db = try VaultDatabase()
            let cfg = VaultConfig.load()
            let embedder = LocalEmbeddingClient(config: cfg.embeddingConfig)
            let engine = SyncEngine(
                db: db,
                externalSources: localOnly ? [] : cfg.externalSources,
                embedder: embedder
            )
            let summary = try await engine.sync(rebuild: rebuild, embed: !noEmbed, forceExternal: !localOnly) { p in
                if !json && p.total > 0 {
                    let width = 28
                    let ratio = Double(p.current) / Double(p.total)
                    let filled = Int((ratio * Double(width)).rounded(.down))
                    let bar = String(repeating: "█", count: filled) + String(repeating: "░", count: max(0, width - filled))
                    let pct = Int((ratio * 100).rounded(.down))
                    let shortName = p.fileName.count > 28 ? String(p.fileName.prefix(25)) + "..." : p.fileName
                    print("\r\u{1B}[K[\(bar)] \(String(format: "%3d", pct))% (\(p.current)/\(p.total)) [\(p.harness)] \(shortName)", terminator: "")
                    fflush(stdout)
                }
            }
            if !json { print("") }
            if json {
                let out: [String: Any] = [
                    "schema": "av/1",
                    "sources_scanned": summary.sourcesScanned,
                    "sessions_upserted": summary.sessionsUpserted,
                    "events_inserted": summary.eventsInserted,
                    "external_sources_ran": summary.externalSourcesRan,
                    "external_source_errors": summary.externalSourceErrors,
                    "chunks_embedded": summary.chunksEmbedded,
                    "chunks_skipped_junk": summary.chunksSkippedJunk,
                    "embedding_offline": summary.embeddingOffline
                ]
                printJSON(out)
            } else {
                let extPart = summary.externalSourcesRan > 0 ? ", \(summary.externalSourcesRan) external source(s)" : ""
                print("Synced \(summary.sourcesScanned) sources\(extPart): \(summary.sessionsUpserted) sessions, \(summary.eventsInserted) new events, \(summary.chunksEmbedded) chunks embedded (\(summary.chunksSkippedJunk) junk skipped)\(summary.embeddingOffline ? " [embedding server offline]" : "").")
                for err in summary.externalSourceErrors {
                    print("External source error: \(err)")
                }
            }
        }
    }

    struct Embed: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Resume the embedding backlog for one model across all harnesses")
        @Option(help: "Embedding model name (defaults to config.yaml)") var model: String?
        @Flag(help: "Output JSON") var json = false

        func run() async throws {
            let db = try VaultDatabase()
            var cfg = VaultConfig.load().embeddingConfig
            if let model { cfg.model = model }
            let client = LocalEmbeddingClient.forIndexing(config: cfg)
            let engine = SyncEngine(db: db, embedder: client)
            let showProgress = !json && isatty(STDERR_FILENO) != 0
            let res = try await engine.drainEmbeddings { progress in
                if showProgress {
                    let message = "Examined \(progress.examined) events, embedded \(progress.embedded) chunks, skipped \(progress.skippedJunk) events.\n"
                    FileHandle.standardError.write(Data(message.utf8))
                }
            }
            if json {
                printJSON([
                    "schema": "av/1",
                    "model": cfg.model,
                    "embedded": res.embedded,
                    "skipped_junk": res.skippedJunk,
                    "offline": res.offline,
                    "events_examined": res.examined,
                    "pages": res.pages,
                    "complete": !res.offline
                ])
            } else {
                print("Model \(cfg.model): examined \(res.examined) events, embedded \(res.embedded) chunks, skipped \(res.skippedJunk) events.")
                if res.offline {
                    print("Backfill paused after an embedding provider failure. Check the provider and rerun the same command to resume.")
                } else {
                    print("Backfill complete. No pending events for this model.")
                }
            }
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show vault status and ingest health")
        @Flag(help: "Output JSON") var json = false

        func run() async throws {
            let db = try VaultDatabase()
            let (sessions, events, embedded, issues) = try await db.dbPool.read { db in
                let s = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sessions") ?? 0
                let e = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM events") ?? 0
                let emb = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM event_embeddings") ?? 0
                let iss = try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(count), 0) FROM ingest_issues") ?? 0
                return (s, e, emb, iss)
            }
            if json {
                printJSON([
                    "schema": "av/1",
                    "db_path": db.path,
                    "sessions": sessions,
                    "events": events,
                    "embedded_chunks": embedded,
                    "ingest_issues": issues
                ])
            } else {
                print("DB: \(db.path)")
                print("Sessions: \(sessions) | Events: \(events) | Embedded chunks: \(embedded) | Ingest issues: \(issues)")
            }
        }
    }

    struct Query: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "q", abstract: "Hybrid search across sessions")
        @Argument(help: "Search query") var query: String
        @Flag(help: "Exact FTS5 search only") var exact = false
        @Flag(help: "Semantic vector search only") var semantic = false
        @Option(help: "Filter by harness") var harness: String?
        @Option(help: "Filter by project path") var project: String?
        @Option(help: "Max results") var limit = 10
        @Flag(help: "Output JSON") var json = false

        func run() async throws {
            let db = try VaultDatabase()
            let engine = HybridSearchEngine(db: db)
            let mode: SearchMode = exact ? .exact : (semantic ? .semantic : .hybrid)
            let response = try await engine.search(
                query: query,
                mode: mode,
                filter: SearchFilter(harness: harness, project: project, limit: limit)
            )
            if json {
                let hits = response.hits.map { h -> [String: Any] in
                    [
                        "session_key": h.sessionKey,
                        "title": h.sessionTitle,
                        "harness": h.harness,
                        "seq": h.seq,
                        "kind": h.kind,
                        "score": h.score,
                        "match_source": h.matchSource,
                        "untrusted_text": h.snippet
                    ]
                }
                printJSON([
                    "schema": "av/1",
                    "used_semantic": response.usedSemantic,
                    "fallback_reason": response.fallbackReason as Any,
                    "hits": hits
                ])
            } else {
                if let reason = response.fallbackReason {
                    print("Note: \(reason)")
                }
                for h in response.hits {
                    print("[\(h.harness)] \(h.sessionTitle) (seq \(h.seq), \(h.matchSource) \(String(format: "%.3f", h.score)))")
                    print("  \(h.snippet.replacingOccurrences(of: "\n", with: " "))")
                }
            }
        }
    }

    struct Show: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show transcript for a session")
        @Argument(help: "Session key") var sessionKey: String
        @Flag(help: "Include thinking blocks") var thinking = false
        @Flag(help: "Include tool calls/results") var tools = false
        @Flag(help: "Output JSON") var json = false

        func run() async throws {
            let db = try VaultDatabase()
            let events = try await db.dbPool.read { db in
                try EventRecord
                    .filter(Column("session_key") == sessionKey)
                    .order(Column("seq").asc)
                    .fetchAll(db)
            }
            let filtered = events.filter { evt in
                if evt.kind == EventKind.thinking.rawValue { return thinking }
                if evt.kind == EventKind.toolCall.rawValue || evt.kind == EventKind.toolResult.rawValue { return tools }
                return true
            }
            if json {
                let items = filtered.map { e -> [String: Any] in
                    [
                        "seq": e.seq,
                        "kind": e.kind,
                        "ts": e.ts,
                        "tool_name": e.toolName as Any,
                        "untrusted_text": e.text ?? ""
                    ]
                }
                printJSON(["schema": "av/1", "session_key": sessionKey, "events": items])
            } else {
                for e in filtered {
                    print("--- [\(e.seq)] \(e.kind) ---")
                    print(e.text ?? "")
                }
            }
        }
    }

    struct Project: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List sessions for a project")
        @Argument(help: "Project path substring") var path: String
        @Flag(help: "Output JSON") var json = false

        func run() async throws {
            let db = try VaultDatabase()
            let sessions = try await db.dbPool.read { db in
                try SessionRecord
                    .filter(Column("project_root").like("%\(path)%"))
                    .order(Column("started_at").desc)
                    .limit(50)
                    .fetchAll(db)
            }
            if json {
                let items = sessions.map { s -> [String: Any] in
                    [
                        "key": s.key,
                        "harness": s.harness,
                        "title": s.displayTitle,
                        "started_at": s.startedAt,
                        "total_tokens": s.totalTokens
                    ]
                }
                printJSON(["schema": "av/1", "sessions": items])
            } else {
                for s in sessions {
                    print("[\(s.harness)] \(s.displayTitle) — \(s.totalTokens) tokens (\(s.key))")
                }
            }
        }
    }

    struct Stats: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Summary statistics")
        @Option(help: "Days window") var days = 30
        @Flag(help: "Output JSON") var json = false

        func run() async throws {
            let db = try VaultDatabase()
            let cutoff = Int64(Date().timeIntervalSince1970) - Int64(days * 86400)
            let rows = try await db.dbPool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT harness, COUNT(*) AS cnt, COALESCE(SUM(input_tokens + output_tokens), 0) AS toks
                    FROM sessions WHERE started_at >= ? GROUP BY harness
                    """, arguments: [cutoff])
            }
            if json {
                let items = rows.map { ["harness": $0["harness"] as String, "sessions": $0["cnt"] as Int, "tokens": $0["toks"] as Int] }
                printJSON(["schema": "av/1", "days": days, "by_harness": items])
            } else {
                print("Last \(days) days:")
                for r in rows {
                    print("  \(r["harness"] as String): \(r["cnt"] as Int) sessions, \(r["toks"] as Int) tokens")
                }
            }
        }
    }

    struct Serve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run the Vision Pro companion sync server (HTTP + Bonjour _agentvault._tcp)"
        )
        @Option(help: "TCP port to listen on") var port: UInt16 = VaultSyncConstants.defaultPort
        @Option(help: "Default compact timeline window in days") var days: Int = VaultSyncConstants.defaultWindowDays
        @Flag(help: "Regenerate the pairing code and bearer token before starting") var pair = false
        @Flag(help: "Disable Bonjour service advertisement") var noBonjour = false

        func run() async throws {
            let db = try VaultDatabase()
            let cfg = VaultConfig.load()
            let embedder = LocalEmbeddingClient(config: cfg.embeddingConfig)
            let server = VaultSyncServer(
                db: db,
                embedder: embedder,
                config: VaultSyncServer.Config(
                    port: port,
                    defaultWindowDays: days,
                    advertiseBonjour: !noBonjour
                )
            )
            if pair {
                _ = server.regeneratePairing()
            }
            try server.start()
            let pairing = server.pairingPayload
            print("AgentVault Vision Pro sync server listening on port \(server.actualPort)")
            print("  Bonjour:      \(noBonjour ? "disabled" : VaultSyncConstants.bonjourServiceType)")
            if let ts = pairing.tailscaleHost {
                print("  Tailscale:    http://\(ts):\(server.actualPort)")
            }
            print("  Pairing code: \(pairing.shortCode)")
            print("  Press Ctrl+C to stop.")

            // Block until cancelled
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(60))
            }
            server.stop()
        }
    }
}

private func printJSON(_ obj: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
       let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}
