import Foundation
import GRDB

public final class VaultDatabase: Sendable {
    public let dbPool: DatabasePool
    public let path: String

    public static func defaultDirectoryURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("AgentVault", isDirectory: true)
    }

    public static func defaultDatabasePath() -> String {
        defaultDirectoryURL().appendingPathComponent("vault.sqlite").path
    }

    public init(path: String = VaultDatabase.defaultDatabasePath()) throws {
        self.path = path
        let url = URL(fileURLWithPath: path)
        let dir = url.deletingLastPathComponent()

        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o700
        ])

        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            try db.execute(sql: "PRAGMA busy_timeout = 5000")
        }

        self.dbPool = try DatabasePool(path: path, configuration: config)
        try Self.migrator().migrate(dbPool)

        // Secure file permissions (0600) and exclude from Time Machine
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        var mutableURL = url
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(resourceValues)
    }

    public static func inMemory() throws -> VaultDatabase {
        let tempPath = NSTemporaryDirectory() + "agentvault-test-\(UUID().uuidString).sqlite"
        return try VaultDatabase(path: tempPath)
    }

    public static func migrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_core_schema") { db in
            try db.execute(sql: """
            CREATE TABLE sources (
              id INTEGER PRIMARY KEY,
              harness TEXT NOT NULL,
              path TEXT NOT NULL UNIQUE,
              fingerprint TEXT NOT NULL,
              cursor TEXT NOT NULL,
              status TEXT NOT NULL DEFAULT 'ok',
              last_error TEXT,
              last_ingested_at INTEGER
            );

            CREATE TABLE sessions (
              key TEXT PRIMARY KEY,
              harness TEXT NOT NULL,
              machine TEXT NOT NULL,
              native_id TEXT NOT NULL,
              source_id INTEGER REFERENCES sources(id),
              parent_key TEXT,
              parent_kind TEXT,
              profile TEXT,
              title TEXT,
              first_prompt TEXT,
              cwd TEXT,
              project_root TEXT,
              git_branch TEXT,
              model TEXT,
              harness_version TEXT,
              started_at INTEGER NOT NULL,
              ended_at INTEGER,
              event_count INTEGER DEFAULT 0,
              tool_call_count INTEGER DEFAULT 0,
              tool_error_count INTEGER DEFAULT 0,
              input_tokens INTEGER DEFAULT 0,
              output_tokens INTEGER DEFAULT 0,
              cache_read_tokens INTEGER DEFAULT 0,
              cache_write_tokens INTEGER DEFAULT 0,
              reasoning_tokens INTEGER DEFAULT 0,
              cost_reported_usd REAL,
              meta_json TEXT
            ) WITHOUT ROWID;

            CREATE INDEX sessions_started_at ON sessions(started_at DESC);
            CREATE INDEX sessions_harness ON sessions(harness);

            CREATE TABLE events (
              id INTEGER PRIMARY KEY,
              key TEXT NOT NULL UNIQUE,
              session_key TEXT NOT NULL REFERENCES sessions(key) ON DELETE CASCADE,
              parent_key TEXT,
              seq INTEGER NOT NULL,
              ts INTEGER NOT NULL,
              kind TEXT NOT NULL,
              model TEXT,
              text TEXT,
              body_z BLOB,
              tool_name TEXT,
              call_id TEXT,
              is_error INTEGER,
              on_active_branch INTEGER DEFAULT 1,
              active INTEGER DEFAULT 1,
              redactions INTEGER DEFAULT 0,
              raw_json TEXT,
              native_type TEXT
            );
            CREATE INDEX events_session ON events(session_key, seq);
            CREATE INDEX events_tool ON events(tool_name) WHERE tool_name IS NOT NULL;

            CREATE TABLE event_embeddings (
              id INTEGER PRIMARY KEY,
              event_id INTEGER NOT NULL REFERENCES events(id) ON DELETE CASCADE,
              session_key TEXT NOT NULL REFERENCES sessions(key) ON DELETE CASCADE,
              chunk_index INTEGER NOT NULL,
              content_hash TEXT NOT NULL,
              model TEXT NOT NULL,
              dims INTEGER NOT NULL,
              vector BLOB NOT NULL,
              created_at INTEGER NOT NULL,
              UNIQUE(event_id, chunk_index, model)
            );
            CREATE INDEX event_embeddings_session ON event_embeddings(session_key);

            CREATE TABLE usage (
              key TEXT PRIMARY KEY,
              session_key TEXT NOT NULL,
              ts INTEGER NOT NULL,
              model TEXT,
              input_tokens INTEGER DEFAULT 0,
              output_tokens INTEGER DEFAULT 0,
              cache_read_tokens INTEGER DEFAULT 0,
              cache_write_tokens INTEGER DEFAULT 0,
              reasoning_tokens INTEGER DEFAULT 0
            ) WITHOUT ROWID;

            CREATE TABLE limit_snapshots (
              observed_at INTEGER NOT NULL,
              window TEXT NOT NULL,
              window_minutes INTEGER,
              used_percent REAL,
              resets_at INTEGER,
              plan_type TEXT,
              PRIMARY KEY(window, observed_at)
            ) WITHOUT ROWID;

            CREATE TABLE ingest_issues (
              harness TEXT NOT NULL,
              harness_version TEXT NOT NULL DEFAULT '',
              kind TEXT NOT NULL,
              native_type TEXT NOT NULL DEFAULT '',
              count INTEGER DEFAULT 1,
              last_seen INTEGER,
              PRIMARY KEY(harness, harness_version, kind, native_type)
            ) WITHOUT ROWID;

            CREATE VIRTUAL TABLE events_fts USING fts5(
              text,
              content='events',
              content_rowid='id',
              tokenize='porter unicode61'
            );

            CREATE TRIGGER events_ai AFTER INSERT ON events BEGIN
              INSERT INTO events_fts(rowid, text) VALUES (new.id, COALESCE(new.text, ''));
            END;
            CREATE TRIGGER events_ad AFTER DELETE ON events BEGIN
              INSERT INTO events_fts(events_fts, rowid, text) VALUES ('delete', old.id, COALESCE(old.text, ''));
            END;
            CREATE TRIGGER events_au AFTER UPDATE ON events BEGIN
              INSERT INTO events_fts(events_fts, rowid, text) VALUES ('delete', old.id, COALESCE(old.text, ''));
              INSERT INTO events_fts(rowid, text) VALUES (new.id, COALESCE(new.text, ''));
            END;
            """)
        }

        migrator.registerMigration("v2_timeline_indexes") { db in
            try db.execute(sql: """
            CREATE INDEX IF NOT EXISTS events_ts_session ON events(ts, session_key);
            CREATE INDEX IF NOT EXISTS sessions_time_range ON sessions(started_at, ended_at);
            """)
        }

        migrator.registerMigration("v3_repair_claude_code_timestamps") { db in
            // Repair historical Claude Code events whose JSONL lines lacked a "timestamp" field
            // and were previously stamped with sync-time Date(), stretching old sessions across days.
            try db.execute(sql: """
            UPDATE events
            SET ts = COALESCE(
                (SELECT e2.ts FROM events e2
                 WHERE e2.session_key = events.session_key
                   AND e2.seq < events.seq
                   AND e2.raw_json LIKE '%"timestamp"%'
                 ORDER BY e2.seq DESC LIMIT 1),
                (SELECT e3.ts FROM events e3
                 WHERE e3.session_key = events.session_key
                   AND e3.seq > events.seq
                   AND e3.raw_json LIKE '%"timestamp"%'
                 ORDER BY e3.seq ASC LIMIT 1),
                ts
            )
            WHERE session_key IN (SELECT key FROM sessions WHERE harness = 'claude-code')
              AND raw_json IS NOT NULL
              AND raw_json NOT LIKE '%"timestamp"%';

            UPDATE sessions
            SET started_at = COALESCE(
                    (SELECT MIN(e.ts) FROM events e
                     WHERE e.session_key = sessions.key
                       AND e.active = 1
                       AND e.kind IN ('user', 'assistant', 'thinking', 'tool_call', 'tool_result')),
                    started_at
                ),
                ended_at = COALESCE(
                    (SELECT MAX(e.ts) FROM events e
                     WHERE e.session_key = sessions.key
                       AND e.active = 1
                       AND e.kind IN ('user', 'assistant', 'thinking', 'tool_call', 'tool_result')),
                    ended_at
                )
            WHERE harness = 'claude-code';
            """)
        }

        migrator.registerMigration("v4_repair_claude_code_null_raw_timestamps") { db in
            // In ClaudeCodeAdapter, multi-block content arrays attach raw_json only to the first block
            // and set raw_json = NULL on subsequent blocks of the same JSONL line.
            // Inherit the (already repaired) timestamp of the nearest preceding non-NULL raw_json row in the same session.
            try db.execute(sql: """
            UPDATE events
            SET ts = COALESCE(
                (SELECT e2.ts FROM events e2
                 WHERE e2.session_key = events.session_key
                   AND e2.seq < events.seq
                   AND e2.raw_json IS NOT NULL
                 ORDER BY e2.seq DESC LIMIT 1),
                (SELECT e3.ts FROM events e3
                 WHERE e3.session_key = events.session_key
                   AND e3.seq > events.seq
                   AND e3.raw_json IS NOT NULL
                 ORDER BY e3.seq ASC LIMIT 1),
                ts
            )
            WHERE session_key IN (SELECT key FROM sessions WHERE harness = 'claude-code')
              AND raw_json IS NULL;

            UPDATE sessions
            SET started_at = COALESCE(
                    (SELECT MIN(e.ts) FROM events e
                     WHERE e.session_key = sessions.key
                       AND e.active = 1
                       AND e.kind IN ('user', 'assistant', 'thinking', 'tool_call', 'tool_result')),
                    started_at
                ),
                ended_at = COALESCE(
                    (SELECT MAX(e.ts) FROM events e
                     WHERE e.session_key = sessions.key
                       AND e.active = 1
                       AND e.kind IN ('user', 'assistant', 'thinking', 'tool_call', 'tool_result')),
                    ended_at
                )
            WHERE harness = 'claude-code';
            """)
        }

        migrator.registerMigration("v5_embedding_space") { db in
            try db.execute(sql: """
            ALTER TABLE event_embeddings ADD COLUMN indexed_text TEXT;
            CREATE TABLE embedding_space_bases (
                model TEXT NOT NULL,
                dims INTEGER NOT NULL,
                version INTEGER NOT NULL,
                transform BLOB NOT NULL,
                origin_slot INTEGER NOT NULL UNIQUE,
                PRIMARY KEY(model, dims, version)
            );
            CREATE INDEX event_embeddings_group ON event_embeddings(model, dims, id);
            """)
        }

        migrator.registerMigration("v6_cosine_umap_graph") { db in
            // Each row persists the slot and revision of one vector space. Updates to
            // titles, payloads and event metadata can reuse the graph and its layout.
            try db.execute(sql: """
            CREATE TABLE passage_graph_groups (
                id INTEGER PRIMARY KEY,
                model TEXT NOT NULL, dims INTEGER NOT NULL,
                revision INTEGER NOT NULL DEFAULT 0,
                fitted_revision INTEGER, valid_count INTEGER NOT NULL DEFAULT 0,
                UNIQUE(model, dims)
            );
            CREATE TABLE passage_graph_points (
                embedding_id INTEGER PRIMARY KEY REFERENCES event_embeddings(id) ON DELETE CASCADE ON UPDATE CASCADE,
                group_id INTEGER NOT NULL REFERENCES passage_graph_groups(id),
                x REAL NOT NULL, y REAL NOT NULL, z REAL NOT NULL,
                neighbors BLOB NOT NULL
            );
            CREATE INDEX passage_graph_points_group ON passage_graph_points(group_id);
            INSERT INTO passage_graph_groups(model,dims)
            SELECT DISTINCT model,dims FROM event_embeddings ORDER BY model,dims;
            CREATE TRIGGER passage_graph_insert AFTER INSERT ON event_embeddings BEGIN
                INSERT INTO passage_graph_groups(model,dims) VALUES(NEW.model, NEW.dims)
                ON CONFLICT(model,dims) DO UPDATE SET revision=revision+1;
            END;
            CREATE TRIGGER passage_graph_delete AFTER DELETE ON event_embeddings BEGIN
                UPDATE passage_graph_groups SET revision=revision+1
                WHERE model=OLD.model AND dims=OLD.dims;
            END;
            CREATE TRIGGER passage_graph_update AFTER UPDATE OF id, model, dims, vector ON event_embeddings
            WHEN OLD.id != NEW.id OR OLD.model != NEW.model OR OLD.dims != NEW.dims OR OLD.vector != NEW.vector
            BEGIN
                UPDATE passage_graph_groups SET revision=revision+1
                WHERE model=OLD.model AND dims=OLD.dims AND (model!=NEW.model OR dims!=NEW.dims);
                INSERT INTO passage_graph_groups(model,dims) VALUES(NEW.model, NEW.dims)
                ON CONFLICT(model,dims) DO UPDATE SET revision=revision+1;
            END;
            """)
            // SQLite REPLACE can delete a conflicting row without firing its delete
            // trigger. Mark a displaced model/dimension group before the conflict.
            for operation in ["INSERT", "UPDATE OF id,event_id,chunk_index,model,dims"] {
                let suffix = operation == "INSERT" ? "insert" : "update"
                try db.execute(sql: """
                CREATE TRIGGER passage_graph_replace_\(suffix) BEFORE \(operation) ON event_embeddings BEGIN
                    UPDATE passage_graph_groups SET revision=revision+1 WHERE (model,dims) IN (
                        SELECT model,dims FROM event_embeddings
                        WHERE (id=NEW.id OR (event_id=NEW.event_id AND chunk_index=NEW.chunk_index AND model=NEW.model))
                          AND (model!=NEW.model OR dims!=NEW.dims)
                    );
                END;
                """)
            }
        }

        migrator.registerMigration("v7_voice_interactions") { db in
            try db.execute(sql: """
            CREATE TABLE voice_interactions (
                id TEXT PRIMARY KEY,
                created_at INTEGER NOT NULL,
                active_tab TEXT NOT NULL,
                audio_duration_ms INTEGER NOT NULL DEFAULT 0,
                stt_engine TEXT NOT NULL,
                stt_model TEXT,
                stt_latency_ms INTEGER NOT NULL DEFAULT 0,
                raw_transcript TEXT NOT NULL,
                corrected_transcript TEXT NOT NULL,
                llm_provider TEXT NOT NULL,
                llm_model TEXT NOT NULL,
                llm_endpoint TEXT NOT NULL,
                llm_latency_ms INTEGER NOT NULL DEFAULT 0,
                raw_llm_json TEXT,
                parsed_commands_json TEXT,
                execution_status TEXT NOT NULL,
                applied_summary TEXT,
                error_message TEXT
            );

            CREATE INDEX idx_voice_interactions_created_at
                ON voice_interactions(created_at DESC);
            CREATE INDEX idx_voice_interactions_status
                ON voice_interactions(execution_status, created_at DESC);
            """)
        }

        migrator.registerMigration("v8_embedding_progress") { db in
            try db.execute(sql: """
            CREATE TABLE embedding_skips (
                event_id INTEGER NOT NULL REFERENCES events(id) ON DELETE CASCADE,
                model TEXT NOT NULL,
                preparation_version INTEGER NOT NULL,
                PRIMARY KEY(event_id, model, preparation_version)
            ) WITHOUT ROWID;
            CREATE TRIGGER embedding_skip_input_changed
            AFTER UPDATE OF text, kind, on_active_branch, active ON events
            WHEN OLD.text IS NOT NEW.text OR OLD.kind IS NOT NEW.kind
                OR OLD.on_active_branch IS NOT NEW.on_active_branch OR OLD.active IS NOT NEW.active
            BEGIN
                DELETE FROM embedding_skips WHERE event_id = NEW.id;
            END;
            CREATE TABLE embedding_legacy_review (
                event_id INTEGER NOT NULL REFERENCES events(id) ON DELETE CASCADE,
                model TEXT NOT NULL,
                PRIMARY KEY(event_id, model)
            ) WITHOUT ROWID;
            INSERT INTO embedding_legacy_review SELECT DISTINCT event_id, model FROM event_embeddings;
            CREATE INDEX embedding_candidates ON events(id)
                WHERE kind IN ('user', 'assistant') AND on_active_branch = 1 AND active = 1;
            """)
        }

        migrator.registerMigration("v9_replica_checkpoint") { db in
            try db.execute(sql: """
                ALTER TABLE events ADD COLUMN timeline_text_length INTEGER;
                CREATE TABLE replica_checkpoint (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    source_id TEXT NOT NULL,
                    since_ts INTEGER NOT NULL,
                    graph_revision INTEGER NOT NULL,
                    event_id INTEGER
                );
                """)
        }

        return migrator
    }
}
