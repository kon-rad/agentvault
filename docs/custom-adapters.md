# Custom Source Adapters & Multi-Machine Sync

AgentVault ships with five built-in local harness adapters (Claude Code, Codex, Hermes, pi-agent, and Antigravity). You can bring in sessions from **remote machines**, **central databases**, or **custom/unsupported harnesses** in two ways:

1. **External Source Adapters (`external_sources` in `config.yaml`)** — best for personal or environment-specific sync scripts (remote SSH, Postgres, S3/B2, proprietary logs) that should stay **outside** the public AgentVault git repository.
2. **Native Swift `SourceAdapter`** — best for open-source harness adapters you want compiled into `AgentVaultCore` and contributed upstream.

---

## Option 1: External Source Adapters (`config.yaml`)

Keep your personal sync script anywhere outside the git repo (for example `~/.local/share/agentvault/my_sync.py`) and register it in `~/Library/Application Support/AgentVault/config.yaml`:

```yaml
machines:
  mac-studio: "Mac Studio"
  laptop: "MacBook Pro"
  devbox: "Linux Build Box"

external_sources:
  - name: "remote-archive"
    command: "~/.local/share/agentvault/sync_remote.py"
    args: ["--host", "devbox"]
    enabled: true
    interval_seconds: 900
```

### How AgentVault executes external sources
- **`av sync`** and the macOS app's **Sync** button run all enabled `external_sources` automatically after scanning local harnesses (pass `av sync --local-only` to skip them).
- The app's background polling loop respects `interval_seconds` (minimum `30`, default `900`), so remote SSH or API scripts are never hammered every few seconds.
- AgentVault sets `AGENTVAULT_DB_PATH` in the child process environment so your script always writes to the active `vault.sqlite`.
- After external sources finish, `SyncEngine` automatically runs the embedding pass (`embedPending()`) on any newly inserted `user` / `assistant` turns.

### Configuring Machine Display Names (`machines:`)
Every session stores a raw `machine` identifier (e.g. hostname or server slug). You can map raw IDs to human-readable display names either in `config.yaml` under `machines:` or live in the macOS app under **Settings → Machines**. Unmapped IDs fall back to the raw `machine` value — nothing is hardcoded.

---

## Option 2: Native Swift `SourceAdapter`

To add a first-class open-source harness adapter to `AgentVaultCore`:

1. Add a new case to `HarnessKind` in `Sources/AgentVaultCore/Model/Models.swift` (and a badge color in `Sources/AgentVaultApp/UIHelpers.swift`).
2. Create `Sources/AgentVaultCore/Adapters/<Name>Adapter.swift` conforming to `SourceAdapter`:
   ```swift
   public protocol SourceAdapter: Sendable {
       var harness: HarnessKind { get }
       func discover() -> [DiscoveredSource]
       func read(source: DiscoveredSource, fromCursor: String, machineId: String, redactor: Redactor) throws -> ParsedBatch
   }
   ```
3. Pass every text field (`title`, `firstPrompt`, `text`, `rawJson`, `metaJson`) through `redactor.redact(...)` **before** returning a `ParsedBatch`.
4. Register the adapter in `SyncEngine.init(...)` in `Sources/AgentVaultCore/Ingestion/SyncEngine.swift`.
5. Add redacted fixture tests in `Tests/AgentVaultCoreTests/` and verify with `swift test`.

---

## For AI Coding Agents: Creating a Custom Source Adapter

Use this contract when asked to build a new source adapter (either an external script or a native Swift `SourceAdapter`).

### 1. Decide: External Script vs. Native Swift Adapter
- **Personal / server-specific / private DB / SSH sync** → Write a standalone script outside the git repo (e.g. `~/.local/share/agentvault/<name>.py`) and wire it into `~/Library/Application Support/AgentVault/config.yaml` under `external_sources:`. Never commit personal hostnames, IPs, credentials, or scripts to the AgentVault repo.
- **General-purpose local harness** → Implement `SourceAdapter` in `Sources/AgentVaultCore/Adapters/`.

### 2. SQLite Write Contract (for External Scripts)
Read target DB path from `AGENTVAULT_DB_PATH` (fallback: `~/Library/Application Support/AgentVault/vault.sqlite`). Open with WAL + busy timeout:
```sql
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 10000;
```

| Table | Required Key Format & Rules |
|---|---|
| `sources` | Register one virtual source row (`harness`, unique `path` like `ext://<name>`, `fingerprint`, JSON `cursor`, `status`, `last_ingested_at`) to store your incremental watermark. |
| `sessions` | `key = "<harness>:<machine>:<native_id>"`. Set `source_id` to your virtual source's `id`. **Collision guard:** before upserting, skip any `key` already owned by a local adapter (`source_id IS NULL OR source_id != <your_source_id>`). Timestamps (`started_at`, `ended_at`) are Unix epoch **seconds** (`INTEGER`). |
| `events` | `key = "<session_key>:<source_tag>:<event_id>"` (`INSERT OR IGNORE`). `kind` MUST be one of: `user`, `assistant`, `thinking`, `tool_call`, `tool_result`, `system`, `meta`, `unknown`. `ts` is Unix epoch seconds. `events_fts` triggers fire automatically on insert. |
| `usage` | `key = "<source_tag>:<harness>:<machine>:<call_id>"`. Stores per-call `input_tokens`, `output_tokens`, `cache_read_tokens`, `cache_write_tokens`, `reasoning_tokens`. |

### 3. Non-Negotiable Safety & Format Rules
1. **Pre-store redaction:** Redact secrets (API keys, tokens, JWTs, PEM blocks, URL credentials, hex private keys, and optionally emails) *before* inserting into SQLite. Format replacements as `[REDACTED:<rule>:<8-char-sha256>]`.
2. **Large body overflow (`body_z`):** If an event's UTF-8 text exceeds `65,536` bytes, store the first `16,384` characters in `events.text` and raw RFC-1951 deflate (`zlib.compressobj(wbits=-15)` in Python, `NSData.CompressionAlgorithm.zlib` in Swift) of the full UTF-8 bytes in `events.body_z`.
3. **Idempotency & incremental watermarks:** Every run must be safe to re-run (`ON CONFLICT` / `INSERT OR IGNORE`) and advance the cursor in `sources` only after commit.
4. **Machine IDs:** Store a stable machine slug in `sessions.machine` (never hardcode display names in the DB); let the user configure friendly labels in `config.yaml` under `machines:`.
5. **Verification:** Always implement `--dry-run`, test against a backup of `vault.sqlite`, and confirm row counts with `av status`.
