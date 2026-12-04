"""Exercise two local viewers of a fresh shell on a running terminal host."""
import argparse
import base64
import json
import socket
import time
import uuid
from contextlib import ExitStack
from pathlib import Path


class Viewer:
    def __init__(self, stack, address):
        connection = stack.enter_context(socket.socket(socket.AF_UNIX))
        connection.settimeout(5)
        connection.connect(str(address))
        self.stream = stack.enter_context(connection.makefile("rwb", buffering=0))

    def request(self, op, **payload):
        self.stream.write(json.dumps(dict(op=op, **payload)).encode() + b"\n")
        return json.loads(self.stream.readline())

    def call(self, op, **payload):
        reply = self.request(op, **payload)
        if not reply.get("ok"):
            raise RuntimeError(f"{op} failed: {reply.get('error')}")
        return reply

    def send(self, lease, command):
        self.call("input", lease=lease, data=base64.b64encode(command).decode())

    def observe(self, marker):
        deadline = time.monotonic() + 8
        observed = bytearray()
        while time.monotonic() < deadline:
            update = self.call("read")
            observed.extend(base64.b64decode(update["data"]))
            if marker in observed:
                return
            time.sleep(0.05)
        raise RuntimeError("terminal never displayed the command result")


def smoke(address):
    with ExitStack() as stack:
        first = Viewer(stack, address)
        second = Viewer(stack, address)
        creation = dict(request_id=uuid.uuid4().hex, rows=24, cols=80)
        session = first.call("new", **creation)["session"]
        assert second.call("new", **creation)["session"]["id"] == session["id"]
        key = dict(session_id=session["id"], generation=session["generation"])
        first.call("attach", **key, label="first")
        second.call("attach", **key, label="second")
        previous = first.call("take_control")["lease"]
        current = second.call("take_control")["lease"]
        try:
            assert not first.request("input", lease=previous, data="eA==")["ok"]
            marker = uuid.uuid4().hex[:10].encode()
            # Shell echo contains two separate arguments. Only execution prints the marker.
            second.send(current, b"printf '%s%s\\n' " + marker[:5] + b" " + marker[5:] + b"\r")
            first.observe(marker)
            first.call("detach")
            restored = first.call("attach", **key, label="returning")
            assert marker in base64.b64decode(restored["data"]), "reattach lost screen state"
        finally:
            second.send(current, b"exit\r")
    print("PASS: one PTY, idempotent create, writer transfer, mirrored output and reattach")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("socket", type=Path)
    smoke(parser.parse_args().socket)
