# TerminalHost local protocol v1

Use one persistent AF_UNIX stream per viewer at `~/Library/Application Support/AgentVault/TerminalHost/host.sock`. A test host may use `--state-dir`. Each UTF-8 JSON object ends with LF. Send one object with a string `op` and read one reply before the next request. Maximum wire frame including LF is 4 MiB. Every success has `ok:true`. Failures have `ok:false,error:string,message:string`. A framing failure closes the connection. Same-UID peers have local-owner privileges.

| op | Request fields | Success fields |
|---|---|---|
| hello | optional version (integer 1) | version,host_id,vault_id,generation,max_frame |
| list | | sessions (array, newest first) |
| catalog | | agents,revision,host_id,vault_id |
| new | request_id (unique string), optional rows,cols; for shell optional cwd; for configured launch require agent,revision,host_id,vault_id | session |
| attach | session_id,generation,label | session,data,seq |
| read | | session,data,seq,reset,controls (boolean, true if this attachment owns the writer lease) |
| snapshot | | session,data,seq (replacement checkpoint) |
| take_control | | lease |
| release | lease | |
| input | lease,data (base64, max 32768 bytes) | |
| resize | lease,rows,cols | |
| detach | | |

All identifiers and lease tokens are strings. Times are Unix seconds (numbers). Session fields are id,host_id,generation,title,agent,runtime,model,status,controller,rows,cols,created_at,last_activity,exit_code. Agent/runtime/model are null for shells. Controller is a nullable display string. Exit code is nullable integer. Status values are starting, running, exited, interrupted, failed. Catalog rows have name,role,runtime,runtime_label,model,available,unavailable_reason (nullable string). A blank model means harness default.

One attachment per socket. Attach is passive and returns a base64 VT redraw. Poll read (e.g. 30 ms) for base64 VT bytes; seq is a session-local integer watermark tracked by the host. A reset response is a replacement VT redraw, including dimensions in session. An empty data string indicates no output. Apply the checkpoint/deltas at the host grid size. The host handles device queries; native views should transmit only deliberate user input. The host limits forwarded VT commands to its supported display subset. A fresh take_control invalidates all earlier leases; disconnect and detach release ownership. Never replay input. Reissue new only with the same immutable request and ID after an ambiguous response. A stale catalog returns catalog_changed; fetch catalog, confirm selection and use a new ID. Read through final output before closing an exited session.

Gateway must authenticate each peer, bind attach.label, allowlist fields and enforce independent view/control/launch grants. Remote new accepts configured agents only; cwd is local-only. No terminal termination op is exposed.

## Local runtime

Install with `sh Tools/TerminalHost/install.sh /absolute/path/to/vault` on macOS using Python 3.9 or newer. This installs a per-user Python LaunchAgent. Updating or removing it ends its PTYs. Use `uninstall.sh` to unload it and retain the SQLite launch receipts. The persisted host ID survives reinstall as long as the state directory is retained. On daemon restart, active sessions from the previous generation become interrupted. A retry of a reserved request returns that outcome.

The shell uses the account's login shell and the host's configured PATH. Install from a shell where the intended harnesses resolve. Agent Dock handles persona, credentials and harness invocation. To run the host directly, invoke `host.py --state-dir <private-directory> --vault <vault> [--dock <executable>]` with an interpreter containing the pinned requirements. Run the host tests with that interpreter and `-m unittest discover -s Tools/TerminalHost`.

The local shim creates and controls a shell with `agentvault-term new`. Use `new --agent NAME` for a configured launch. `attach ID` opens a passive viewer, `attach --control ID` explicitly takes the writer lease, Ctrl-^ takes control inside a viewer, and Ctrl-] detaches.

The host's pyte-backed projection supports common cursor/erase/edit sequences, SGR colors and styles, alternate screen, cursor application mode, bracketed paste, and UTF-8 wide characters. It handles primary DA and device-status/cursor queries locally. OSC, DCS, graphics, extended keyboard protocols and other unimplemented sequences are filtered. Initial and resized grids support 1–100 rows and 1–240 columns. The primary screen keeps 40 history lines. Output deltas hold at most 128 KiB or 512 chunks per session. Eight ended screens remain attachable in memory; older metadata remains in list. Raw output never enters the session database.
