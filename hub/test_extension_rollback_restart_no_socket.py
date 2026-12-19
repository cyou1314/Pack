"""Disposable restart witness: real Hub registry/auth/SQLite, in-memory MCP, no HTTP."""
import asyncio
import ctypes
import errno
import json
import os
from pathlib import Path
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
from contextlib import closing
from unittest.mock import patch

from fastmcp import Client
from fastmcp.exceptions import ToolError
from fastmcp.server.middleware import Middleware

import hub

WRITE = "collaboration_extension_set_v2"
READ = "collaboration_extension_list"
FAMILY = "c" * 32
PIN_A = FAMILY + ":1@" + "a" * 40
PIN_B = FAMILY + ":2@" + "b" * 40
PHASE = "ENTRY"


def phase(name):
    global PHASE
    PHASE = name


def fence():
    assert sys.platform == "linux" and os.getuid() != 0
    lib = ctypes.CDLL("libseccomp.so.2")
    lib.seccomp_init.argtypes = (ctypes.c_uint32,)
    lib.seccomp_init.restype = ctypes.c_void_p
    lib.seccomp_syscall_resolve_name.argtypes = (ctypes.c_char_p,)
    lib.seccomp_rule_add.argtypes = (ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int, ctypes.c_uint)
    lib.seccomp_load.argtypes = (ctypes.c_void_p,)
    lib.seccomp_release.argtypes = (ctypes.c_void_p,)
    ctx = lib.seccomp_init(0x7FFF0000)
    assert ctx
    try:
        for name in (b"socket", b"connect", b"bind", b"listen", b"accept", b"accept4"):
            number = lib.seccomp_syscall_resolve_name(name)
            assert number >= 0 and lib.seccomp_rule_add(ctx, 0x00050000 | errno.EPERM, number, 0) == 0
        assert lib.seccomp_load(ctx) == 0
    finally:
        lib.seccomp_release(ctx)
    for af in (socket.AF_INET, socket.AF_INET6):
        try:
            socket.socket(af, socket.SOCK_STREAM)
        except PermissionError as error:
            assert error.errno == errno.EPERM
        else:
            raise AssertionError("Internet socket canary not denied")


def snapshot(base):
    with closing(sqlite3.connect((base / "pack.db").as_uri() + "?mode=ro", uri=True)) as conn:
        assert conn.execute("PRAGMA quick_check").fetchone() == ("ok",)
        return [
            conn.execute("SELECT room_id,family_id,active_ref,previous_ref FROM collaboration_room_extensions ORDER BY 1,2").fetchall(),
            conn.execute("SELECT room_id,family_id,revision FROM collaboration_extension_release_revisions ORDER BY 1,2").fetchall(),
            conn.execute("SELECT id,action,detail FROM audit WHERE action LIKE 'collaboration_extension_%' ORDER BY id").fetchall(),
        ]


def normalize(value):
    return json.loads(json.dumps(value))


def write_marker(base, name, data):
    path = base / (name + ".tmp")
    with path.open("x", encoding="utf-8") as out:
        json.dump(data, out)
        out.flush()
        os.fsync(out.fileno())
    path.rename(base / name)
    descriptor = os.open(base, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def configure(base):
    hub.BASE = str(base)
    hub.DB_PATH = str(base / "pack.db")
    hub.ATTACH_DIR = str(base / "attachments")
    hub.init()
    with patch.dict(os.environ, {"PACK_COLLABORATION_EXECUTOR_TRANSPORT": "1"}):
        return hub.build_server()


async def call(client, token, name, args):
    # Only emulates HTTP's synthetic Authorization header. authenticate() still
    # performs the exact production token lookup, role and scoped room checks.
    with patch("fastmcp.server.dependencies.get_http_headers",
               return_value={"authorization": "Bearer " + token}):
        result = await client.call_tool(name, args)
    assert not getattr(result, "is_error", False)
    return result.structured_content or json.loads(result.content[0].text)


async def listed(client, token, room):
    return await call(client, token, READ, {"room_id": room, "include_submission_scope": True})


async def review(client, token, room, target):
    listing = await listed(client, token, room)
    scope = listing["submission_scope"]
    assert listing["scoped_release_version"] == 2 and scope["room_id"] == room
    row = next((x for x in listing["extensions"] if x["family_id"] == FAMILY), {})
    args = {"room_id": room, "family_id": FAMILY, "workflow_ref": target,
            "expected_ref": row.get("active_ref") or "",
            "expected_previous_ref": row.get("previous_ref") or "",
            "expected_revision": row.get("release_revision", 0),
            "expected_instance_id": scope["instance_id"], "expected_owner_id": scope["owner_id"]}
    proof = await call(client, token, "collaboration_extension_review_v2", args)
    assert proof["submission_scope"] == scope
    assert proof["release_revision"] == args["expected_revision"]
    return args | {"review_proof": proof["review_proof"]}


class WithholdReceipt(Middleware):
    def __init__(self, base):
        self.base = base
        self.test = None

    async def on_call_tool(self, context, call_next):
        result = await call_next(context)
        if self.test is None or context.message.name != WRITE or context.message.arguments != self.test["rollback"]:
            return result
        phase("COMMIT_WITNESS")
        test = self.test
        before = test.pop("before")
        room = test["scope"]["room_id"]
        now = snapshot(self.base)
        assert len(now[2]) == len(before[2]) + 1 and now[2][:-1] == before[2]
        assert now[2][-1][1:] == ("collaboration_extension_set", f"room_id={room} family_id={FAMILY}")
        assert (room, FAMILY, PIN_A, PIN_B) in now[0]
        assert (room, FAMILY, test["rollback"]["expected_revision"] + 1) in now[1]
        for index in range(2):
            assert [x for x in now[index] if x[0] != room] == [x for x in before[index] if x[0] != room]
        write_marker(self.base, "committed.json", test | {"database": now})
        # Transport-layer result intentionally remains in this owned process.
        # No code after this gate runs: the parent verifies a SIGKILL exit.
        await asyncio.Event().wait()
        raise AssertionError("withheld success escaped")


async def producer(base):
    phase("PRODUCER_INIT")
    server = configure(base)
    middleware = WithholdReceipt(base)
    server.add_middleware(middleware)
    dispatcher = (base / ".dispatcher_token").read_text().strip()
    async with Client(server) as client:
        phase("SEED")
        owner = await call(client, dispatcher, "member_register", {"name": "owner"})
        token = owner["token"]
        room, neighbor = [(await call(client, dispatcher, "room_create", {"name": name}))["room_id"]
                          for name in ("rollback-restart", "rollback-neighbor")]
        assert room != neighbor
        for target_room, target in ((room, PIN_A), (room, PIN_B), (neighbor, PIN_B)):
            args = await review(client, token, target_room, target)
            written = await call(client, token, WRITE, args)
            assert written["active_ref"] == target
        rollback = await review(client, token, room, PIN_A)
        target = await listed(client, token, room)
        other = await listed(client, token, neighbor)
        assert target["extensions"] == [{"family_id": FAMILY, "active_ref": PIN_B,
                                          "previous_ref": PIN_A, "release_revision": rollback["expected_revision"]}]
        middleware.test = {"rollback": rollback, "scope": target["submission_scope"],
                           "other": other, "token": token, "before": snapshot(base)}
        phase("CALL_WRITE")
        await call(client, token, WRITE, rollback)
        raise AssertionError("producer received success")


async def verifier(base):
    phase("VERIFIER_INIT")
    expected = json.loads((base / "committed.json").read_text())
    server = configure(base)
    token, scope, old = (expected[k] for k in ("token", "scope", "rollback"))
    async with Client(server) as client:
        phase("READ_AFTER_RESTART")
        assert normalize(snapshot(base)) == expected["database"]
        try:
            await listed(client, "not-a-valid-synthetic-token", scope["room_id"])
        except ToolError:
            pass
        else:
            raise AssertionError("production authentication not enforced")
        read = await listed(client, token, scope["room_id"])
        assert read["room_id"] == scope["room_id"] and read["submission_scope"] == scope
        assert read["scoped_release_version"] == 2
        assert read["extensions"] == [{"family_id": FAMILY, "active_ref": PIN_A, "previous_ref": PIN_B,
                                      "release_revision": old["expected_revision"] + 1}]
        assert await listed(client, token, expected["other"]["room_id"]) == expected["other"]
        phase("REJECT_OLD")
        try:
            await call(client, token, WRITE, old)
        except ToolError as error:
            assert "extension" in str(error).lower()
        else:
            raise AssertionError("stale proof was accepted")
        assert await listed(client, token, scope["room_id"]) == read
        assert await listed(client, token, expected["other"]["room_id"]) == expected["other"]
        assert normalize(snapshot(base)) == expected["database"]
    print("PASS fresh Hub: exact scoped pins/revision, stale approval refused, audit and neighbor unchanged", flush=True)


def main():
    os.umask(0o077)
    phase("FENCE")
    fence()
    if len(sys.argv) == 3:
        mode, base = sys.argv[1], Path(sys.argv[2]).resolve(strict=True)
        asyncio.run((producer if mode == "produce" else verifier)(base))
        return
    assert len(sys.argv) == 1
    print("PASS fence: socket/bind/connect/listen denied; memory MCP only", flush=True)
    with tempfile.TemporaryDirectory(prefix="pack-rollback-restart-") as path:
        base = Path(path)
        this = str(Path(__file__).resolve())
        argv = [sys.executable, "-B", this]
        phase("OWNED_PRODUCER")
        with (base / "producer.log").open("w+") as out:
            proc = subprocess.Popen(argv + ["produce", path], stdout=out, stderr=out)
            try:
                deadline = time.monotonic() + 28
                while not (base / "committed.json").is_file():
                    if proc.poll() is not None or time.monotonic() >= deadline:
                        out.seek(0)
                        for line in out:
                            if line.startswith("DIAGNOSTIC "):
                                print(line.strip(), flush=True)
                        raise AssertionError("producer did not publish witness")
                    time.sleep(0.05)
                assert proc.poll() is None
                proc.kill()
                assert proc.wait(timeout=5) == -signal.SIGKILL
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)
        assert normalize(snapshot(base)) == json.loads((base / "committed.json").read_text())["database"]
        print("PASS owned producer SIGKILL after SQLite commit, before in-memory success receipt", flush=True)
        phase("FRESH_VERIFIER")
        subprocess.run(argv + ["verify", path], check=True, timeout=28)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(f"DIAGNOSTIC {PHASE} {type(error).__name__}", flush=True)
        raise SystemExit(1) from None
