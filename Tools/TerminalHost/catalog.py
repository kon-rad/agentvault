import asyncio
import hashlib
import json
import os
import shutil
from pathlib import Path


class Fault(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


class Dock:
    def __init__(self, vault, executable, env):
        self.vault = Path(vault).expanduser().resolve() if vault else None
        self.env = env
        bundled = self.vault / ".secondbrain/addons/agent-dock/bin/agent-dock" if self.vault else None
        self.exe = executable or (str(bundled) if bundled and bundled.is_file()
                                  else shutil.which("agent-dock", path=env["PATH"]))
        self.vault_id = digest(str(self.vault)) if self.vault else ""

    async def catalog(self):
        if not self.vault or not self.vault.is_dir():
            raise Fault("vault_unconfigured", "Configure an existing vault directory.")
        if not self.exe or not os.access(self.exe, os.X_OK):
            raise Fault("dock_unavailable", "Agent Dock executable is unavailable.")
        process = await asyncio.create_subprocess_exec(
            self.exe, "roster", "--vault", str(self.vault), "--json", env=self.env,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        try:
            stdout, stderr = await asyncio.wait_for(process.communicate(), 15)
        except asyncio.TimeoutError:
            process.kill()
            await process.wait()
            raise Fault("catalog_timeout", "Agent Dock roster timed out.")
        if process.returncode:
            missing = b"no roster at" in stderr
            raise Fault("roster_missing" if missing else "roster_invalid",
                        "Compile the missing roster with secondbrain org compile." if missing
                        else "Agent Dock could not read the compiled roster.")
        try:
            doc = json.loads(stdout)
            runtimes = {r["id"]: r for r in doc["runtimes"]}
            rows = []
            for a in doc["agents"]:
                rt = a["runtime"]
                harness = runtimes.get(rt, {})
                reason = None
                if not harness.get("installed"):
                    reason = "Harness executable is unavailable."
                if rt not in {"claude", "codex", "zen", "agy", "hermes"}:
                    reason = "Unsupported runtime."
                if rt in {"agy", "claude", "codex"} and harness.get("provider"):
                    reason = "This Dock adapter cannot override the provider."
                rows.append(dict(name=a["name"], role=a.get("role", ""), runtime=rt,
                                 runtime_label=harness.get("label", rt),
                                 model=a.get("model") or harness.get("model") or "",
                                 available=reason is None, unavailable_reason=reason))
            rows.sort(key=lambda r: r["name"])
            choices = {rt: (r.get("provider"), r.get("model")) for rt, r in runtimes.items()}
            return rows, digest([rows, choices])
        except (ValueError, TypeError, KeyError, AttributeError):
            raise Fault("roster_invalid", "Invalid Agent Dock roster response.")

    def argv(self, row):
        args = [self.exe, "run", row["name"], "--runtime", row["runtime"], "--vault", str(self.vault)]
        if row["runtime"] == "codex" and row["model"]:
            args.extend(["--model", row["model"]])
        return args
