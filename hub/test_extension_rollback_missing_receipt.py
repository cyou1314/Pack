"""Opt-in synthetic localhost test of a committed rollback without its success receipt."""
import asyncio
import os
import sqlite3
import tempfile
import threading
import uuid
from contextlib import closing
from unittest.mock import patch

from fastmcp.exceptions import ToolError
from fastmcp.server.middleware import Middleware

import hub
from test_collaboration_tools import call, extension_listing, extension_review, free_port, wait_port


def persisted(db_path, room, family):
    with closing(sqlite3.connect(db_path)) as db:
        pair = db.execute(
            "SELECT active_ref, previous_ref FROM collaboration_room_extensions WHERE room_id=? AND family_id=?",
            (room, family)).fetchone()
        rev = db.execute(
            "SELECT revision FROM collaboration_extension_release_revisions WHERE room_id=? AND family_id=?",
            (room, family)).fetchone()
        count = db.execute("SELECT count(*) FROM audit WHERE action=? AND detail=?",
                           ("collaboration_extension_set", f"room_id={room} family_id={family}")).fetchone()[0]
        return pair, rev, count


stage = "IMPORT_OR_ENTRY"


def at(label):
    global stage
    stage = label


class OmitOneReceipt(Middleware):
    def __init__(self, db):
        self.db = db
        self.args = None
        self.witness = None
        self.matching_calls = 0

    async def on_call_tool(self, context, call_next):
        message = context.message
        args = message.arguments or {}
        if message.name != "collaboration_extension_set_v2" or self.args is None or args != self.args:
            return await call_next(context)
        self.matching_calls += 1
        result = await call_next(context)
        if self.witness is not None:
            return result
        room, family = args["room_id"], args["family_id"]
        self.witness = persisted(self.db, room, family)
        if (self.witness[0] != (args["workflow_ref"], args["expected_ref"])
                or self.witness[1] != (args["expected_revision"] + 1,)):
            raise ToolError("synthetic rollback not observed")
        # The real store committed. The test server deliberately emits no success receipt.
        raise ToolError("synthetic rollback success receipt omitted")


async def exercise(port, dispatcher, middleware):
    at("REGISTER")
    member = await call(port, dispatcher, "member_register", {"name": "owner"})
    if not member.get("token"):
        raise AssertionError("temporary owner registration failed")
    token = member["token"]
    at("ROOM_CREATE")
    created = await call(port, dispatcher, "room_create", {"name": "rollback-receipt-fixture"})
    room = created.get("room_id")
    if not isinstance(room, int):
        raise AssertionError("temporary room setup failed")
    family = uuid.uuid4().hex
    prior, active = (family + ":1@" + c * 40 for c in ("a", "b"))
    for pin in (prior, active):
        at("SEED_REVIEW")
        review = await extension_review(port, token, room, family, pin)
        at("SEED_SET")
        reply = await call(port, token, "collaboration_extension_set_v2", review)
        assert reply.get("active_ref") == pin
    at("ROLLBACK_REVIEW")
    rollback = await extension_review(port, token, room, family, prior)
    middleware.args = rollback
    before = persisted(middleware.db, room, family)
    at("ROLLBACK_CALL")
    result = await call(port, token, "collaboration_extension_set_v2", rollback)
    if "synthetic rollback success receipt omitted" not in result.get("error", ""):
        at("ROLLBACK_NO_MATCH" if middleware.matching_calls == 0 else
           "ROLLBACK_NO_WITNESS" if middleware.witness is None else
           "ROLLBACK_ERROR_SHAPE" if "error" in result else "ROLLBACK_UNEXPECTED_SUCCESS")
        raise AssertionError("unexpected synthetic rollback receipt result")
    at("DURABLE_WITNESS")
    assert middleware.matching_calls == 1
    assert middleware.witness == ((prior, active), (rollback["expected_revision"] + 1,), before[2] + 1)
    # call() opens and closes a fresh StreamableHttpTransport on each call.
    # This is transport readback, not a Swift/App lifecycle test.
    at("READBACK")
    readback = await extension_listing(port, token, room)
    row = next(x for x in readback["extensions"] if x["family_id"] == family)
    assert (row["active_ref"], row["previous_ref"], row["release_revision"]) == (
        prior, active, rollback["expected_revision"] + 1)
    assert middleware.matching_calls == 1
    assert persisted(middleware.db, room, family) == middleware.witness
    at("OLD_REVIEW")
    rejected = await call(port, token, "collaboration_extension_set_v2", rollback)
    assert "error" in rejected and "synthetic rollback success receipt omitted" not in rejected["error"]
    assert persisted(middleware.db, room, family) == middleware.witness


def main():
    if os.environ.get("PACK_RUN_LOCAL_ROLLBACK_RECEIPT_FIXTURE") != "1":
        print("SKIP: requires opt-in disposable localhost Hub")
        return
    # Caller runs this bounded single-process harness in an isolated loopback-only environment.
    # Daemon server cannot outlive this fixture process.
    with tempfile.TemporaryDirectory(prefix="pack-rollback-receipt-") as root:
        hub.BASE = root
        hub.DB_PATH = os.path.join(root, "pack.db")
        hub.ATTACH_DIR = os.path.join(root, "attachments")
        at("INIT")
        hub.init()
        with open(os.path.join(root, ".dispatcher_token"), encoding="utf-8") as file:
            dispatcher = file.read().strip()
        with patch.dict(os.environ, {"PACK_COLLABORATION_EXECUTOR_TRANSPORT": "1"}):
            at("BUILD")
            server = hub.build_server()
        middleware = OmitOneReceipt(hub.DB_PATH)
        at("MIDDLEWARE")
        server.add_middleware(middleware)
        port = free_port()
        threading.Thread(target=server.run, kwargs={
            "transport": "http", "host": "127.0.0.1", "port": port, "path": "/mcp",
        }, daemon=True).start()
        at("LISTEN")
        if not wait_port(port, timeout=5):
            raise AssertionError("temporary localhost Hub did not become ready")
        asyncio.run(asyncio.wait_for(exercise(port, dispatcher, middleware), timeout=25))
    at("CLEANUP")
    print("PASS synthetic Hub rollback: commit witnessed before receipt omission; fresh readback and old review rejection")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        fixed_classes = (AssertionError, AttributeError, ImportError, OSError, RuntimeError,
                         TimeoutError, TypeError, ValueError, KeyError)
        code = next((cls.__name__ for cls in fixed_classes if isinstance(error, cls)), "Other")
        print(f"DIAGNOSTIC {stage} {code}", flush=True)
        raise SystemExit(1) from None
