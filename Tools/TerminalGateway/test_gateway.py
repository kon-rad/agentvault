import asyncio
import base64
from contextlib import suppress
import hashlib
import platform
from pathlib import Path
import shutil
import ssl
import sys
import tempfile
import unittest

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

import gateway as gw


class PolicyTests(unittest.TestCase):
    def test_scope_matrix(self):
        for scope, operations in gw.FIELDS.items():
            for op in operations:
                for other in gw.SCOPES - {scope}:
                    with self.subTest(op=op, grant=other), self.assertRaises(gw.Denied):
                        gw.forward({"op": op}, {"grants": [other]})

    def test_launch_restrictions(self):
        req = dict(op="new", agent="forge", revision="r", host_id="h", vault_id="v", request_id="i")
        scope = {"grants": ["launch"]}
        self.assertEqual(gw.forward(req, scope), req)
        for field in ("cwd", "argv", "env"):
            with self.assertRaises(gw.Denied):
                gw.forward(dict(req, **{field: "/tmp"}), scope)
        for field in ("agent", "host_id", "vault_id", "revision", "request_id"):
            with self.assertRaises(gw.Denied):
                gw.forward({k: v for k, v in req.items() if k != field}, scope)

    def test_tailnet_bind_and_duplicate_fields(self):
        for addr in ("0.0.0.0", "::", "127.0.0.1", "192.168.0.1", "example.com"):
            with self.assertRaises(ValueError):
                gw.tail_address(addr)
        self.assertEqual(gw.tail_address("100.64.0.2"), "100.64.0.2")
        with self.assertRaises(gw.Denied):
            gw.decode(b'{"op":"list","op":"new"}')


class GatewayTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.sock = self.root / "host.sock"
        self.seen = []
        self.closed = asyncio.Event()

        async def stub(reader, writer):
            try:
                while raw := await reader.readline():
                    self.seen.append(gw.decode(raw))
                    await gw.send(writer, {"ok": True})
            finally:
                writer.close()
                self.closed.set()

        self.host = await asyncio.start_unix_server(stub, self.sock)
        self.service = gw.Gateway(self.root, self.sock)
        pem, self.service.fingerprint = gw.identity(self.root)
        self.assertEqual(self.service.fingerprint, gw.identity(self.root)[1])
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.minimum_version = ssl.TLSVersion.TLSv1_3
        tls.load_cert_chain(pem)
        self.server = await asyncio.start_server(self.service.client, "127.0.0.1", 0, ssl=tls)
        self.signer = Ed25519PrivateKey.generate()
        self.device = hashlib.sha256(self.signer.public_key().public_bytes_raw()).hexdigest()
        self.writers = []

    async def asyncTearDown(self):
        for writer in self.writers:
            writer.close()
            with suppress(Exception):
                await writer.wait_closed()
        for server in (self.server, self.host):
            server.close()
            await server.wait_closed()

    async def connect(self, op="connect", *, challenge=None, proof=None):
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        tls.check_hostname = False
        tls.verify_mode = ssl.CERT_NONE
        reader, writer = await asyncio.open_connection(
            "127.0.0.1", self.server.sockets[0].getsockname()[1], ssl=tls)
        self.writers.append(writer)
        peer = writer.get_extra_info("ssl_object").getpeercert(binary_form=True)
        self.assertEqual(hashlib.sha256(peer).hexdigest(), self.service.fingerprint)
        nonce = base64.b64decode((await gw.read(reader))["nonce"])
        signature = self.signer.sign(b"AgentVaultTerminal/1\0" + nonce)
        await gw.send(writer, dict(op=op, key=base64.b64encode(self.signer.public_key().public_bytes_raw()).decode(),
                                   signature=base64.b64encode(proof or signature).decode(), grants=["view"],
                                   deviceName="Headset", challenge=challenge))
        return reader, writer, signature

    async def test_pair_bridge_and_revoke(self):
        offer = self.service.admin({"op": "offer"})
        reader, _, _ = await self.connect("pair", challenge=offer["challenge"])
        async with asyncio.timeout(2):
            while self.device not in self.service.admin({"op": "list"})["pending"]:
                await asyncio.sleep(.005)
        self.assertFalse(self.service.grants)
        duplicate, _, _ = await self.connect("pair", challenge=offer["challenge"])
        self.assertFalse((await gw.read(duplicate))["ok"])
        self.service.admin({"op": "approve", "device": self.device})
        self.assertTrue((await gw.read(reader))["ok"])
        reopened = gw.Gateway(self.root, self.sock)
        self.assertEqual(reopened.grants[self.device]["grants"], ["view"])
        stream, writer, signature = await self.connect()
        self.assertTrue((await gw.read(stream))["ok"])
        await gw.send(writer, {"op": "input", "lease": "invalid", "data": ""})
        self.assertEqual((await gw.read(stream))["error"], "grant_required")
        await gw.send(writer, {"op": "attach", "session_id": "s", "generation": "g", "label": "spoof"})
        self.assertTrue((await gw.read(stream))["ok"])
        self.assertEqual([item["label"] for item in self.seen], ["Headset"])
        replay, _, _ = await self.connect(proof=signature)
        self.assertFalse((await gw.read(replay))["ok"])
        self.service.admin({"op": "revoke", "device": self.device})
        await asyncio.wait_for(self.closed.wait(), 2)
        self.assertEqual(await asyncio.wait_for(stream.read(), 2), b"")
        denied, _, _ = await self.connect()
        self.assertFalse((await gw.read(denied))["ok"])

    async def test_real_pty_bridge_and_disconnect_releases_control(self):
        script = Path(__file__).resolve().parents[1] / "TerminalHost/host.py"
        state = self.root / "local"
        process = await asyncio.create_subprocess_exec(sys.executable, script, "--state-dir", state,
                                                       "--shell", "/bin/cat")
        self.service.host_socket = state / "host.sock"
        async def request(reader, writer, op, **fields):
            await gw.send(writer, dict(op=op, **fields))
            reply = await asyncio.wait_for(gw.read(reader), 3)
            self.assertTrue(reply["ok"], reply.get("error"))
            return reply

        local_writer = None
        try:
            async with asyncio.timeout(5):
                while not self.service.host_socket.exists():
                    self.assertIsNone(process.returncode)
                    await asyncio.sleep(.01)
            local, local_writer = await asyncio.open_unix_connection(self.service.host_socket)
            self.writers.append(local_writer)
            session = (await request(local, local_writer, "new", request_id="local-cat",
                                     cwd=str(self.root)))["session"]
            attach = dict(session_id=session["id"], generation=session["generation"], label="viewer")
            await request(local, local_writer, "attach", **attach)
            self.service.grants[self.device] = {"name": "remote", "grants": ["view", "control"]}
            remote, writer, _ = await self.connect()
            self.assertTrue((await gw.read(remote))["ok"])
            await request(remote, writer, "attach", **attach)
            lease = (await request(remote, writer, "take_control"))["lease"]
            await request(remote, writer, "input", lease=lease, data="bWlycm9yZWQK")
            output = bytearray()
            async with asyncio.timeout(5):
                while b"mirrored" not in output:
                    update = await request(local, local_writer, "read")
                    self.assertEqual(update["session"]["controller"], "remote")
                    output.extend(base64.b64decode(update["data"]))
                    await asyncio.sleep(.01)
            self.service.admin({"op": "revoke", "device": self.device})
            async with asyncio.timeout(2):
                while (await request(local, local_writer, "read"))["session"]["controller"] is not None:
                    await asyncio.sleep(.01)
        finally:
            if local_writer is not None:
                local_writer.close()
                await local_writer.wait_closed()
            if process.returncode is None:
                process.terminate()
            try:
                await asyncio.wait_for(process.wait(), 3)
            except TimeoutError:
                process.kill()
                await process.wait()
                raise

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "Apple client SDK required")
    async def test_swift_local_and_pinned_tls(self):
        here = Path(__file__).resolve().parent
        source = here.parents[1] / "Sources/AgentVaultCore/Terminal/LiveTerminalConnection.swift"
        binary = self.root / "probe"
        compile_swift = await asyncio.create_subprocess_exec(
            "swiftc", "-swift-version", "6", "-target", f"{platform.machine()}-apple-macos15", source, here / "TransportProbe.swift", "-o", binary)
        self.assertEqual(await compile_swift.wait(), 0)
        offer = self.service.admin({"op": "offer"})
        loop = asyncio.get_running_loop()
        old_handler = loop.get_exception_handler()
        def expected_pin_failure(loop, context):
            exc = context.get("exception")
            if isinstance(exc, ssl.SSLError) and exc.reason == "TLS_ALERT_CERTIFICATE_UNKNOWN":
                return
            (old_handler or (lambda loop, ctx: loop.default_exception_handler(ctx)))(loop, context)
        loop.set_exception_handler(expected_pin_failure)
        self.addCleanup(loop.set_exception_handler, old_handler)
        probe = await asyncio.create_subprocess_exec(
            binary, str(self.server.sockets[0].getsockname()[1]), offer["fingerprint"],
            offer["challenge"], self.sock, stderr=asyncio.subprocess.PIPE)
        try:
            async with asyncio.timeout(25):
                while not self.service.pending and probe.returncode is None:
                    await asyncio.sleep(.01)
                if self.service.pending:
                    device, = self.service.pending
                    self.service.admin({"op": "approve", "device": device})
                _, err = await probe.communicate()
            self.assertEqual(probe.returncode, 0, err.decode()[-1500:])
            self.assertEqual(self.seen, [{"op": "hello", "version": 1}] * 2)
        finally:
            if probe.returncode is None:
                probe.kill()
                await probe.wait()

    async def test_expired_offer_and_throttle(self):
        self.service.challenge = ("expired", 0)
        for _ in range(13):
            reader, _, _ = await self.connect("pair", challenge="expired")
            self.assertFalse((await gw.read(reader))["ok"])
        offer = self.service.admin({"op": "offer"})
        reader, _, _ = await self.connect("pair", challenge=offer["challenge"])
        self.assertFalse((await gw.read(reader))["ok"])
        self.assertFalse(self.service.pending)
        self.assertEqual(self.service.challenge[0], offer["challenge"])


if __name__ == "__main__":
    unittest.main()
