#!/usr/bin/env python3
"""Real temporary Hub + simulated supervised Runtime; no real desktop or accounts."""
import asyncio
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading

import hub
from test_collaboration_tools import call, wait_port

PORT = 8794


def main():
    # Use the actual production loopback endpoint policy; never contact a
    # preexisting listener. This test is intended for an isolated CI runner.
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", PORT))
    with tempfile.TemporaryDirectory(prefix="pack-desktop-wire-") as temp:
        hub.BASE = temp
        hub.DB_PATH = os.path.join(temp, "pack.db")
        hub.ATTACH_DIR = os.path.join(temp, "attachments")
        hub.init()
        dispatcher = Path(temp, ".dispatcher_token").read_text(encoding="utf-8").strip()
        server = hub.build_server()
        thread = threading.Thread(target=server.run, kwargs={
            "transport": "http", "host": "127.0.0.1", "port": PORT, "path": "/mcp"
        }, daemon=True)
        thread.start()
        if not wait_port(PORT):
            raise AssertionError("desktop test Hub did not start")

        async def scenario():
            member = "desktop-wire-fixture"
            agent = await call(PORT, dispatcher, "member_register", {"name": member})
            token = agent["token"]
            task = await call(PORT, dispatcher, "task_create", {
                "room": "pack-main", "title": "synthetic desktop wire test",
                "body": "synthetic", "assignee_name": member})
            tid = task["task_id"]
            claim = await call(PORT, token, "task_claim", {"task_id": tid})
            script = Path(__file__).resolve().parents[1] / "runtime/computer-use/test-hub-wire.mjs"
            with tempfile.TemporaryDirectory(dir=temp) as root:
                for mode, claim_token in [
                    ("normal", claim["claim_token"]), ("wrong_claim", "wrong_claim")
                ]:
                    result = await asyncio.to_thread(subprocess.run,
                        ["node", str(script)], input=json.dumps({
                            "memberToken": token, "taskId": tid, "claimToken": claim_token,
                            "root": root, "member": member, "scenario": mode
                        }), text=True, capture_output=True, timeout=30)
                    if result.returncode != 0 or result.stdout != "PASS desktop runtime transport\n":
                        raise AssertionError("desktop Runtime wire fixture failed: " + mode)
                    snapshot = await call(PORT, dispatcher, "desktop_status", {})
                    assert snapshot.get("held") is False
                    assert not list(Path(root).iterdir())
            await call(PORT, dispatcher, "task_cancel", {"task_id": tid})

        asyncio.run(scenario())
    print("PASS authenticated Hub + simulated Runtime (normal and wrong claim)")


if __name__ == "__main__":
    main()
