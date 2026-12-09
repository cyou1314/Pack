#!/usr/bin/env python3
"""Exercise the packaged Hub without a Mac user session or real provider keys."""
import asyncio
import json
import os
import re
import runpy
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

from fastmcp import Client
from fastmcp.client.transports import StreamableHttpTransport

URL = "http://127.0.0.1:8794/mcp"


async def snapshot(path):
    config = json.loads(path.read_text(encoding="utf-8"))
    assert config["hubUrl"] == URL
    results = []
    for key, tool, args in (
        ("token", "room_list", {}),
        ("ownerToken", "collaboration_executor_status", {}),
        ("ownerToken", "room_read_new", {"room": "pack-main"}),
    ):
        transport = StreamableHttpTransport(URL, headers={"Authorization": f"Bearer {config[key]}"})
        async with Client(transport) as client:
            result = await client.call_tool(tool, args)
            payload = result.structured_content
            results.append(payload if payload is not None else json.loads(result.content[0].text))
    rooms, owner, history = results
    assert any(room["name"] == "pack-main" for room in rooms["rooms"])
    assert owner["available"] is True and owner["owner_id"] > 0
    messages = [(row["id"], row["author"], row["body"]) for row in history["messages"] if row["author"] == "owner"]
    assert len(messages) == 1 and messages[0][2].startswith("首次协作试用")
    return owner["owner_id"], messages[0][0]


def main():
    kit = Path(sys.argv[1]).resolve(strict=True)
    hub = kit / "Hub"
    launcher = runpy.run_path(str(kit / "trial-launch.py"))
    run_hub = launcher["running_hub"]
    with tempfile.TemporaryDirectory(prefix="pack-trial-fixture-") as directory:
        root = Path(directory)
        tampered = root / "tampered"
        shutil.copytree(kit, tampered)
        (tampered / "Hub/SOURCE-REVISION").write_text("wrong", encoding="utf-8")
        check = subprocess.run([sys.executable, tampered / "trial-launch.py", "--check"],
                               capture_output=True, text=True, timeout=15)
        assert check.returncode != 0 and "Hub/SOURCE-REVISION" in check.stderr, check.stderr
        assert not (tampered / "Pack-Trial").exists()
        assert not (tampered / ".trial-runtime").exists()

        assert not (kit / "Pack-Trial").exists() and not (kit / ".trial-runtime").exists()
        runtime = root / "private-runtime"
        runtime.mkdir(mode=0o700)
        unpacked = root / "verify app"
        unpacked.mkdir()
        verified = launcher["unpack_verified"](kit, unpacked)
        with launcher["lock_runtime"](runtime):
            cached = launcher["runtime_app"](verified, runtime)
            assert launcher["runtime_app"](verified, runtime) == cached
            try:
                with launcher["lock_runtime"](runtime):
                    raise AssertionError("a second launcher acquired the same workspace lock")
            except RuntimeError as error:
                assert "已经在运行" in str(error)
        trial_python = launcher["hub_python"](runtime, hub / "requirements-trial.lock")
        stamp = runtime / "python-requirements-sha256"
        stamp_time = stamp.stat().st_mtime_ns
        assert launcher["hub_python"](runtime, hub / "requirements-trial.lock") == trial_python
        assert stamp.stat().st_mtime_ns == stamp_time

        state = root / "trial with spaces"
        config = state / "config.json"
        log = root / "hub.log"
        unrelated = root / "existing"
        unrelated.mkdir(mode=0o700)
        (unrelated / "keep.txt").write_text("data", encoding="utf-8")
        denied = subprocess.run([sys.executable, str(hub / "mac-trial.py"), str(unrelated)],
                                capture_output=True, text=True, timeout=12)
        assert denied.returncode != 0 and sorted(p.name for p in unrelated.iterdir()) == ["keep.txt"]
        proxy_env = {**os.environ, "HTTP_PROXY": "http://127.0.0.1:1",
                     "ALL_PROXY": "http://127.0.0.1:1", "NO_PROXY": "", "no_proxy": ""}
        with run_hub(trial_python, hub, state, log, proxy_env):
            assert stat.S_IMODE(config.stat().st_mode) == 0o600
            assert stat.S_IMODE(state.stat().st_mode) == 0o700
            original = config.read_bytes()
            ident = (state / ".pack-trial-id").read_text(encoding="utf-8")
            assert re.fullmatch(r"[a-f0-9]{32}\n", ident)
            before = asyncio.run(snapshot(config))
            blocked = root / "port collision"
            collision = subprocess.run([sys.executable, str(hub / "mac-trial.py"), str(blocked)],
                                       capture_output=True, text=True, timeout=12)
            assert collision.returncode != 0 and "8794" in collision.stderr and not blocked.exists()
        with run_hub(trial_python, hub, state, log):
            assert config.read_bytes() == original
            assert (state / ".pack-trial-id").read_text(encoding="utf-8") == ident
            assert asyncio.run(snapshot(config)) == before
        (state / ".pack-trial-revision").write_text("0" * 40 + "\n", encoding="utf-8")
        rejected = subprocess.run([sys.executable, str(hub / "mac-trial.py"), str(state)],
                                  capture_output=True, text=True, timeout=12)
        assert rejected.returncode != 0 and "another candidate" in rejected.stderr
        assert config.read_bytes() == original
    print("PASS archive tamper rejection, verified App cache, launch lock, fixed dependencies and isolated restart")


if __name__ == "__main__":
    main()
