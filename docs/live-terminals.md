# Live agent terminals

A managed terminal belongs to the Mac that started it. Choose that Mac when you want to return to a running agent. Closing a viewer detaches it. Logging out or restarting the terminal host ends its processes.

## Set up the host

On each Mac that will run agents, open the AgentVault repository in a shell with Python 3.11 or later and the desired harness executables on PATH. Install the per-user login service, giving it the location of your agent configuration vault:

```sh
sh Tools/TerminalHost/install.sh /absolute/path/to/your/vault
"$HOME/.local/bin/agentvault-term" catalog
"$HOME/.local/bin/agentvault-term" list
```

The installer stores the host and its Python environment under the user's Library/Application Support/AgentVault/TerminalHost directory. Reinstalling restarts the service and ends active sessions. Finish them first. To remove the service, run `sh Tools/TerminalHost/uninstall.sh`. The uninstaller retains session metadata.

## Choose a configured agent

Agent Dock supplies the names, roles, harnesses and models on each Mac. Maintain the agent definition in the host vault, compile the organization roster with `secondbrain org compile`, then refresh the picker. On that Mac, `agent-dock roster --vault /path/to/vault --json` lets you inspect the same roster. Install and sign in to the agent's configured harness on the host.

Open Terminals, choose the host and select an agent to launch. Pick an existing session to return to its process. A terminal and a historical transcript serve different purposes. The Live Terminals view accepts keyboard input after you take control. The transcript viewer reads archived agent messages.

## Using Ghostty

Start the managed session at an idle Ghostty prompt or attach Ghostty to a session you created in AgentVault. A program already running in an ordinary Ghostty tab still owns its original terminal. Finish its work or use the agent's own resume feature when moving to a managed session.

With `$HOME/.local/bin` on PATH, run `agentvault-term new` for a shell or `agentvault-term new --agent NAME` for a roster agent. Press Ctrl-] to detach. Use `agentvault-term list`, then `agentvault-term attach ID` to return. Ctrl-^ takes control. To make new Ghostty tabs managed by default, set Ghostty's `command` to the absolute path of your installed `agentvault-term` followed by `new`. Remove that setting to resume ordinary tabs.

## Using Vision Pro

Select a terminal from the host running the agent. Open its native window beside the immersive timeline. Move the terminal with the window handle and take control when you want to type. Keep a second terminal open to follow another agent. Return to the timeline controls for playback.

## Pair another Mac or headset

First connect both devices to your tailnet and start the local terminal host on the Mac that will run agents. From the repository root, prepare and run the optional remote gateway:

```sh
python3 -m venv "$HOME/.local/share/agentvault-terminal-gateway"
gateway_python="$HOME/.local/share/agentvault-terminal-gateway/bin/python"
"$gateway_python" -m pip install -r Tools/TerminalGateway/requirements.txt
"$gateway_python" Tools/TerminalGateway/gateway.py serve --bind "$(tailscale ip -4)"
```

Keep this process running for remote access. In a second shell set the same `gateway_python` variable and use the local owner commands:

```sh
"$gateway_python" Tools/TerminalGateway/gateway.py offer
"$gateway_python" Tools/TerminalGateway/gateway.py list
```

Use the host's tailnet address, gateway port (default 54739), certificate fingerprint and one-time challenge in the client's pairing form. Compare the pending device and requested permissions on the host. Run `approve DEVICE_ID` in place of `list` to accept it, or `revoke DEVICE_ID` to close its connections and withdraw its grants. Use a view-only grant for a display that only follows output. Control enables typing in an existing session. Launch enables starting configured agents. A saved archive-sync connection has independent credentials.

## Developer integration

The per-user host owns the child processes and terminal state. Ghostty and the Mac client each open a local socket. For remote clients, the gateway authenticates the device, enforces the operation's grant, and forwards requests to the same socket. The host arbitrates input and resize across viewers. See the [wire operations and frame limits](../Tools/TerminalHost/PROTOCOL.md).

For a new harness, implement its interactive adapter in Agent Dock, have Dock advertise it in the roster, and verify its effective model when launched inside an existing terminal. Keep persona prompts and credentials on the executing Mac. For a new viewer, use a separate attachment for each session window. Apply a redraw on attach and ordered incremental output thereafter. Obtain a writer lease before forwarding keystrokes or resize. After reconnect, display the restored screen and request control again.

## Verify a development build

From the repository root on a Mac with Xcode installed, create a temporary test environment and run both the host tests and the Swift suite:

```sh
test_dir=$(mktemp -d)
python3 -m venv "$test_dir/venv"
test_python="$test_dir/venv/bin/python"
"$test_python" -m pip install -r Tools/TerminalHost/requirements.txt -r Tools/TerminalGateway/requirements.txt
"$test_python" scripts/test-terminal-services.py
AGENTVAULT_TEST_HOST_PYTHON="$test_python" swift test
```

The service checks run against temporary sockets and keys. They exercise a real PTY, writer transfer, restored terminal output, native transport and device pairing. The environment variable enables the Swift UI attachment test against the test host. For a cross-device acceptance check, run a configured agent on each of two Macs, open both from the headset during timeline playback and send distinct prompts. Confirm delivery at the corresponding host. Detach, reconnect, and verify that each running agent retains its screen and session identity.
