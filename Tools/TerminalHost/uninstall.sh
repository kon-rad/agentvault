#!/bin/sh
set -eu
label=com.agentvault.terminalhost
state="$HOME/Library/Application Support/AgentVault/TerminalHost"
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$label.plist"
link="$HOME/.local/bin/agentvault-term"
if [ "$(readlink "$link" || true)" = "$state/bin/agentvault-term" ]; then rm -f "$link"; fi
rm -rf "$state/bin" "$state/venv"
echo "Retained session metadata in $state"
