#!/usr/bin/env python3
"""Exercise the packaged Hub without a Mac user session or real provider keys."""
import asyncio
import contextlib
import json
import os
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from fastmcp import Client
from fastmcp.client.transports import StreamableHttpTransport

URL = "http://127.0.0.1:8794/mcp"


@contextlib.contextmanager
def running(hub, state, log):
    with log.open("w", encoding="utf-8") as output:
        process = subprocess.Popen(
            [sys.executable, str(hub / "mac-trial.py"), str(state)],
            stdout=output, stderr=subprocess.STDOUT,
            env={**os.environ, "HTTP_PROXY": "http://127.0.0.1:1",
                 "ALL_PROXY": "http://127.0.0.1:1", "NO_PROXY": "", "no_proxy": ""},
        )
    try:
        for _ in range(180):
            lines = log.read_text(encoding="utf-8")
            if "Test Hub ready" in lines:
                break
            assert process.poll() is None, lines
            time.sleep(0.1)
        else:
            raise AssertionError(f"test Hub did not start: {log.read_text(encoding='utf-8')}")
        yield
    finally:
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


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
    hub = Path(sys.argv[1]).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="pack-trial-fixture-") as directory:
        root = Path(directory)
        state = root / "trial with spaces"
        config = state / "config.json"
        log = root / "hub.log"
        unrelated = root / "existing"
        unrelated.mkdir(mode=0o700)
        (unrelated / "keep.txt").write_text("data", encoding="utf-8")
        denied = subprocess.run([sys.executable, str(hub / "mac-trial.py"), str(unrelated)],
                                capture_output=True, text=True, timeout=12)
        assert denied.returncode != 0 and sorted(p.name for p in unrelated.iterdir()) == ["keep.txt"]
        with running(hub, state, log):
            assert stat.S_IMODE(config.stat().st_mode) == 0o600
            assert stat.S_IMODE(state.stat().st_mode) == 0o700
            original = config.read_bytes()
            before = asyncio.run(snapshot(config))
            blocked = root / "port collision"
            collision = subprocess.run([sys.executable, str(hub / "mac-trial.py"), str(blocked)],
                                       capture_output=True, text=True, timeout=12)
            assert collision.returncode != 0 and "8794" in collision.stderr and not blocked.exists()
        with running(hub, state, log):
            assert config.read_bytes() == original
            assert asyncio.run(snapshot(config)) == before
        (state / ".pack-trial-revision").write_text("0" * 40 + "\n", encoding="utf-8")
        rejected = subprocess.run([sys.executable, str(hub / "mac-trial.py"), str(state)],
                                  capture_output=True, text=True, timeout=12)
        assert rejected.returncode != 0 and "another candidate" in rejected.stderr
        assert config.read_bytes() == original
    print("PASS packaged trial Hub: private bootstrap, port and revision gates, stable restart without a proxy")


if __name__ == "__main__":
    main()
