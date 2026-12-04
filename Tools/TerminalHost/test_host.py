import base64
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import os
import select
import socket
import termios
import subprocess
import sys
import tempfile
import time
import unittest

from host import winsize
from terminal import Terminal

HERE = Path(__file__).resolve().parent


class Viewer:
    def __init__(self, test):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(5)
        try:
            self.sock.connect(str(test.directory / "host.sock"))
        except OSError:
            self.sock.close()
            raise
        self.stream = self.sock.makefile("rwb", buffering=0)
        test.addCleanup(self.close)

    def close(self):
        self.stream.close()
        self.sock.close()

    def ask(self, op, **fields):
        self.stream.write(json.dumps(dict(op=op, **fields)).encode() + b"\n")
        return json.loads(self.stream.readline())

    def call(self, op, **fields):
        result = self.ask(op, **fields)
        assert result["ok"], result
        return result


class DisplayTests(unittest.TestCase):
    def test_split_utf8_alt_styles_and_queries(self):
        replies = []
        t = Terminal(10, 40, replies.append)
        output = bytearray()
        source = "primary\x1b[?1049h\x1b[?2004h\x1b[31m界X\x1b[6n\x1b[c\x1b[6n\x1b]52;c;?\a"
        for b in source.encode():
            output.extend(t.feed(bytes([b])))
        self.assertNotIn(b"[6n", output)
        self.assertNotIn(b"52;", output)
        self.assertEqual(replies, [b"\x1b[1;4R", b"\x1b[?6c", b"\x1b[1;4R"])
        snap = t.checkpoint()
        replica = Terminal(10, 40, self.fail)
        replica.feed(snap)
        self.assertEqual(replica.current[0].display, t.current[0].display)
        self.assertEqual(replica.current[0].buffer[0][0].fg, "red")
        self.assertIn(2004 << 5, replica.current[0].mode)
        replica.feed(b"\x1b[?1049l")
        self.assertTrue(replica.current[0].display[0].startswith("primary"))


    def test_checkpoint_continues_pending_wide_wrap(self):
        t = Terminal(5, 4, self.fail)
        t.feed("AB界".encode())
        replica = Terminal(5, 4, self.fail)
        replica.feed(t.checkpoint())
        for screen in (t, replica):
            screen.feed(b"!")
        self.assertEqual(t.current[0].display, replica.current[0].display)


class HostTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="avh", dir="/tmp")
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name).resolve()
        self.dock = self.directory / "agent-dock"
        self.dock.write_text("""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
d = Path(__file__).parent
if sys.argv[1] == "roster":
    print((d/"roster").read_text())
else:
    print(json.dumps([sys.argv[1:], os.getcwd(), os.tcgetpgrp(0) == os.getpgrp()]), flush=True)
    input()
""")
        self.dock.chmod(0o700)
        self.doc = dict(agents=[dict(name=n, runtime=rt, model=m) for n,rt,m in
                                [("forge","claude","sonnet"),("pilot","codex","gpt"),("off","zen","")]],
                        runtimes=[dict(id=rt, installed=ok) for rt,ok in
                                  [("claude",True),("codex",True),("zen",False)]])
        self.roster()
        self.start()

    def roster(self):
        (self.directory / "roster").write_text(json.dumps(self.doc))

    def start(self):
        self.proc = subprocess.Popen([sys.executable, str(HERE / "host.py"), "--state-dir", str(self.directory),
                                      "--dock", str(self.dock), "--vault", str(self.directory),
                                      "--shell", "/bin/sh"])
        proc = self.proc
        self.addCleanup(lambda: (proc.terminate(), proc.wait(timeout=5)) if proc.poll() is None else None)
        for _ in range(150):
            try:
                self.c = Viewer(self)
                return
            except (FileNotFoundError, ConnectionRefusedError):
                time.sleep(.02)
        self.fail("Host did not start")

    def launch(self, name):
        cat = self.c.call("catalog")
        return {k: cat[k] for k in ("host_id", "vault_id", "revision")} | dict(agent=name, request_id=name)

    def attach(self, c, m):
        return c.call("attach", session_id=m["id"], generation=m["generation"], label="tester")

    def test_dock_argv_and_revisions(self):
        for name, rt, model in [("pilot","codex","gpt"), ("forge","claude","sonnet")]:
            req = self.launch(name)
            m = self.c.call("new", **req)["session"]
            self.assertEqual((m["runtime"], m["model"]), (rt, model))
            output = base64.b64decode(self.attach(self.c, m)["data"])
            for _ in range(100):
                output += base64.b64decode(self.c.call("read")["data"])
                if b"true]" in output:
                    break
                time.sleep(.02)
            argv = ["run", name, "--runtime", rt, "--vault", str(self.directory)]
            if rt == "codex":
                argv += ["--model", model]
            self.assertIn(json.dumps([argv, str(self.directory), True]).encode(), output)
            token = self.c.call("take_control")["lease"]
            self.c.call("input", lease=token, data="DQ==")
        self.assertEqual(self.c.ask("new", **self.launch("off"))["error"], "agent_unavailable")
        old = self.launch("forge") | {"request_id": "another"}
        self.doc["agents"][0]["name"] = "new-forge"
        self.roster()
        self.assertEqual(self.c.ask("new", **old)["error"], "catalog_changed")
        self.assertEqual(self.c.ask("new", **self.launch("forge") | {"request_id":"missing"})["error"],
                         "unknown_agent")
        self.assertEqual(self.c.call("new", **self.launch("new-forge"))["session"]["agent"], "new-forge")

    def test_shim_job_control_detach_and_reattach(self):
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        winsize(slave, 24, 80)
        def settings():
            attrs = termios.tcgetattr(slave)
            # Darwin sets the transient PENDIN retype flag on a raw->canonical transition.
            attrs[3] &= ~getattr(termios, "PENDIN", 0)
            return attrs
        old_settings = settings()

        def run(*args):
            proc = subprocess.Popen([sys.executable, str(HERE / "agentvault-term"),
                                     "--state-dir", str(self.directory), *args],
                                    stdin=slave, stdout=slave, stderr=slave)
            self.addCleanup(lambda: (proc.kill(), proc.wait()) if proc.poll() is None else None)
            return proc

        def observe(marker):
            output = bytearray()
            until = time.monotonic() + 5
            while time.monotonic() < until:
                if select.select([master], [], [], .1)[0]:
                    output.extend(os.read(master, 32768))
                    if marker in output:
                        return bytes(output)
            self.fail(f"Shim omitted {marker!r}, tail {output[-120:]!r}")

        shim = run("new")
        observe(b"\x1b[?1049h")
        os.write(master, b"printf '%s%s\\n' shell ready; sleep 30\r")
        observe(b"shellready")
        os.write(master, b"\x03")
        os.write(master, b"printf '%s%s\\n' still alive\r")
        observe(b"stillalive")
        os.write(master, b"\x1d")
        self.assertEqual(shim.wait(3), 0)
        self.assertEqual(settings(), old_settings)
        m, = self.c.call("list")["sessions"]
        self.assertEqual(m["status"], "running")
        shim = run("attach", "--control", m["id"])
        observe(b"stillalive")
        os.write(master, b"exit 7\r")
        self.assertEqual(shim.wait(4), 7)
        self.assertEqual(settings(), old_settings)

    def test_slow_viewer_checkpoint_and_memory_only_output(self):
        m = self.c.call("new", request_id="flood")["session"]
        self.attach(self.c, m)
        token = self.c.call("take_control")["lease"]
        cmd = b"yes abcdef | head -c 140000; printf 'memory%s\\n' only; exit\r"
        self.c.call("input", lease=token, data=base64.b64encode(cmd).decode())
        for _ in range(400):
            session, = self.c.call("list")["sessions"]
            if session["status"] == "exited":
                break
            time.sleep(.02)
        self.assertEqual(session["status"], "exited")
        frame = self.c.call("read")
        self.assertTrue(frame["reset"])
        self.assertIn(b"memoryonly", base64.b64decode(frame["data"]))
        self.assertNotIn(b"memoryonly", (self.directory / "host.sqlite3").read_bytes())

    def test_shutdown_with_connected_viewer(self):
        m = self.c.call("new", request_id="shutdown")["session"]
        self.attach(self.c, m)
        self.proc.terminate()
        self.assertEqual(self.proc.wait(timeout=3), 0)
        self.assertEqual(self.c.stream.readline(), b"")

    def test_duplicate_and_restart(self):
        req = self.launch("pilot")
        other = Viewer(self)
        with ThreadPoolExecutor(2) as executor:
            results = list(executor.map(lambda c:c.call("new", **req)["session"], [self.c, other]))
        self.assertEqual(results[0]["id"], results[1]["id"])
        m = results[0]
        self.proc.kill()
        self.proc.wait(3)
        self.start()
        prior = self.c.call("new", **req)["session"]
        self.assertEqual((prior["id"], prior["status"]), (m["id"], "interrupted"))
        self.assertEqual(self.c.ask("attach", session_id=m["id"], generation=m["generation"], label="x")["error"],
                         "stale_generation")
        self.assertEqual(self.c.ask("new", **req | {"rows": 20})["error"], "request_conflict")

    def test_lease_resize_disconnect_and_exit(self):
        m = self.c.call("new", request_id="sh")["session"]
        other = Viewer(self)
        self.attach(self.c, m)
        self.attach(other, m)
        a = self.c.call("take_control")["lease"]
        b = other.call("take_control")["lease"]
        self.assertFalse(self.c.call("read")["controls"])
        self.assertEqual(self.c.ask("input", lease=a, data="eA==")["error"], "stale_lease")
        other.call("resize", lease=b, rows=25, cols=81)
        self.assertTrue(self.c.call("read")["reset"])
        other.close()
        for _ in range(40):
            if self.c.call("read")["session"]["controller"] is None:
                break
            time.sleep(.01)
        else:
            self.fail("Disconnected controller kept lease")
        lease = self.c.call("take_control")["lease"]
        self.c.call("input", lease=lease, data=base64.b64encode(b"exit 37\r").decode())
        for _ in range(100):
            if self.c.call("read")["session"]["exit_code"] == 37:
                return
            time.sleep(.02)
        self.fail("Child was not reaped")

if __name__ == "__main__":
    unittest.main()
