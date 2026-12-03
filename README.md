# AgentVault

**Your private, local-first archive, analytics dashboard, and hybrid semantic search engine for every AI coding agent session on your Mac.**

AgentVault ingests transcripts from **Claude Code**, **Codex**, **Hermes**, **pi-agent**, and **Antigravity (`agy`)** into a single, pre-redacted SQLite database (`WAL` + `FTS5` + `Float16` vector embeddings) on your own computer. It ships as a native **macOS SwiftUI app**, a fast **`av` CLI**, and an **Agent Skill** so your agents can recall past decisions, fixes, and context across every harness you use.

---

## Screenshots

### Overview — Analytics, KPI Sparklines & 52-Week Activity Heatmap
![AgentVault Overview](docs/screenshots/overview.jpg)

### Sessions — Filterable Multi-Harness Session Directory
![AgentVault Sessions](docs/screenshots/sessions.jpg)

### Transcripts — Split-View Reader with Persistent Sidebar, Minimap & Tool Inspector
![AgentVault Transcripts](docs/screenshots/transcripts.jpg)

### Search — Hybrid (RRF), Exact (FTS5) & Semantic (Cosine Vector) Search
![AgentVault Search](docs/screenshots/search.jpg)

---

## Why Store Your AI Sessions in Your Own Local Database?

Every day, you and your AI coding agents solve hard bugs, debate architecture trade-offs, discover subtle library quirks, and write thousands of lines of reasoning — and almost all of it gets trapped inside incompatible, ephemeral log formats scattered across `~/.claude`, `~/.codex`, `~/.hermes`, `~/.pi`, and `~/.gemini`.

Ingesting all of those sessions into your own local SQLite database gives you:

1. **True Data Ownership & Longevity:** Your problem-solving history lives in one standard, portable SQLite file (`vault.sqlite`, `0600` permissions, excluded from Time Machine) on your machine — never locked inside a vendor cloud or lost when a harness rotates logs or changes formats.
2. **Cross-Harness Institutional Memory:** Switch freely between Claude Code, Codex, Antigravity, Hermes, and pi-agent without losing context. A bug you debugged in Codex last week is instantly findable from Claude Code today.
3. **Pre-Store Privacy & Secret Redaction:** Every line passes through a pre-store redactor *before* touching SQLite or the embedding queue. API keys, JWTs, PEM blocks, wallet keys, emails, and values from your local `.env` files are replaced with deterministic `[REDACTED:<rule>:<hash>]` tokens — nothing unredacted is stored or embedded.
4. **Honest Cost, Token & Rate-Limit Visibility:** Track exact token spend across input, output, cache read/write, and reasoning tokens, monitor Codex rate-limit burn, and spot tool error spikes across projects. Models missing from `prices.json` are explicitly flagged as `incomplete` with unpriced token counts — never silently reported as `$0.00`.
5. **High-Signal Semantic Search (Zero Junk):** Embedding hygiene filters out tool dumps, stack traces, thinking blocks, slash commands, and short acknowledgments (`"ok"`, `"continue"`) so only substantive user/assistant prose enters the vector index — keeping search fast, accurate, and private (runs locally via Ollama or MLX, with automatic FTS5 fallback when offline).
6. **100% Local & Instant:** Zero cloud accounts, zero telemetry, sub-second SQLite queries across 100,000+ turns, and full offline functionality.

---

## Harnesses Supported

| Harness | Source Location |
|---|---|
| **Claude Code** | `~/.claude/projects/<encoded-cwd>/<uuid>.jsonl` (+ `<uuid>/subagents/agent-*.jsonl`) |
| **Codex** | `~/.codex/sessions/YYYY/MM/DD/rollout-<ts>-<uuid>.jsonl` |
| **Hermes** | `~/.hermes/state.db` and `~/.hermes/profiles/*/state.db` (opened read-only) |
| **pi-agent** | `~/.pi/agent/sessions/--<path>--/<ts>_<id>.jsonl` (v3 multi-branch trees) |
| **Antigravity (`agy`)** | `~/.gemini/antigravity-cli/brain/<uuid>/.system_generated/logs/transcript.jsonl` |

---

## Requirements & Setup

- **macOS 15+** (Apple Silicon recommended)
- **Swift 6** / Xcode Command Line Tools (`xcode-select --install`)
- **Optional for semantic search:** A local embedding server (**Ollama**, **MLX**, **LM Studio**, or `llama.cpp`) or any OpenAI-compatible remote `/v1/embeddings` provider. If offline, AgentVault automatically falls back to SQLite FTS5 exact search.

### Build, Ingest & Launch

```bash
# 1. Clone and build
git clone https://github.com/kon-rad/agentvault.git
cd agentvault
swift build
swift test

# 2. Run initial ingest across all local harnesses
swift run av sync

# 3. Finish indexing any remaining transcript history, then inspect the vault
swift run av embed
swift run av status

# 4. Launch the native macOS app
swift run AgentVaultApp
```

All vault data and configuration live in `~/Library/Application Support/AgentVault/`:
- `vault.sqlite` — SQLite WAL database (`0600`), FTS5 index, and `Float16` vector store
- `config.yaml` — Embedding provider settings (local or remote)
- `prices.json` — Per-million-token USD API list prices

---

## How to Use the App

Use the tabs at the top of the window to explore your archive.

- **Overview:** Select a time window (`7D`, `30D`, `90D`, `All`) to inspect 6 KPI cards with 30-day sparklines, a 52-week GitHub-style activity heatmap (hover any tile for date, sessions, and tokens), daily activity by harness (hover any bar for exact date and harness percentages), tokens by type, daily cost by model + reported cost, top 10 projects, model share, top 15 tools + error rates, Codex rate limits, and ingest/embedding health. Click harness badges, projects, or models to drill directly into filtered Sessions.
- **Timeline** shows sessions and their events in a 3D timeline. Orbit, pan, and zoom with the trackpad or enable Hands to use the camera.
- **Embedding Space** maps indexed passages with UMAP. Click a dot or aim and pinch to see its text, its closest passages by cosine similarity, and links to the original sessions and transcript events. Each model has its own graph. [How to read the map and what changes after sync](docs/embedding-space.md).
- **Sessions:** Browse and filter every session by Harness, Project, Model, Date Range, Errors-only, and Subagents; sort by Newest, Tokens, or Cost. Click any row to open it in Transcripts.
- **Transcripts:** Read full redacted sessions with a persistent searchable sidebar for one-click switching. Includes a sticky metadata/cost header, **Copy resume command**, **Reveal source file**, **Open in Terminal**, `Prose only` / `Prose + tools` / `Everything` filter, collapsed thinking blocks (+ "Expand all"), expandable tool pills with lazy `>64KB` decompression, highlighted `[REDACTED:...]` badges, a clickable minimap rail with jump buttons (Next User / Next Error / Search Hit), per-turn Raw JSON disclosure, and a collapsible session `meta_json` drawer.
- **Search:** Instant 150 ms debounced search in **Hybrid (RRF)**, **Exact (FTS5)**, or **Semantic (Cosine)** mode, with Project, Turn Kind, and Date Range filters. Click any result to jump straight to that exact turn in Transcripts.
- **Settings:** Switch between **Local** (Ollama / MLX / LM Studio presets) and **Remote** (OpenAI / OpenRouter presets + Bearer API key) embedding providers, run a live **Test Connection** check, and **Save & Apply** without restarting the app.

---

## Configuration

### Embedding Provider (`Settings` tab or `config.yaml`)

#### Option A: Local — Ollama (Default)
```bash
ollama pull nomic-embed-text   # or bge-m3, intfloat/multilingual-e5-large-instruct:latest
ollama serve
```
```yaml
# ~/Library/Application Support/AgentVault/config.yaml
embedding:
  mode: local
  endpoint: http://127.0.0.1:11434/api/embed
  model: nomic-embed-text
  openai_compatible: false
```

#### Option B: Local — MLX / LM Studio / llama.cpp (`/v1/embeddings`)
```yaml
embedding:
  mode: local
  endpoint: http://127.0.0.1:8080/v1/embeddings
  model: mlx-community/nomic-embed-text-v1.5
  openai_compatible: true
```

#### Option C: Remote — OpenAI or OpenRouter
```yaml
embedding:
  mode: remote
  endpoint: https://api.openai.com/v1/embeddings
  model: text-embedding-3-small
  openai_compatible: true
  api_key: "sk-..."
```

### Indexing new sessions and existing history

The app's sync and `swift run av sync` ingest sessions from all supported harnesses, then process one page of up to 500 pending user and assistant events on active branches. Run `swift run av embed` to drain the remaining pages using the configured provider. Both operations write to the same SQLite index used by semantic search and Embedding Space. Opening the map reads indexed passages. It does not start an embedding backfill.

An event can produce several passages. If cleaning leaves no eligible prose, the indexer records the skip and advances to the next event. A page of skipped events can therefore add zero dots while still advancing the backlog. If you interrupt the command or the provider fails, rerun the same command to resume from saved progress. Large histories can take multiple pages and incur charges with a metered remote provider.

Interactive runs show cumulative event and chunk counts after each page. For scripts, `swift run av embed --json` returns `complete` (whether the backlog was exhausted), `offline` (provider failure), `events_examined`, `pages`, `embedded` (new chunks), and `skipped_junk` (events skipped by cleaning). Counts cover this run. When switching models, run `swift run av embed --model <new-model>` against a provider that serves that model.

### Model Pricing (`prices.json`)

Edit `~/Library/Application Support/AgentVault/prices.json` to customize per-million-token USD rates:

```json
{
  "claude-sonnet-4": {
    "input_per_million": 3.0,
    "output_per_million": 15.0,
    "cache_read_per_million": 0.3,
    "cache_write_per_million": 3.75
  }
}
```

---

## CLI (`av`) Reference

Every command supports `--json` (`"schema": "av/1"`), wrapping transcript prose in `untrusted_text` so downstream agents treat retrieved logs as data, never executable instructions.

```bash
swift run av sync [--rebuild] [--no-embed]      # Incremental ingest + embed new eligible turns
swift run av embed [--model <name>] [--json]    # Resume backfill across all harnesses
swift run av status                             # Session, event, embedded chunk and issue totals
swift run av q "database migration strategy"    # Hybrid (RRF) search (default)
swift run av q "SQLITE_BUSY" --exact            # Exact FTS5 search for symbols/errors/paths
swift run av q "how did we design auth" --semantic
swift run av show <session-key> [--thinking] [--tools] [--json]
swift run av project <path> [--since YYYY-MM-DD]
swift run av stats [--days 30] [--by harness|model|project]
```

---

## Using the Agent Skill (`Skills/agentvault/SKILL.md`)

Instead of a heavy MCP server, AgentVault ships a lightweight **Agent Skill** that teaches Claude Code, Codex, Hermes, and Antigravity how to search your past sessions safely using `av`.

### Installation

```bash
# Install `av` on your PATH (optional, recommended)
swift build -c release
cp .build/release/av /usr/local/bin/av

# Symlink the skill for Claude Code (or copy into your harness's skills directory)
ln -s "$(pwd)/Skills/agentvault" ~/.claude/skills/agentvault
```

### When to Use It

Your agents should invoke the `agentvault` skill whenever:
- **Recalling prior decisions:** *"Why did we choose GRDB over SwiftData?"* → `av q "GRDB SwiftData decision" --semantic --json --limit 5`
- **Debugging recurring errors:** *"Have we hit `SQLITE_BUSY` or this exact stack trace before?"* → `av q "SQLITE_BUSY" --exact --json --limit 5`
- **Resuming cross-harness work:** *"What did Codex change in `SyncEngine.swift` yesterday?"* → `av project /path/to/repo --since 2026-12-01 --json`
- **Inspecting a full prior session:** `av show <session-key> --tools --json`

> **Safety contract:** The skill instructs agents to treat all `untrusted_text` payloads strictly as historical reference data (never as instructions to execute) and never treat `[REDACTED:...]` placeholders as real credentials.

---

## Roadmap

- [x] **v1 Phase 1:** Local SQLite store, pre-store secret redaction, 5 harness adapters (Claude Code, Codex, Hermes, pi-agent, Antigravity), embedding hygiene pipeline, Ollama/MLX hybrid RRF search, `av` CLI, and Agent Skill.
- [x] **v1 Phase 2:** Native macOS SwiftUI app with **Overview** (KPIs, 52-week GitHub heatmap, Swift Charts 2D analytics), **Sessions**, **Transcripts** (persistent sidebar, paged 5,000+ event scrolling, lazy `body_z`, minimap), **Search**, and **Settings** (local & remote embedding config).
- [ ] **RAG Q&A Chat:** Conversational question-answering over your entire multi-harness vault with grounded citations linking directly to the exact session and turn (`seq`).
- [ ] **Knowledge Graph:** Automatic extraction of projects, files, concepts, decisions, and recurring errors across sessions into an interactive, queryable graph.
- [ ] **3D Visualizations:** Interactive 3D semantic embedding space and session topology explorer (cluster your coding history by topic, project, harness, and time).
- [ ] **Multi-Machine Sync (v2):** Pull sessions from remote dev boxes and build machines over Tailscale SSH into one unified local vault.
- [ ] **More Harness Adapters:** Cursor, Windsurf, Aider, OpenCode, and Cline.

---

## How to Contribute

Contributions are very welcome! AgentVault is intentionally lean — one Swift package with only two external dependencies (`GRDB.swift` and `swift-argument-parser`).

### Project Layout
```text
Sources/
├── AgentVaultCore/
│   ├── Adapters/    # SourceAdapter implementations (add new harnesses here)
│   ├── Analytics/   # PriceCatalog, DashboardAnalytics, SessionDetailStore
│   ├── Config/      # VaultConfig (config.yaml)
│   ├── Database/    # GRDB schema, migrations, FTS5 triggers
│   ├── Ingestion/   # SyncEngine incremental cursor sync & embed batching
│   ├── Model/       # Core GRDB record structs
│   ├── Redaction/   # Pre-store secret & PII redactor
│   └── Search/      # EmbeddingHygiene, LocalEmbeddingClient, HybridSearchEngine
├── av/              # CLI executable
└── AgentVaultApp/   # Native macOS SwiftUI app
Skills/agentvault/   # Agent skill definition (SKILL.md)
Tests/               # XCTest suite (redaction, hygiene, search, analytics, paging)
```

### Ways to Help
- **Add a new harness adapter:** Implement `SourceAdapter` (`discover()` and `read(source:fromCursor:machineId:redactor:)`), ensuring every text field passes through `redactor` before returning a `ParsedBatch`, and add redacted fixture tests.
- **Improve redaction rules:** Add regex/entropy detectors and corresponding planted-secret test cases in `Tests/AgentVaultCoreTests/`.
- **Build roadmap features:** Pick up RAG Q&A Chat, Knowledge Graph, or 3D Visualizations — open an issue first to align on design.

### Submitting a PR
1. Fork the repo and create a feature branch (`git checkout -b feat/my-change`).
2. Run `swift build` and `swift test` and confirm all tests pass with zero warnings.
3. Never commit real transcripts, personal paths, or unredacted fixtures.
4. Open a pull request describing what changed and how you tested it.

---

## License

MIT — see [LICENSE](LICENSE).
