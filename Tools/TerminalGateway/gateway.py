"""Paired terminal gateway. Run this module with --help for host commands."""
import argparse
import asyncio
import base64
from collections import Counter
from contextlib import suppress
from datetime import datetime, timedelta, timezone
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import ssl
import stat
import subprocess
import sys
import time

from cryptography import x509
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ed25519, ec
from cryptography.x509.oid import NameOID

ROOT = Path.home() / "Library/Application Support/AgentVault/TerminalGateway"
HOST_SOCKET = ROOT.parent / "TerminalHost/host.sock"
LIMIT = 4 * 1024 * 1024
PORT = 54739
SCOPES = {"view", "control", "launch"}
FIELDS = {
    "view": {"hello": {"version"}, "list": set(), "catalog": set(),
             "attach": {"session_id", "generation", "label"}, "read": set(), "detach": set()},
    "control": {"take_control": set(), "release": {"lease"}, "input": {"lease", "data"},
                "resize": {"lease", "rows", "cols"}},
    "launch": {"new": {"request_id", "host_id", "vault_id", "agent", "revision", "rows", "cols"}},
}


class Denied(ValueError):
    pass


def require(condition, message="denied"):
    if not condition:
        raise Denied(message)


def decode(raw):
    def unique(pairs):
        obj = dict(pairs)
        require(len(obj) == len(pairs))
        return obj
    obj = json.loads(raw, object_pairs_hook=unique)
    require(isinstance(obj, dict))
    return obj


async def read(reader, limit=LIMIT):
    raw = await reader.readline()
    require(raw.endswith(b"\n") and len(raw) <= limit, "invalid_frame")
    return decode(raw)


async def send(writer, obj):
    raw = json.dumps(obj, separators=(",", ":"), allow_nan=False).encode() + b"\n"
    require(len(raw) <= LIMIT, "frame_too_large")
    writer.write(raw)
    await asyncio.wait_for(writer.drain(), 15)


def forward(request, grant):
    op = request.get("op")
    for scope, operations in FIELDS.items():
        if op in operations and scope in grant["grants"]:
            require(request.keys() <= operations[op] | {"op"}, "unsupported_fields")
            if op == "new":
                for field in ("request_id", "host_id", "vault_id", "agent", "revision"):
                    require(isinstance(request.get(field), str) and request[field].strip(), "invalid_launch")
            if op == "attach":
                request = dict(request, label=grant["name"])
            return request
    raise Denied("grant_required")


def atomic(path, data):
    temp = path.with_suffix(".tmp-" + secrets.token_hex(8))
    with temp.open("xb") as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temp, path)


def identity(root):
    path = root / "identity.pem"
    if not path.exists():
        key = ec.generate_private_key(ec.SECP256R1())
        name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "AgentVault Terminal Gateway")])
        now = datetime.now(timezone.utc)
        cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
                .public_key(key.public_key()).serial_number(x509.random_serial_number())
                .not_valid_before(now - timedelta(minutes=1)).not_valid_after(now + timedelta(days=3650))
                .sign(key, hashes.SHA256()))
        atomic(path, cert.public_bytes(serialization.Encoding.PEM) +
               key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                 serialization.NoEncryption()))
    return path, x509.load_pem_x509_certificate(path.read_bytes()).fingerprint(hashes.SHA256()).hex()


def tail_address(address):
    ip = ipaddress.ip_address(address)
    require(any(ip in ipaddress.ip_network(net) for net in ("100.64.0.0/10", "fd7a:115c:a1e0::/48")),
            "select_a_local_tailnet_address")
    return str(ip)


def tailnet_listener(address, port):
    # An address in CGNAT space alone does not identify the owner's Tailscale tunnel.
    cli = shutil.which("tailscale") or "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    ips = subprocess.check_output([cli, "ip"], text=True, timeout=5).splitlines()
    require(address in ips, "address_not_assigned_by_tailscale")
    interface = None
    for line in subprocess.check_output(["/sbin/ifconfig"], text=True, timeout=5).splitlines():
        if line and not line[0].isspace():
            interface = line.split(":", 1)[0]
        fields = line.split()
        if len(fields) > 1 and fields[0] in {"inet", "inet6"} and fields[1].split("%")[0] == address:
            break
    else:
        raise Denied("tailnet_interface_offline")
    index = socket.if_nametoindex(interface)
    ipv6 = ":" in address
    listener = socket.socket(socket.AF_INET6 if ipv6 else socket.AF_INET, socket.SOCK_STREAM)
    try:
        # Darwin IP_BOUND_IF / IPV6_BOUND_IF are missing from Python's socket constants.
        listener.setsockopt(socket.IPPROTO_IPV6 if ipv6 else socket.IPPROTO_IP, 125 if ipv6 else 25, index)
        listener.bind((address, port))
        listener.listen(64)
        listener.setblocking(False)
        return listener
    except BaseException:
        listener.close()
        raise


class Gateway:
    def __init__(self, root, host_socket):
        self.root = root
        self.host_socket = host_socket
        self.store = root / "devices.json"
        self.grants = json.loads(self.store.read_bytes()) if self.store.exists() else {}
        self.challenge = None
        self.pending = {}
        self.active = {}
        self.attempts = Counter()
        self.connections = set()
        self.window = time.monotonic()

    def save(self):
        atomic(self.store, json.dumps(self.grants).encode())

    def admin(self, obj):
        op = obj.get("op")
        if op == "offer":
            code = secrets.token_urlsafe(12)
            self.challenge = (code, time.monotonic() + 120)
            return {"challenge": code, "fingerprint": self.fingerprint}
        if op == "list":
            return {"devices": self.grants, "pending": {k: p for k, (p, _) in self.pending.items()}}
        key = obj.get("device")
        if op == "approve":
            require(key in self.pending, "no_pending_request")
            device, event = self.pending[key]
            self.grants = dict(self.grants, **{key: device})
            try:
                self.save()
            except OSError:
                del self.grants[key]
                raise
            event.set()
        elif op == "revoke":
            require(key in self.grants, "unknown_device")
            del self.grants[key]
            for task in self.active.get(key, set()).copy():
                task.cancel()
            self.save()
        else:
            raise Denied("unknown_operation")
        return {}

    async def authenticate(self, reader, writer):
        nonce = secrets.token_bytes(32)
        await send(writer, {"version": 1, "nonce": base64.b64encode(nonce).decode()})
        obj = await asyncio.wait_for(read(reader, 4096), 12)
        pub = base64.b64decode(obj["key"], validate=True)
        sig = base64.b64decode(obj["signature"], validate=True)
        ed25519.Ed25519PublicKey.from_public_bytes(pub).verify(sig, b"AgentVaultTerminal/1\0" + nonce)
        key = hashlib.sha256(pub).hexdigest()
        if obj.get("op") == "pair":
            require(key not in self.grants and key not in self.pending)
            now = time.monotonic()
            if now - self.window > 60:
                self.window = now
                self.attempts.clear()
            self.attempts["pair"] += 1
            require(self.attempts["pair"] <= 12, "rate_limited")
            require(self.challenge and now < self.challenge[1] and
                    secrets.compare_digest(obj["challenge"], self.challenge[0]), "invalid_challenge")
            scopes = obj["grants"]
            require(isinstance(scopes, list) and scopes and set(scopes) <= SCOPES)
            name = obj["deviceName"]
            require(isinstance(name, str) and 0 < len(name) <= 80 and name.isprintable())
            require(len(self.pending) < 8, "busy")
            self.challenge = None
            event = asyncio.Event()
            self.pending[key] = ({"name": name, "grants": sorted(set(scopes))}, event)
            approved = asyncio.create_task(event.wait())
            disconnected = asyncio.create_task(reader.read(1))
            try:
                done, _ = await asyncio.wait({approved, disconnected}, timeout=120,
                                             return_when=asyncio.FIRST_COMPLETED)
                require(approved in done and disconnected not in done, "pairing_ended")
            finally:
                for waiter in (approved, disconnected):
                    waiter.cancel()
                del self.pending[key]
        else:
            require(obj.get("op") == "connect")
        require(key in self.grants)
        return key, obj["op"]

    async def client(self, reader, writer):
        local = key = None
        task = asyncio.current_task()
        self.connections.add(task)
        try:
            require(len(self.connections) <= 64, "busy")
            key, op = await self.authenticate(reader, writer)
            self.active.setdefault(key, set()).add(task)
            if op == "connect":
                host = self.host_socket
                directory = host.parent.lstat()
                require(stat.S_ISDIR(directory.st_mode) and directory.st_uid == os.getuid()
                        and directory.st_mode & 0o077 == 0, "unsafe_host_directory")
                info = host.lstat()
                require(info.st_uid == os.getuid() and stat.S_ISSOCK(info.st_mode), "unsafe_host_socket")
                upstream, local = await asyncio.open_unix_connection(host, limit=LIMIT)
            await send(writer, {"ok": True, "version": 1, "maxFrame": LIMIT, "grants": self.grants[key]["grants"]})
            if op == "connect":
                while True:
                    req = await asyncio.wait_for(read(reader), 120)
                    try:
                        req = forward(req, self.grants[key])
                    except Denied as err:
                        await send(writer, {"ok": False, "error": str(err), "message": str(err)})
                        continue
                    await send(local, req)
                    reply = await asyncio.wait_for(upstream.readline(), 30)
                    require(reply.endswith(b"\n") and len(reply) <= LIMIT)
                    writer.write(reply)
                    await asyncio.wait_for(writer.drain(), 15)
        except (ValueError, KeyError, TypeError, OSError, TimeoutError, InvalidSignature, RecursionError):
            with suppress(Exception):
                await send(writer, {"ok": False, "error": "connection_denied"})
        finally:
            if key in self.active:
                self.active[key].discard(task)
                if not self.active[key]:
                    del self.active[key]
            if local:
                local.close()
            writer.close()
            self.connections.discard(task)

    async def owner(self, reader, writer):
        try:
            result = self.admin(await asyncio.wait_for(read(reader, 4096), 5))
            await send(writer, dict(result, ok=True))
        except (OSError, ValueError, KeyError, TimeoutError) as err:
            await send(writer, {"ok": False, "error": str(err)})
        finally:
            writer.close()


async def main(args):
    root = args.state.expanduser()
    admin_path = root / "owner.sock"
    if args.command != "serve":
        reader, writer = await asyncio.open_unix_connection(admin_path)
        await send(writer, {"op": args.command, "device": args.device})
        result = await read(reader)
        writer.close()
        print(json.dumps(result, indent=2, ensure_ascii=True))
        return 0 if result["ok"] else 1
    import fcntl
    os.umask(0o077)
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = root.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_mode & 0o077 == 0 and info.st_uid == os.getuid(),
            "unsafe_state_directory")
    bind = tail_address(args.bind)
    lock = (root / "serve.lock").open("a")
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    service = Gateway(root, args.socket)
    pem, service.fingerprint = identity(root)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.minimum_version = ssl.TLSVersion.TLSv1_3
    tls.load_cert_chain(pem)
    admin_path.unlink(missing_ok=True)
    owner = await asyncio.start_unix_server(service.owner, path=admin_path, limit=4096)
    try:
        listener = tailnet_listener(bind, args.port)
        network = await asyncio.start_server(service.client, sock=listener, ssl=tls,
                                             ssl_handshake_timeout=5, limit=LIMIT)
        async with owner, network:
            # Stop serving if this exact local address disappears. Restart explicitly to select another.
            try:
                while True:
                    await asyncio.sleep(2)
                    with socket.socket(network.sockets[0].family) as probe:
                        probe.bind((bind, 0))
            finally:
                for task in service.connections.copy():
                    task.cancel()
    finally:
        owner.close()
        admin_path.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state", type=Path, default=ROOT)
    commands = parser.add_subparsers(dest="command", required=True)
    serve = commands.add_parser("serve")
    serve.add_argument("--bind", required=True)
    serve.add_argument("--port", default=PORT, type=int)
    serve.add_argument("--socket", type=Path, default=HOST_SOCKET)
    parser.set_defaults(device=None)
    for verb in ("offer", "list", "approve", "revoke"):
        sub = commands.add_parser(verb)
        if verb in {"approve", "revoke"}:
            sub.add_argument("device")
    try:
        sys.exit(asyncio.run(main(parser.parse_args())))
    except (ValueError, OSError) as exc:
        sys.exit(str(exc))
