#!/usr/bin/env python3
"""Per-user PTY owner. All PTY and lease mutations run on one asyncio loop."""
import argparse
import asyncio
import base64
import binascii
from collections import deque
import ctypes
import errno
import fcntl
import json
import os
from pathlib import Path
import pwd
import signal
import socket
import sqlite3
import stat
import struct
import subprocess
import sys
import termios
import time
import uuid

from catalog import Dock, Fault, digest
from common import DEFAULT_DIR, MAX_FRAME, encoded
from terminal import Terminal


def uid():
    return str(uuid.uuid4())


def require(ok, code, message):
    if not ok:
        raise Fault(code, message)


def string(q, key):
    s = q.get(key)
    require(isinstance(s, str) and 0 < len(s) <= 512 and "\0" not in s,
            "invalid_request", f"Invalid {key}.")
    return s


def size(q):
    rows, cols = q.get("rows", 24), q.get("cols", 80)
    require(type(rows) is int and type(cols) is int and 1 <= rows <= 100 and 1 <= cols <= 240,
            "invalid_size", "Grid must be 1-100 rows and 1-240 columns.")
    return rows, cols


def winsize(fd, rows, cols):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


def same_user(sock):
    if sys.platform == "darwin":
        user = ctypes.c_uint()
        group = ctypes.c_uint()
        return (ctypes.CDLL(None).getpeereid(sock.fileno(), ctypes.byref(user), ctypes.byref(group)) == 0
                and user.value == os.getuid())
    cred = sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
    return struct.unpack("3i", cred)[1] == os.getuid()


class Session:
    def __init__(self, host, meta, command, cwd):
        self.host, self.meta = host, meta
        self.loop = asyncio.get_running_loop()
        self.seq = self.floor = self.bytes = 0
        self.history = deque()
        self.lease = self.owner = None
        self.writes = deque()
        self.fd, slave = os.openpty()
        try:
            self.screen = Terminal(meta["rows"], meta["cols"], self.reply)
            winsize(slave, meta["rows"], meta["cols"])
            os.set_blocking(self.fd, False)
            self.proc = subprocess.Popen(
                [sys.executable, str(Path(__file__).with_name("spawn.py")), *command],
                stdin=slave, stdout=slave, stderr=slave, cwd=cwd,
                env=host.env | {"PWD": str(cwd)}, start_new_session=True)
        except BaseException:
            os.close(self.fd)
            raise
        finally:
            os.close(slave)
        self.loop.add_reader(self.fd, self.output)
        self.loop.call_later(.1, self.reap)

    def reap(self):
        if self.proc.poll() is None:
            self.loop.call_later(.1, self.reap)
            return
        # Drain pending bytes even when descendants inherited the slave.
        while self.fd is not None and self.output():
            pass
        self.close_fd()
        self.revoke()
        self.meta.update(status="exited", exit_code=self.proc.returncode, last_activity=time.time())
        self.host.save(self.meta)
        self.host.trim()

    def close_fd(self):
        if self.fd is not None:
            self.loop.remove_reader(self.fd)
            self.loop.remove_writer(self.fd)
            os.close(self.fd)
            self.fd = None
        self.writes.clear()

    def revoke(self):
        self.owner = self.lease = None
        self.meta["controller"] = None
        self.writes = deque((key, data) for key, data in self.writes if key is None)

    def reply(self, data):
        if sum(len(b) for _, b in self.writes) < 65536:
            self.write(None, data)

    def write(self, lease, data):
        require(self.fd is not None, "session_ended", "The terminal has ended.")
        require(sum(len(b) for _, b in self.writes) + len(data) <= 131072,
                "input_busy", "Terminal input buffer is full.")
        if data:
            self.writes.append((lease, data))
            self.flush()

    def flush(self):
        while self.writes:
            lease, data = self.writes[0]
            try:
                n = os.write(self.fd, data)
            except BlockingIOError:
                self.loop.add_writer(self.fd, self.flush)
                return
            except OSError:
                self.close_fd()
                return
            if n < len(data):
                self.writes[0] = lease, data[n:]
            else:
                self.writes.popleft()
        self.loop.remove_writer(self.fd)

    def output(self):
        try:
            data = os.read(self.fd, 8192)
        except BlockingIOError:
            return False
        except OSError as e:
            if e.errno != errno.EIO:
                raise
            data = b""
        if not data:
            self.close_fd()
            return False
        self.meta["last_activity"] = time.time()
        display = self.screen.feed(data)
        if display:
            self.seq += 1
            self.history.append((self.seq, display))
            self.bytes += len(display)
            while self.bytes > 131072 or len(self.history) > 512:
                self.floor, old = self.history.popleft()
                self.bytes -= len(old)
        return True

    def resize(self, rows, cols):
        winsize(self.fd, rows, cols)
        self.screen.resize(rows, cols)
        self.meta.update(rows=rows, cols=cols)
        self.seq += 1
        self.floor = self.seq
        self.history.clear()
        self.bytes = 0


class Host:
    def __init__(self, args):
        self.state = args.state_dir
        self.state.mkdir(mode=0o700, parents=True, exist_ok=True)
        info = self.state.lstat()
        require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & 0o077,
                "unsafe_directory", "State directory must be owner-only.")
        self.lock = open(self.state / "host.lock", "a")
        fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.db = sqlite3.connect(self.state / "host.sqlite3")
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS identity (id TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS sessions
              (id TEXT PRIMARY KEY, request TEXT UNIQUE, signature TEXT, meta TEXT);
        """)
        with self.db:
            identity = self.db.execute("SELECT id FROM identity").fetchone()
            self.id = identity[0] if identity else uid()
            if not identity:
                self.db.execute("INSERT INTO identity VALUES (?)", (self.id,))
            for (raw,) in self.db.execute("SELECT meta FROM sessions"):
                m = json.loads(raw)
                if m["status"] in ("running", "starting"):
                    m.update(status="interrupted", controller=None)
                    self.save(m)
        self.generation = uid()
        self.live = {}
        self.clients = set()
        user = pwd.getpwuid(os.getuid())
        self.shell = args.shell or user.pw_shell or "/bin/sh"
        self.env = {k: os.environ[k] for k in ("PATH", "TMPDIR", "SSH_AUTH_SOCK", "LANG", "LC_ALL")
                    if k in os.environ}
        self.env.update(HOME=user.pw_dir, USER=user.pw_name, LOGNAME=user.pw_name, SHELL=self.shell,
                        TERM="xterm-256color", LANG=self.env.get("LANG") or "en_US.UTF-8")
        self.env.setdefault("PATH", "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
        self.dock = Dock(args.vault, args.dock, self.env)

    def save(self, m):
        with self.db:
            self.db.execute("UPDATE sessions SET meta=? WHERE id=?", (json.dumps(m), m["id"]))

    def trim(self):
        ended = [k for k, v in self.live.items() if v.meta["status"] == "exited"]
        for k in ended[:-8]:
            del self.live[k]

    def sessions(self):
        items = [self.live[key].meta if key in self.live else json.loads(raw)
                 for key, raw in self.db.execute("SELECT id,meta FROM sessions ORDER BY rowid DESC")]
        return items

    def receipt(self, request, signature):
        row = self.db.execute("SELECT id,signature,meta FROM sessions WHERE request=?", (request,)).fetchone()
        if row:
            require(signature == row[1], "request_conflict", "Request ID belongs to a different launch.")
            return self.live[row[0]].meta if row[0] in self.live else json.loads(row[2])

    async def new(self, q):
        request = string(q, "request_id")
        signature = digest(q)
        prior = self.receipt(request, signature)
        if prior:
            return prior
        rows, cols = size(q)
        row = {}
        if "agent" in q:
            require(q.get("host_id") == self.id and q.get("vault_id") == self.dock.vault_id,
                    "wrong_host", "Host or vault selection changed.")
            agent = string(q, "agent")
            agents, revision = await self.dock.catalog()
            prior = self.receipt(request, signature)
            if prior:
                return prior
            require(string(q, "revision") == revision, "catalog_changed", "Refresh catalog and confirm selection.")
            row = next((r for r in agents if r["name"] == agent), None)
            require(row is not None, "unknown_agent", "Agent is absent from the roster.")
            require(row["available"], "agent_unavailable", row["unavailable_reason"])
            require("cwd" not in q, "invalid_request", "Dock sets the agent's working directory.")
            argv = self.dock.argv(row)
            command, cwd = [argv[0], *argv], self.dock.vault
        else:
            cwd = Path(string(q, "cwd") if "cwd" in q else self.env["HOME"])
            require(cwd.is_absolute() and cwd.is_dir(), "invalid_cwd", "Use an existing absolute directory.")
            command = [self.shell, "-" + Path(self.shell).name]
        now = time.time()
        m = dict(id=uid(), generation=self.generation, host_id=self.id, title=row.get("name", "Shell"),
                 agent=row.get("name"), runtime=row.get("runtime"), model=row.get("model"), status="starting",
                 controller=None, rows=rows, cols=cols, created_at=now, last_activity=now, exit_code=None)
        with self.db:
            self.db.execute("INSERT INTO sessions VALUES (?,?,?,?)", (m["id"], request, signature, json.dumps(m)))
        try:
            self.live[m["id"]] = Session(self, m, command, cwd)
            m["status"] = "running"
        except OSError:
            m["status"] = "failed"
        self.save(m)
        return m

    async def client(self, reader, writer):
        self.clients.add(writer)
        connection = Connection(self)
        try:
            if not same_user(writer.get_extra_info("socket")):
                return
            while line := await reader.readline():
                try:
                    require(line.endswith(b"\n") and len(line) <= MAX_FRAME, "invalid_frame", "Invalid frame.")
                    q = json.loads(line)
                    require(isinstance(q, dict), "invalid_request", "Expected a JSON object.")
                    result = {"ok": True, **await connection.dispatch(q)}
                except Fault as e:
                    result = dict(ok=False, error=e.code, message=str(e))
                except (ValueError, TypeError, OSError):
                    result = dict(ok=False, error="invalid_request", message="Invalid or unavailable operation.")
                data = json.dumps(result, separators=(",", ":")).encode() + b"\n"
                if len(data) > MAX_FRAME:
                    data = b'{"ok":false,"error":"frame_limit","message":"Response exceeds frame limit."}\n'
                writer.write(data)
                await writer.drain()
        except (ConnectionError, ValueError, BrokenPipeError):
            pass
        finally:
            self.clients.discard(writer)
            connection.detach()
            writer.close()


class Connection:
    def __init__(self, host):
        self.host = host
        self.s = None
        self.label = ""
        self.seq = 0

    def detach(self):
        if self.s and self.s.owner is self:
            self.s.revoke()
        self.s = None

    async def dispatch(self, q):
        op = string(q, "op")
        h = self.host
        identity = dict(host_id=h.id, vault_id=h.dock.vault_id)
        if op == "hello":
            require(q.get("version", 1) == 1, "unsupported_version", "Host supports version 1.")
            return dict(**identity, generation=h.generation, version=1, max_frame=MAX_FRAME)
        if op == "list":
            return dict(sessions=h.sessions())
        if op == "catalog":
            agents, revision = await h.dock.catalog()
            return dict(**identity, agents=agents, revision=revision)
        if op == "new":
            allowed = {"op","request_id","host_id","vault_id","revision","agent","rows","cols","cwd"}
            require(not q.keys() - allowed, "invalid_request", "Unknown launch field.")
            return dict(session=await h.new(q))
        if op == "detach":
            self.detach()
            return {}
        if op == "attach":
            require(string(q, "generation") == h.generation, "stale_generation", "Host has restarted.")
            s = h.live.get(string(q, "session_id"))
            require(s is not None, "session_unavailable", "Session screen is unavailable.")
            label = string(q, "label")
            self.detach()
            self.s, self.label, self.seq = s, label, s.seq
            return dict(session=s.meta, data=encoded(s.screen.checkpoint()), seq=s.seq)
        s = self.s
        require(s is not None, "not_attached", "Attach to a session first.")
        if op == "snapshot":
            self.seq = s.seq
            return dict(session=s.meta, data=encoded(s.screen.checkpoint()), seq=s.seq)
        if op == "read":
            reset = self.seq < s.floor
            data = s.screen.checkpoint() if reset else b"".join(chunk for seq, chunk in s.history if seq > self.seq)
            self.seq = s.seq
            return dict(session=s.meta, data=encoded(data), seq=s.seq, reset=reset, controls=(s.owner is self))
        require(s.fd is not None, "session_ended", "The terminal has ended.")
        if op == "take_control":
            s.revoke()
            s.owner, s.lease, s.meta["controller"] = self, uid(), self.label
            return dict(lease=s.lease)
        require(s.owner is self and q.get("lease") == s.lease, "stale_lease", "Take control to write.")
        if op == "release":
            s.revoke()
        elif op == "resize":
            require("rows" in q and "cols" in q, "invalid_size", "Both dimensions required.")
            s.resize(*size(q))
        elif op == "input":
            try:
                data = base64.b64decode(q.get("data", None), validate=True)
            except (binascii.Error, ValueError, TypeError):
                raise Fault("invalid_input", "Expected base64 input.")
            require(len(data) <= 32768, "invalid_input", "Input limit is 32768 bytes.")
            s.write(s.lease, data)
        else:
            raise Fault("unknown_operation", "Unsupported operation.")
        return {}


async def main(args):
    os.umask(0o077)
    h = Host(args)
    path = h.state / "host.sock"
    path.unlink(missing_ok=True)
    server = await asyncio.start_unix_server(h.client, path=str(path), limit=MAX_FRAME)
    os.chmod(path, 0o600)
    stop = asyncio.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        asyncio.get_running_loop().add_signal_handler(sig, stop.set)
    async with server:
        await stop.wait()
        server.close()
        for client in tuple(h.clients):
            client.close()
    for s in h.live.values():
        s.close_fd()
    path.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--state-dir", type=Path, default=DEFAULT_DIR)
    parser.add_argument("--vault")
    parser.add_argument("--dock")
    parser.add_argument("--shell")
    asyncio.run(main(parser.parse_args()))
