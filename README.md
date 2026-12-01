# AgentVault

Private local AI session vault and hybrid search engine for macOS.

## Harnesses supported
- Claude Code (`~/.claude/projects/`)
- Codex (`~/.codex/sessions/`)
- Hermes (`state.db` across `~/.hermes/` and profiles)
- pi-agent (`~/.pi/agent/sessions/`)
- Antigravity (`~/.gemini/antigravity-cli/brain/`)

## Build & Test
```bash
swift build
swift test
```

## Quick Start (Local Ingest & App)
```bash
# 1. Ingest all local sessions (and embed prose if an embedding server is running)
swift run av sync

# 2. Check vault status
swift run av status

# 3. Search from CLI
swift run av q "your query"
swift run av q "your query" --exact
swift run av q "your query" --semantic

# 4. Launch the macOS app (List + Search views)
swift run AgentVaultApp
```
Data is stored in `~/Library/Application Support/AgentVault/vault.sqlite` (`0600`, WAL mode, excluded from Time Machine).

## Semantic Search with Ollama or MLX

`AgentVault` uses a local embedding server for similarity search and automatically falls back to FTS5 exact search if the server is offline.

### Option A: Ollama (default)
```bash
ollama pull nomic-embed-text
ollama serve
```
Default endpoint: `http://127.0.0.1:11434/api/embed` with model `nomic-embed-text` (or `bge-m3`).

To backfill embeddings later or use another model:
```bash
swift run av embed --model nomic-embed-text
```

### Option B: MLX (OpenAI-compatible `/v1/embeddings`)
`LocalEmbeddingClient` also supports any OpenAI-compatible `/v1/embeddings` server (such as `mlx-embeddings`, LM Studio, or `llama.cpp`):
1. Start your MLX embeddings server on localhost (e.g. `http://127.0.0.1:8080/v1/embeddings`).
2. Point `EmbeddingConfig(endpointURL: ..., model: ..., isOpenAICompatible: true)` at it.

## Skill installation
```bash
ln -s "$(pwd)/Skills/agentvault" ~/.claude/skills/agentvault
```
