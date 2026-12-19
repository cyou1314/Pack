"""Opt-in coordinator for exact Swift rollback fixture against one temporary Hub."""
import asyncio
import json
import os
from contextlib import contextmanager
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import threading
from unittest.mock import patch

import hub
from test_collaboration_tools import call, wait_port
from test_extension_rollback_missing_receipt import OmitOneReceipt, persisted


CASE = "PackCoreTests.AgentExtensionHubReceiptIntegrationTests/testLocalHubRollbackWithMissingReceiptRequiresFreshReadback"
XCTEST = re.compile(r"/Applications/Xcode[^/]*/Contents/Developer/.*?/xctest\Z")


LOOPBACK_PORT = 8794  # The same explicit HTTP port that PackHubURLPolicy accepts.


@contextmanager
def owned_listener(port):
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as reservation:
        # Bind without reuse before any HTTP probe. If occupied, never contact that service.
        reservation.bind(("127.0.0.1", port))
        with reservation.dup() as listener:
            yield listener


class SwiftRoomReceipt(OmitOneReceipt):
    def __init__(self, db):
        super().__init__(db)
        self.room = None
        self.owner = None
        self.restore_attempts = 0

    async def on_call_tool(self, context, call_next):
        message = context.message
        args = message.arguments or {}
        if (message.name == "collaboration_extension_set_v2" and self.room is not None
                and args.get("room_id") == self.room and args.get("expected_owner_id") == self.owner
                and args.get("workflow_ref") and args.get("expected_ref") != args.get("workflow_ref")
                and args.get("workflow_ref") == args.get("expected_previous_ref")):
            self.restore_attempts += 1
            if self.args is None:
                self.args = dict(args)
        return await super().on_call_tool(context, call_next)


async def setup(port, dispatcher, middleware):
    member = await call(port, dispatcher, "member_register", {"name": "owner"})
    made = await call(port, dispatcher, "room_create", {"name": "swift-rollback-fixture"})
    room = made.get("room_id")
    owner = member.get("member_id", member.get("id"))
    token = member.get("token")
    if type(room) is not int or not isinstance(token, str) or not token.startswith("pk-mem-"):
        raise AssertionError("synthetic bootstrap not available")
    # Verify the scope from the same public list contract Swift will use.
    scoped = await call(port, token, "collaboration_extension_list", {
        "room_id": room, "include_submission_scope": True})
    verified_owner = scoped.get("submission_scope", {}).get("owner_id")
    if type(verified_owner) is not int or (owner is not None and owner != verified_owner):
        raise AssertionError("synthetic owner scope not available")
    middleware.room, middleware.owner = room, verified_owner
    return {"port": port, "room": room, "ownerToken": token}


def main():
    if os.environ.get("PACK_COORDINATE_SWIFT_ROLLBACK_FIXTURE") != "1":
        print("SKIP: requires explicit disposable loopback runner")
        return
    if len(sys.argv) != 3:
        raise AssertionError("expected xctest and exact built bundle")
    xctest, bundle = map(lambda p: Path(p).resolve(strict=True), sys.argv[1:])
    if not XCTEST.fullmatch(str(xctest)) or bundle.name != "PackAppPackageTests.xctest":
        raise AssertionError("unexpected XCTest executable or bundle")
    # The outer hosted gate must provide the loopback-only process environment.
    port = LOOPBACK_PORT
    with owned_listener(port) as listener, tempfile.TemporaryDirectory(prefix="pack-swift-rollback-") as root:
        root_path = Path(root)
        hub.BASE = root
        hub.DB_PATH = str(root_path / "pack.db")
        hub.ATTACH_DIR = str(root_path / "attachments")
        hub.init()
        dispatcher = (root_path / ".dispatcher_token").read_text(encoding="utf-8").strip()
        with patch.dict(os.environ, {"PACK_COLLABORATION_EXECUTOR_TRANSPORT": "1"}):
            server = hub.build_server()
        middleware = SwiftRoomReceipt(hub.DB_PATH)
        server.add_middleware(middleware)
        threading.Thread(target=server.run, kwargs={
            "transport": "http", "host": "127.0.0.1", "port": port, "path": "/mcp",
            "sockets": [listener], "uvicorn_config": {"loop": "asyncio"},
        }, daemon=True).start()
        if not wait_port(port, timeout=5):
            raise AssertionError("temporary localhost Hub did not become ready")
        bootstrap = asyncio.run(asyncio.wait_for(setup(port, dispatcher, middleware), timeout=12))
        p = root_path / "bootstrap.json"
        fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(bootstrap, stream)
        fakehome = root_path / "home"
        fakehome.mkdir(mode=0o700)
        child_env = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": str(fakehome), "CFFIXED_USER_HOME": str(fakehome), "TMPDIR": root,
            "LANG": "en_US.UTF-8",
            "PACK_RUN_SWIFT_ROLLBACK_RECEIPT_FIXTURE": "1",
            "PACK_SWIFT_ROLLBACK_BOOTSTRAP": str(p),
        }
        try:
            with tempfile.TemporaryFile(dir=root) as logs:
                result = subprocess.run([str(xctest), "-XCTest", CASE, str(bundle)], env=child_env,
                                        stdin=subprocess.DEVNULL, stdout=logs, stderr=subprocess.STDOUT,
                                        timeout=90)
                if result.returncode != 0 or os.fstat(logs.fileno()).st_size > 65536:
                    raise AssertionError("selected XCTest did not pass")
                logs.seek(0)
                events = re.findall(r"^Test Case '-\[([^]]+)\]' (started|passed|failed|skipped)\b",
                                    logs.read().decode("utf-8", "replace"), re.MULTILINE)
                exact = CASE.replace("/", " ")
                if events != [(exact, "started"), (exact, "passed")]:
                    raise AssertionError("missing exact XCTest receipt")
        finally:
            p.unlink()
        if middleware.args is None or middleware.witness is None:
            raise AssertionError("rollback receipt omission was not armed")
        if middleware.restore_attempts != 1 or middleware.matching_calls != 1:
            raise AssertionError("client repeated rollback")
        assert persisted(hub.DB_PATH, middleware.room, middleware.args["family_id"]) == middleware.witness
        assert middleware.witness[2] == 3     # activation, update, restore exactly once
    print("PASS Swift localhost rollback receipt: one restore, fresh exact readback, no repeat")


if __name__ == "__main__":
    try:
        main()
    except Exception:
        raise SystemExit("FAIL Swift rollback coordinator; raw output withheld") from None
