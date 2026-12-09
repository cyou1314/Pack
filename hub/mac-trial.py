#!/usr/bin/env python3
"""Run the matching test Hub in an explicitly chosen private workspace."""
import argparse
import asyncio
import contextlib
import json
import os
import re
import socket
import stat
import sys
import uuid
from pathlib import Path

HOST = "127.0.0.1"
PORT = 8794
URL = f"http://{HOST}:{PORT}/mcp"
CONFIG = "config.json"
MARKER = ".pack-trial-revision"
INSTANCE_ID = ".pack-trial-id"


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


def prepare_workspace(path, revision):
    try:
        path.mkdir(mode=0o700)
    except FileExistsError:
        info = path.lstat()
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
                or stat.S_IMODE(info.st_mode) & 0o077):
            raise ValueError("choose a private test directory owned by this macOS user")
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
        return False
    return True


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
    write_new(config_path.with_name(MARKER), revision + "\n")


async def serve(listener, path, revision, fresh):
    import hub
    import uvicorn

    hub.BASE = str(path)
    hub.DB_PATH = str(path / "pack.db")
    hub.ATTACH_DIR = str(path / "attachments")
    hub.init()
    app = hub.build_server().http_app(path="/mcp", transport="streamable-http")
    server = uvicorn.Server(uvicorn.Config(app, log_level="warning", access_log=False,
                                          timeout_graceful_shutdown=2))
    task = asyncio.create_task(server.serve(sockets=[listener]))
    try:
        async with asyncio.timeout(15):
            while not server.started:
                if task.done():
                    raise RuntimeError("loopback Hub stopped during startup")
                await asyncio.sleep(0.05)
            if fresh:
                token = private_file(path / ".dispatcher_token").read_text(encoding="utf-8").strip()
                await provision(path / CONFIG, token, revision)
        print(f"Test Hub ready at {URL}", flush=True)
        print(f"PACK_CONFIG_PATH={path / CONFIG}", flush=True)
        await task
    finally:
        server.should_exit = True
        with contextlib.suppress(asyncio.CancelledError):
            await task


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workspace", type=Path, help="new or existing candidate test workspace")
    args = parser.parse_args()
    path = args.workspace.expanduser().absolute()
    try:
        revision = Path(__file__).with_name("SOURCE-REVISION").read_text(encoding="utf-8").strip()
        if re.fullmatch(r"[a-f0-9]{40}", revision) is None:
            raise ValueError("missing candidate source revision")
        os.umask(0o077)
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
            fresh = prepare_workspace(path, revision)
            asyncio.run(serve(listener, path, revision, fresh))
    except KeyboardInterrupt:
        return 0
    except (OSError, ValueError, RuntimeError, TimeoutError) as error:
        print(f"Test Hub stopped: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
