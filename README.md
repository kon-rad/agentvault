# AgentVault

Private local AI session vault and search engine for macOS.

## Harnesses supported
- Claude Code (`~/.claude/projects/`)
- Codex (`~/.codex/sessions/`)
- Hermes (`state.db`)
- pi-agent (`~/.pi/agent/sessions/`)
- Antigravity (`~/.gemini/antigravity-cli/brain/`)

## Build & Test
```bash
swift build
swift test
```

## Skill installation
```bash
ln -s "$(pwd)/Skills/agentvault" ~/.claude/skills/agentvault
```
