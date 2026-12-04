#!/bin/sh
set -eu
if [ "$#" -ne 1 ] || [ ! -d "$1" ]; then
  echo "Usage: $0 /absolute/path/to/vault" >&2
  exit 2
fi
src=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
vault=$(cd -- "$1" && pwd -P)
state="$HOME/Library/Application Support/AgentVault/TerminalHost"
bin="$state/bin"
label=com.agentvault.terminalhost
plist="$HOME/Library/LaunchAgents/$label.plist"
umask 077
mkdir -p "$bin" "$HOME/Library/LaunchAgents" "$HOME/.local/bin"
# Install code and dependencies before replacing the LaunchAgent.
python3 -m venv "$state/venv"
"$state/venv/bin/python" -m pip install -r "$src/requirements.txt"
for file in host.py terminal.py catalog.py common.py spawn.py agentvault-term; do
  install -m 0755 "$src/$file" "$bin/$file"
done
"$state/venv/bin/python" - "$plist" "$state" "$vault" "$PATH" <<'PY'
import os, plistlib, sys
plist, state, vault, path = sys.argv[1:]
with open(plist + ".new", "wb") as f:
    plistlib.dump(dict(Label="com.agentvault.terminalhost",
                       ProgramArguments=[state+"/venv/bin/python", state+"/bin/host.py", "--vault", vault],
                       EnvironmentVariables={"PATH": path}, KeepAlive=True, RunAtLoad=True,
                       ProcessType="Interactive", Umask=0o077), f)
os.replace(plist + ".new", plist)
PY
link="$HOME/.local/bin/agentvault-term"
if [ -e "$link" ] && [ ! -L "$link" ]; then
  echo "Existing $link prevents installing CLI symlink." >&2
  exit 1
fi
ln -sfn "$bin/agentvault-term" "$link"
domain="gui/$(id -u)"
launchctl bootout "$domain/$label" 2>/dev/null || true
launchctl bootstrap "$domain" "$plist"
printf 'Installed %s\n' "$link"
