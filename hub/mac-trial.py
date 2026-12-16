#!/usr/bin/env python3
"""Run the matching test Hub in an explicitly chosen private workspace."""
import argparse
import asyncio
import contextlib
import ctypes
import multiprocessing
import json
import os
import re
import socket
import sqlite3
import stat
import sys
import tempfile
import uuid
from pathlib import Path

HOST = "127.0.0.1"
PORT = 8794
URL = f"http://{HOST}:{PORT}/mcp"
CONFIG = "config.json"
MARKER = ".pack-trial-revision"
INSTANCE_ID = ".pack-trial-id"
LAYOUT = ".pack-trial-layout"
UPGRADE_TRANSACTION = ".pack-trial-upgrade-transaction"


def private_file(path):
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
            or stat.S_IMODE(info.st_mode) & 0o077):
        raise ValueError(f"unsafe test workspace file: {path.name}")
    return path


def write_new(path, data):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        output.write(data)


def validate_workspace(path, revision):
    info = path.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
            or stat.S_IMODE(info.st_mode) & 0o077):
        raise ValueError("choose a private test directory owned by this macOS user")
    if not (path / MARKER).exists():
        raise ValueError(f"workspace has no completed trial marker; its contents were left untouched: {path}. "
                         "Move the directory aside intact or extract the kit to a new directory and retry.")
    if private_file(path / MARKER).read_text(encoding="utf-8").strip() != revision:
        raise ValueError("test workspace belongs to another candidate; choose a new path")
    instance = private_file(path / INSTANCE_ID).read_text(encoding="utf-8").strip()
    if re.fullmatch(r"[a-f0-9]{32}", instance) is None:
        raise ValueError("invalid trial workspace identity")
    config = json.loads(private_file(path / CONFIG).read_text(encoding="utf-8"))
    if not isinstance(config, dict) or config.get("hubUrl") != URL:
        raise ValueError("test configuration must point to the fixed loopback Hub")
    for name in ("pack.db", ".dispatcher_token"):
        private_file(path / name)
    attachments = path / "attachments"
    if attachments.exists() or attachments.is_symlink():
        info = attachments.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
            raise ValueError("unsafe attachment directory in the test workspace")
    return instance


async def provision(config_path, dispatcher_token, revision):
    from fastmcp import Client
    from fastmcp.client.transports import StreamableHttpTransport

    def transport(token):
        return StreamableHttpTransport(URL, headers={"Authorization": f"Bearer {token}"})

    async with Client(transport(dispatcher_token)) as client:
        result = await client.call_tool("member_register", {"name": "owner"})
        payload = result.structured_content
        if payload is None:
            payload = json.loads(result.content[0].text)
        owner = payload.get("token") if isinstance(payload, dict) else None
        if not isinstance(owner, str) or not owner:
            raise ValueError("no owner credential returned by the test Hub")
    async with Client(transport(owner)) as client:
        await client.call_tool("collaboration_executor_status", {})
        await client.call_tool("room_post", {
            "room": "pack-main", "body": "首次协作试用：请用两条简短的要点说明今天的工作计划。"
        })
    write_new(config_path, json.dumps({"hubUrl": URL, "token": dispatcher_token, "ownerToken": owner}) + "\n")
    write_new(config_path.with_name(INSTANCE_ID), uuid.uuid4().hex + "\n")
    write_new(config_path.with_name(LAYOUT), "1\n")
    write_new(config_path.with_name(MARKER), revision + "\n")


def initialize_hub(path):
    import hub

    hub.BASE = str(path)
    hub.DB_PATH = str(path / "pack.db")
    hub.ATTACH_DIR = str(path / "attachments")
    hub.init()
    return hub


def verify_staged_database(path):
    with contextlib.closing(sqlite3.connect(path / "pack.db")) as connection:
        check = connection.execute("PRAGMA quick_check").fetchall()
        foreign_keys = connection.execute("PRAGMA foreign_key_check").fetchone()
        if check != [("ok",)] or foreign_keys is not None:
            raise ValueError("试用数据库未通过完整性检查，已保留原工作区。")
        connection.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()


def prepare_upgrade(path, revision):
    if not path.name.startswith(".Pack-Trial.upgrade-"):
        raise ValueError("升级准备只能在私有的工作区副本上进行。")
    marker = private_file(path / MARKER)
    previous = marker.read_text(encoding="utf-8").strip()
    if not re.fullmatch(r"[a-f0-9]{40}", previous):
        raise ValueError("原工作区版本标记无效。")
    validate_workspace(path, previous)
    verify_staged_database(path)
    initialize_hub(path)
    verify_staged_database(path)
    if not os.path.lexists(path / LAYOUT):
        write_new(path / LAYOUT, "1\n")
    # The staged copy is unpublished. Update its marker only after validation.
    marker.write_text(revision + "\n", encoding="utf-8")
    validate_workspace(path, revision)


async def serve(listener, path, revision, bootstrap_only=False):
    import uvicorn

    hub = initialize_hub(path)
    server_tools = hub.build_server()
    if not bootstrap_only:
        import workspace_snapshot
        workspace_snapshot.register(server_tools, hub, path, write_new)
        import workspace_presence
        workspace_presence.register(server_tools, hub, path, validate_workspace(path, revision))
    app = server_tools.http_app(path="/mcp", transport="streamable-http")
    server = uvicorn.Server(uvicorn.Config(app, log_level="warning", access_log=False,
                                          timeout_graceful_shutdown=2))
    task = asyncio.create_task(server.serve(sockets=[listener]))
    try:
        async with asyncio.timeout(15):
            while not server.started:
                if task.done():
                    raise RuntimeError("loopback Hub stopped during startup")
                await asyncio.sleep(0.05)
            if bootstrap_only:
                token = private_file(path / ".dispatcher_token").read_text(encoding="utf-8").strip()
                await provision(path / CONFIG, token, revision)
                return  # finally drains the server before the staged directory is published
        print(f"Test Hub ready at {URL}", flush=True)
        print(f"PACK_CONFIG_PATH={path / CONFIG}", flush=True)
        await task
    finally:
        server.should_exit = True
        with contextlib.suppress(asyncio.CancelledError):
            await task


def atomic_workspace_rename(stage, path, *, exchange):
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin":
        flags = 2 if exchange else 4  # RENAME_SWAP / RENAME_EXCL
        result = libc.renamex_np(os.fsencode(stage), os.fsencode(path), flags)
    elif sys.platform.startswith("linux") and hasattr(libc, "renameat2"):
        flags = 2 if exchange else 1  # RENAME_EXCHANGE / RENAME_NOREPLACE
        result = libc.renameat2(-100, os.fsencode(stage), -100, os.fsencode(path), flags)
    else:
        raise RuntimeError("atomic workspace publication is unavailable")
    if result:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(path))


def publish_workspace(stage, path):
    # An existing directory, including an empty one, belongs to the user.
    atomic_workspace_rename(stage, path, exchange=False)


def exchange_workspaces(stage, path):
    atomic_workspace_rename(stage, path, exchange=True)


def bootstrap_child(listener, stage, revision):
    # Spawn a separate interpreter: Hub background workers and SQLite handles
    # must all be gone before rename, not merely after the HTTP server stops.
    with listener:
        asyncio.run(serve(listener, stage, revision, bootstrap_only=True))


def bootstrap(listener, stage, revision):
    process = multiprocessing.get_context("spawn").Process(
        target=bootstrap_child, args=(listener, stage, revision))
    process.start()
    try:
        process.join(28)
        if process.is_alive() or process.exitcode != 0:
            raise RuntimeError("first-run setup did not finish; reopen the kit to retry. "
                               f"Private staging directory retained: {stage}")
    finally:
        if process.is_alive():
            process.kill()
        process.join()
        process.close()


def resolve_workspace(listener, path, revision):
    try:
        path.lstat()
    except FileNotFoundError:
        # Never guess whether an existing directory is a failed run or user
        # data. A killed attempt leaves only its private, unique sibling.
        stage = Path(tempfile.mkdtemp(prefix=f".{path.name}.initializing-", dir=path.parent))
        bootstrap(listener, stage, revision)
        validate_workspace(stage, revision)
        publish_workspace(stage, path)
    else:
        validate_workspace(path, revision)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workspace", type=Path, help="new or existing candidate test workspace")
    parser.add_argument("--prepare-upgrade", action="store_true", help="migrate a staged copy without starting the Hub")
    args = parser.parse_args()
    path = args.workspace.expanduser().absolute()
    try:
        revision = Path(__file__).with_name("SOURCE-REVISION").read_text(encoding="utf-8").strip()
        if re.fullmatch(r"[a-f0-9]{40}", revision) is None:
            raise ValueError("missing candidate source revision")
        os.umask(0o077)
        if args.prepare_upgrade:
            prepare_upgrade(path, revision)
            return 0
        os.environ["PACK_COLLABORATION_EXECUTOR_TRANSPORT"] = "1"
        os.environ["PACK_HUB_TIME_OFFSET"] = "0"
        # The bootstrap sends newly generated credentials only to this listener.
        # Do not inherit proxy routing from the user's terminal session.
        os.environ["NO_PROXY"] = HOST
        os.environ["no_proxy"] = HOST
        with socket.socket() as listener:
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                listener.bind((HOST, PORT))
            except OSError as error:
                raise ValueError("port 8794 is already in use; test Hub not started") from error
            listener.listen()
            resolve_workspace(listener, path, revision)
            import workspace_snapshot
            workspace_snapshot.restore(path, revision, globals())
            asyncio.run(serve(listener, path, revision))
    except KeyboardInterrupt:
        return 0
    except (OSError, ValueError, RuntimeError, TimeoutError, sqlite3.Error) as error:
        print(f"Test Hub stopped: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
