# AgentVault

**Your private, local-first archive, analytics dashboard, and hybrid semantic search engine for every AI coding agent session on your Mac.**

AgentVault ingests transcripts from **Claude Code**, **Codex**, **Hermes**, **pi-agent**, and **Antigravity (`agy`)** into a single, pre-redacted SQLite database (`WAL` + `FTS5` + `Float16` vector embeddings) on your own computer. It ships as a native **macOS SwiftUI app**, an **Apple Vision Pro (`visionOS 2+`) spatial app**, a fast **`av` CLI**, and an **Agent Skill** so your agents can recall past decisions, fixes, and context across every harness you use.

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

## Explore a repository on Mac and Vision Pro

Open **Code → Add Repository** and choose a local folder or paste a public GitHub repository URL. Use the repository selector to switch trees, **Update GitHub** to fetch the latest default-branch commit, or **Refresh** for a local folder. The indexed commit appears at the bottom right on both platforms. Drag to orbit, Shift-drag to pan, and scroll or pinch to zoom. All folders start expanded. Double-click a folder to collapse or reopen it. **Find Path** opens nested entries directly.

On Apple Vision Pro, open **Code** after pairing with the Mac in **Settings**. Select a repository to explore its indexed tree and select a file to read its metadata and preview. **Find path** locates nested files and folders. Add or refresh repositories on the Mac, then use the refresh button on the headset to load the latest completed index. Keep the Mac companion running and reachable while browsing. Choose **Enter Immersive Space** to place the repository in your room. Pinch and drag a filename, page or grab rail to move the whole tree. Pinch with both hands to scale and rotate in three dimensions. **Recenter** restores the starting pose.

Each directory has a vertical trunk. Its child folders branch out to their own trunks. Its immediate files sit side by side on one horizontal rail, in filename order. Each full filename rises at 45° from its position on the rail, and a translucent page hangs straight down from the same point. A 60-line file has the proportions of a US Letter page. Select a label or page to inspect the file. After orbiting, **Space branches in this view** arranges the rails and angled names for your new viewing angle.

Choose **Show code** in Spiral Tree or Memory Palace, then select a text file and use the code page controls to read its complete contents. Unselected files may show a bounded preview. The paired Mac must run the same updated companion for complete-file reads. The Mac stores a metadata snapshot. Local files open from the working folder and GitHub files open at the indexed commit. GitHub indexing uses the Mac's Git executable and needs a network connection. Text previews show up to 256 KiB and line counts cover text files up to 8 MiB. Code filters build output, installed dependencies and generated lockfiles from local folders, GitHub trees and older saved indexes. Source manifests and authored configuration remain visible. Code snapshots stay outside transcript search and sync.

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

For interactive agent processes shared by Ghostty, macOS and Apple Vision Pro, see [Live terminals](docs/live-terminals.md).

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
- **Sessions:** Browse and filter every session by Harness, Machine, Project, Model, Date Range, Errors-only, and Subagents; sort by Newest, Tokens, or Cost. Click any row to open it in Transcripts.
- **Transcripts:** Read full redacted sessions with a persistent searchable sidebar for one-click switching. Includes a sticky metadata/cost header (with harness and machine badges), **Copy resume command**, **Reveal source file**, **Open in Terminal**, `Prose only` / `Prose + tools` / `Everything` filter, collapsed thinking blocks (+ "Expand all"), expandable tool pills with lazy `>64KB` decompression, highlighted `[REDACTED:...]` badges, a clickable minimap rail with jump buttons (Next User / Next Error / Search Hit), per-turn Raw JSON disclosure, and a collapsible session `meta_json` drawer.
- **Search:** Instant 150 ms debounced search in **Hybrid (RRF)**, **Exact (FTS5)**, or **Semantic (Cosine)** mode, with Project, Turn Kind, and Date Range filters. Click any result to jump straight to that exact turn in Transcripts.
- **Settings:** Switch between **Local** (Ollama / MLX / LM Studio presets) and **Remote** (OpenAI / OpenRouter presets + Bearer API key) embedding providers, run a live **Test Connection** check, configure friendly **Machine** display names, manage **External Source Adapters**, pair with **Apple Vision Pro Companion Sync** (6-digit pairing code + Bonjour/Tailscale status), and **Save & Apply** without restarting the app.

---

## Apple Vision Pro (`visionOS 2+`)

AgentVault includes a native visionOS companion app (`VisionOS/`) that syncs wirelessly from your Mac while `AgentVaultApp` is open (or via `av serve`) and lets you step directly from a 2D glass window into a room-scale 3D Immersive Space.

### Highlights
- **Hybrid Thin-Replica Sync (Bonjour + Tailscale):** Instead of copying a multi-GB `vault.sqlite`, the embedded macOS `VaultSyncServer` (`_agentvault._tcp` on LAN + Tailscale fallback, authenticated via a 6-digit pairing code & Keychain bearer token) serves an LZFSE-compressed thin SQLite replica (size depends on the archive) (all sessions, usage, limits, 3D embedding graph, and a 30-day compact timeline) plus 15-second incremental deltas. Full untruncated transcripts and FTS5/hybrid search stream on demand from your Mac.
- **2D Glass Window → Mixed / Progressive `ImmersiveSpace`:** Launch into a native 7-tab visionOS `TabView` (`Overview`, `Timeline`, `Embedding Space`, `Sessions`, `Transcripts`, `Search`, `Settings`), then tap **Enter Immersive Space** (or say *"enter immersive space"*) to open a Mixed passthrough / Digital Crown Progressive space hosting:
  - **3D Process Timeline (`RealityView` + `LowLevelMesh`):** 2.8m room-scale session ribbon wall with batched per-harness geometry, event bars, an animated playhead, native eye-gaze hover + `SpatialTapGesture` selection, and a floating 2D transcript inspector card.
  - **3D Embedding Space (`RealityView` + `LowLevelMesh`):** Floating 3D UMAP constellation of indexed passages where pinching any passage illuminates its exact cosine-neighbor beams and opens its passage detail card.
- **Native gestures:** gaze-targeted move, two-hand zoom/rotation, pinch selection and double-pinch focus; targeted SwiftUI gestures on all supported systems.
- **Spatial Voice Control (`ArgoSpeech` + Local/Remote LLM):** On-device `ArgoSpeech` STT + `VoiceFastPath` (~1 ms offline) + Mac Ollama/MLX command translation with spatial verbs (*"enter immersive space"*, *"switch to embedding space"*, *"bring closer"*, *"scale up"*, *"reset room"*, *"exit immersive"*) and one-tap Undo. Live words appear in an observed speech bubble with microphone and processing feedback. Natural-language translation uses the paired Mac's authenticated companion endpoint; the model port and its API key stay on the Mac.

Both the windowed timeline and immersive archive use gaze-targeted system drag, magnify and rotation gestures. Look at a ribbon or the blue grab rail, pinch and drag with either hand to move; use two pinches to spread/squeeze for zoom and rotate the archive. A quick pinch selects a ribbon, double-pinch focuses it, and Reset View restores placement. Controls do not match the archive's navigation target component. The scene stays where released, and sync waits until manipulation ends before replacing hit targets. Gesture baselines are cumulative, with cancellation cleanup and independent pan/zoom/rotation updates. The archive does not run a global raw-hand detector or the object-manipulation component that trapped on the tested xrOS 26.5 device. [Apple's targeted-gesture sample](https://developer.apple.com/documentation/realitykit/transforming-realitykit-entities-with-gestures) explains this interaction pattern. Physical ergonomic acceptance is recorded separately from SDK builds.

The Timeline tab includes an interactive 3D preview and shares its state with the immersive timeline. Both expose the desktop time presets (15m, 1h, 6h, 24h, 7d, 30d), custom ranges, subagents, harness/category filters, 1x/10x/60x/300x playback, density scrubber, time labels and session selection. The default window is six hours ending at the latest cached event. Sync preserves the selected window and playhead. Older custom windows fetch paginated compact events from the Mac, and full transcripts load every page rather than stopping at 300 events. Pinching a ribbon selects the nearest event and opens an independent tall transcript window after the double-pinch focus interval. Session list selections also open a column. Each session has its own window and full paginated transcript, so opening another leaves the first in place. Move and resize columns with native window controls; use two-hand text zoom or the text-size buttons. visionOS restores scene identity and placement, while each column stores its own text size. Harnesses are direct multi-select toggle tabs; time presets have full labels in a larger control panel.

Replica checkpoints persist in SQLite and are bound to the authenticated Mac. Relaunch uses the cached replica and resumes incremental sync; it does not depend on which harness is selected or whether that filter has sessions. New events are paginated by source event ID, including backdated imports and more than 10,000 events between syncs. A snapshot includes its source cursor, avoiding client clock skew. Snapshot replacement validates the incoming database and checkpoints/closes old SQLite connections before replacing their files. Older companions remain readable, but the history-window endpoint and ID cursor require an updated Mac companion.

The RealityKit renderer uses native gaze/pinch targets and a bounded room depth. It is distinct from the desktop Metal renderer: pixel-identical shading, close-zoom transcript tiles and desktop camera gestures are not promised. Visual readability, headset frame rate and physical hand ergonomics require device acceptance; passing SDK builds does not establish those outcomes.

### Building `AgentVaultVisionOS`

Requires **Xcode** with the **visionOS SDK** and **XcodeGen** (`brew install xcodegen`):

```bash
cd VisionOS
xcodegen generate

# Build for visionOS Simulator
xcodebuild -project AgentVaultVisionOS.xcodeproj \
  -scheme AgentVaultVisionOS \
  -destination 'generic/platform=visionOS Simulator' \
  build

# Open in Xcode for physical-device signing and launch
open AgentVaultVisionOS.xcodeproj
```

On Vision Pro, open **Settings > General > Remote Devices**. Pair the headset in Xcode's **Device Hub** (or **Window > Devices and Simulators** in older versions), enable **Developer Mode** under **Privacy & Security**, and restart when prompted. In **Xcode > Settings > Accounts**, sign in with your development account. Choose your Team under the target's **Signing & Capabilities**, select the paired headset as the run destination, and press **Command-R**.

The companion must remain running on the Mac. Use the desktop app's Settings, or run the CLI from the repository root with the desktop companion stopped:

```bash
cd ..
swift run av serve --pair
```

Keep the headset and Mac on the same Wi-Fi and allow **Local Network** access for AgentVault on both devices. In the headset app's Settings, Bonjour finds reachable Macs automatically and selects the Mac when exactly one is available. Enter its six-digit code and select **Pair & Sync**. Internet and Tailscale are not required for LAN pairing. Use **Find Macs Again** after changing permission or Wi-Fi. If discovery is unavailable, enable **Enter Mac address manually**, enter the Mac's LAN address or `.local` hostname and port `8742`. The Tailscale fallback is optional and used only when explicitly configured. `--pair` rotates existing credentials. Run one listener on that port.

For an opt-in live Bonjour discovery and pairing check on a Mac with local-network permission, run `AGENTVAULT_TEST_BONJOUR=1 swift test --filter liveBonjourDiscovery`. The ordinary test suite skips this network-dependent check.

**Build status, 2026-12-03:** the full Simulator app build, unsigned physical-device SDK build and macOS tests pass locally with Xcode 27.2. Required microphone, speech, hands, local-network, Bonjour, local ATS and multiple-scene declarations persist through XcodeGen regeneration. A signed headset install and launch remain unverified. Development installation requires a signed-in Xcode development account and paired Vision Pro. A runnable visionOS Simulator also requires installing its runtime separately from the SDK.

ArgoSpeech is resolved from a pinned public Git revision through the journal repository's root Swift package, so builds do not require a private vault checkout. P1-P6 source exists, but full acceptance remains open, including delta catch-up correctness, replica replacement, transcript pagination, discovery identity, voice playback dispatch and physical spatial performance. Snapshot size and sustained frame rate require real-archive/device measurements.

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

### Machine Display Names & External Source Adapters (`config.yaml`)

Map raw machine IDs to human-readable labels (also editable in **Settings → Machines**) and register external sync scripts (remote servers, databases, or custom harnesses) without committing personal scripts to the repository:

```yaml
# ~/Library/Application Support/AgentVault/config.yaml
machines:
  mac-studio: "Mac Studio"
  devbox: "Linux Build Box"

external_sources:
  - name: "remote-archive"
    command: "~/.local/share/agentvault/sync_remote.py"
    args: ["--host", "devbox"]
    enabled: true
    interval_seconds: 900
```

See [docs/custom-adapters.md](docs/custom-adapters.md) for the full adapter guide and agent-readable instructions for building your own native Swift or external script adapters.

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
swift run av sync [--rebuild] [--no-embed] [--local-only] # Incremental ingest and one embedding page
swift run av embed [--model <name>] [--json]    # Resume backfill across all harnesses
swift run av status                             # Session, event, embedded chunk and issue totals
swift run av q "database migration strategy"    # Hybrid (RRF) search (default)
swift run av q "SQLITE_BUSY" --exact            # Exact FTS5 search for symbols/errors/paths
swift run av q "how did we design auth" --semantic
swift run av show <session-key> [--thinking] [--tools] [--json]
swift run av project <path> [--since YYYY-MM-DD]
swift run av stats [--days 30] [--by harness|model|project]
swift run av serve [--port 8742] [--days 30] [--pair]     # Vision Pro companion sync server (HTTP + Bonjour)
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
- [x] **3D Visualizations & Hand Tracking:** Native Metal **3D Process Timeline** & **3D Embedding Space** (exact cosine neighbor graph + 3D UMAP) with webcam Vision hand-tracking gestures.
- [x] **Voice Control:** App-wide on-device `ArgoSpeech` STT + local/remote LLM command translation + live HUD & Undo.
- **Native gestures:** gaze-targeted move, two-hand zoom/rotation, pinch selection and double-pinch focus; targeted SwiftUI gestures on all supported systems.
- [ ] **RAG Q&A Chat:** Conversational question-answering over your entire multi-harness vault with grounded citations linking directly to the exact session and turn (`seq`).
- [ ] **Knowledge Graph:** Automatic extraction of projects, files, concepts, decisions, and recurring errors across sessions into an interactive, queryable graph.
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
│   ├── Search/      # EmbeddingHygiene, LocalEmbeddingClient, HybridSearchEngine, CosineUMAP
│   ├── Sync/        # VaultThinSnapshotBuilder, VaultSyncServer (macOS), VaultRemoteClient
│   └── Voice/       # VoiceAudioRecorder, VoiceSTTBridge, VoiceLLMClient, VoiceCommandValidator
├── AgentVaultTimeline/
│   ├── Data/        # TimelineStore, LanePacker, TimelineModels
│   ├── HandTracking/# PinchGestureRecognizer, SpatialHandGestureRecognizer, VisionOSHandTracker
│   ├── Playback/    # TimelinePlayback
│   ├── Rendering/   # macOS Metal renderers & CoreText TranscriptTileCache
│   └── RealityKit/  # visionOS LowLevelMesh TimelineRealityScene & EmbeddingRealityScene
├── av/              # CLI executable (+ `av serve`)
└── AgentVaultApp/   # Native macOS SwiftUI app
VisionOS/            # XcodeGen spec + AgentVaultVisionOS app (2D tabs, ImmersiveSpace, Voice)
Skills/agentvault/   # Agent skill definition (SKILL.md)
Tests/               # Swift Testing / XCTest suite (redaction, sync, voice, 3D hand gestures)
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

Pairing responses can provide a validated stable Bonjour hostname. New headsets prefer that .local address over an IPv6 literal captured during discovery, so normal address changes can resolve through mDNS. Older companions remain compatible. An existing authenticated endpoint is never replaced by an arbitrary Bonjour advertisement.
