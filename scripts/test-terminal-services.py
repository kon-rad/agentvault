"""Run each terminal service test module with its local imports available."""
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import time

tools = Path(__file__).resolve().parents[1] / "Tools"
for service in ("TerminalHost", "TerminalGateway"):
    directory = tools / service
    tests = sorted(directory.rglob("test_*.py"))
    if not tests:
        sys.exit(f"No terminal service tests found in {directory}")
    for test in tests:
        subprocess.run(
            [sys.executable, "-m", "unittest", "discover", "-s", str(test.parent),
             "-p", test.name, "-v"],
            cwd=directory,
            check=True,
        )

with tempfile.TemporaryDirectory(prefix="av-term-", dir="/tmp") as scratch:
    directory = Path(scratch)
    address = directory / "host.sock"
    native = directory / "native-smoke"
    scripts = tools.parent / "scripts"
    subprocess.run([
        "xcrun", "swiftc", "-swift-version", "6",
        "-target", f"{platform.machine()}-apple-macos15.0",
        str(tools.parent / "Sources/AgentVaultCore/Terminal/LiveTerminalConnection.swift"),
        str(scripts / "TerminalClientSmoke.swift"), "-o", str(native)
    ], check=True)
    with subprocess.Popen([
        sys.executable, str(tools / "TerminalHost/host.py"),
        "--state-dir", scratch, "--shell", "/bin/sh"
    ]) as host:
        try:
            for _ in range(100):
                if address.exists() or host.poll() is not None:
                    break
                time.sleep(0.05)
            subprocess.run([native, address], check=True, timeout=15)
            subprocess.run([sys.executable, scripts / "smoke-terminal-host.py", address],
                           check=True, timeout=20)
        finally:
            host.terminate()
