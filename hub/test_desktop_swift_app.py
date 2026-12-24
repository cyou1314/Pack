#!/usr/bin/env python3
"""macOS CI: Swift model -> private pipe -> simulated driver -> actual temporary Hub."""
import asyncio
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import threading
import time

import uvicorn
import hub
from test_collaboration_tools import call

PORT = 8794


def bind_fixture_listener(port=PORT):
    """Reserve the pinned endpoint; reuse TIME_WAIT but never a live listener."""
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", port))
        listener.listen(socket.SOMAXCONN)
        return listener
    except BaseException:
        listener.close()
        raise


def wait_for_fixture_server(server, thread, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if server.started:
            return
        if not thread.is_alive():
            break
        time.sleep(0.05)
    raise RuntimeError("isolated test Hub unavailable")


def main():
    if not shutil.which("node") or not shutil.which("swift"):
        raise RuntimeError("Node and Swift required for App integration")
    with bind_fixture_listener() as listener, tempfile.TemporaryDirectory(prefix="pack-swift-hub-") as temp:
        hub.BASE = temp
        hub.DB_PATH = os.path.join(temp, "pack.db")
        hub.ATTACH_DIR = os.path.join(temp, "attachments")
        hub.init()
        dispatcher = Path(temp, ".dispatcher_token").read_text(encoding="utf-8").strip()
        app = hub.build_server().http_app(path="/mcp", transport="streamable-http")
        server = uvicorn.Server(uvicorn.Config(app, log_level="warning", timeout_graceful_shutdown=2))
        thread = threading.Thread(target=server.run, kwargs={"sockets": [listener]}, daemon=True)
        thread.start()

        async def scenario():
            name = "swift-desktop-fixture"
            agent = await call(PORT, dispatcher, "member_register", {"name": name})
            token = agent["token"]
            task = await call(PORT, dispatcher, "task_create", {
                "room": "pack-main", "title": "synthetic Swift desktop integration",
                "body": "synthetic", "assignee_name": name})
            tid = task["task_id"]
            claim = await call(PORT, token, "task_claim", {"task_id": tid})
            root = Path(temp, "app-fixture")
            root.mkdir(mode=0o700)
            # The Swift XCTest executable receives only the private directory
            # path, never credentials in argv/env. All data is synthetic.
            receipt = root / "receipt.json"
            fd = os.open(receipt, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump({"memberID": agent["member_id"], "memberName": name,
                           "taskID": tid, "claimToken": claim["claim_token"],
                           "memberToken": token}, f)
            env = dict(os.environ, PACK_DESKTOP_LIVE_TEST_ROOT=str(root),
                       PACK_DESKTOP_FIXTURE_TEST_NODE=shutil.which("node"))
            repo = Path(__file__).resolve().parents[1]
            try:
                result = await asyncio.to_thread(subprocess.run, [
                    "swift", "test", "--package-path", str(repo / "app"),
                    "--filter",
                    "AgentDesktopHandoffTests/testAuthenticatedAppProcessAgainstIsolatedHub"
                ], env=env, text=True, capture_output=True, timeout=90)
                # Do not print child stdout/stderr: even synthetic credentials
                # should not be exposed by diagnostics. Require a real test pass.
                if (result.returncode != 0 or
                        "Executed 1 test, with 0 failures" not in result.stdout + result.stderr or
                        "testAuthenticatedAppProcessAgainstIsolatedHub]' passed" not in result.stdout + result.stderr):
                    raise AssertionError("Swift authenticated App integration failed")
                status = await call(PORT, dispatcher, "desktop_status", {})
                assert status.get("held") is False
                assert not list((root / "lease").iterdir())
                # Verify the real Hub recorded acquisition/release, not merely
                # an offline fallback producing a local success receipt.
                import sqlite3
                with sqlite3.connect(hub.DB_PATH) as conn:
                    events = conn.execute(
                        "SELECT action FROM audit WHERE actor=? AND action IN "
                        "('desktop_acquire','desktop_release')", (name,)).fetchall()
                assert sorted(row[0] for row in events) == ["desktop_acquire", "desktop_release"]
            finally:
                await call(PORT, dispatcher, "task_cancel", {"task_id": tid})
                receipt.unlink(missing_ok=True)

        try:
            wait_for_fixture_server(server, thread)
            asyncio.run(scenario())
        finally:
            server.should_exit = True
            thread.join(timeout=10)
            if thread.is_alive():
                raise RuntimeError("isolated test Hub did not stop")
    print("PASS Swift App authenticated desktop integration")


if __name__ == "__main__":
    main()
