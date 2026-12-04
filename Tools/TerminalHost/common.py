import base64
from pathlib import Path

DEFAULT_DIR = Path.home() / "Library/Application Support/AgentVault/TerminalHost"
MAX_FRAME = 4 * 1024 * 1024


def encoded(data):
    return base64.b64encode(data).decode("ascii")
