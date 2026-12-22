#!/usr/bin/env python3
"""Real isolated Pack Hub + external-member CLI via a PTY; no real Doubao calls."""
import asyncio
import json
import os
import pty
import re
import secrets
import select
import signal
import subprocess
import tempfile
import time
from pathlib import Path

import hub
from test_collaboration_tools import call, start_hub

AGENT = str(Path(__file__).resolve().parents[1] / "runtime/pack-agent.mjs")
MEMBER = "doubao-cli-demo"
ROOM = "doubao-test-" + secrets.token_hex(8)
SECRET = "never-copy-this-marker"
REPLY = "[模拟豆包，无真实调用] 春天来了。"


async def exercise(folder, port, dispatcher):
    async def send(tool, **args):
        reply = await call(port, dispatcher, tool, args)
        assert "error" not in reply, tool
        return reply

    await send("room_create", name=ROOM)
    invite = await send("pair_code_create", member_name=MEMBER, provider="generic", room=ROOM)
    env = {**os.environ, "HOME": str(folder), "CANARY": SECRET, "PACK_TOKEN": SECRET}
    args = ["node", AGENT]
    pair = subprocess.run([*args, "pair", invite["pair_code"], "--hub",
                           f"http://127.0.0.1:{port}", "--profile", "doubao-rehearsal"],
                          capture_output=True, env=env, timeout=20)
    assert pair.returncode == 0
    token = json.loads((folder / ".pack-agent/doubao-rehearsal.json").read_text())["token"]

    async def invoke(task_id, action):
        master, slave = pty.openpty()
        proc = subprocess.Popen([*args, "doubao", "--fixture", str(task_id)], stdin=slave, stdout=slave, stderr=slave, env=env)
        os.close(slave)
        buf = b""
        answered = set()
        try:
            until = time.monotonic() + 25
            while time.monotonic() < until:
                if select.select([master], [], [], 0.08)[0]:
                    try:
                        chunk = os.read(master, 4096)
                    except OSError:
                        break
                    if not chunk:
                        break
                    buf += chunk
                    for code in re.findall(rb"(?:SEND|POST) [0-9]+ [a-f0-9]{6}", buf):
                        if code not in answered:
                            answered.add(code)
                            accept = not (action == "decline" and code.startswith(b"POST"))
                            os.write(master, (code if accept else b"") + b"\n")
                if action in ("interrupt", "remote") and "Pack 模拟执行中".encode() in buf:
                    if action == "interrupt":
                        proc.send_signal(signal.SIGINT)
                    else:
                        await send("task_cancel", task_id=task_id)
                    action = "stopped"
            rc = proc.wait(timeout=2)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            os.close(master)
        assert SECRET.encode() not in buf and token.encode() not in buf and b"pk-mem-" not in buf
        return rc, buf.decode("utf-8", "replace"), len(answered)

    for kind in ["ok", "login", "decline", "interrupt", "remote", "gate"]:
        title = "摘要：豆包 www.doubao.com" if kind != "gate" else "摘要"
        body = ("wait" if kind in ("interrupt", "remote") else kind) + "-test: $(printf text)"
        task_id = (await send("task_create", room=ROOM, assignee_name=MEMBER,
                              title=title, body=body))["task_id"]
        rc, display, confirmations = await invoke(task_id, kind)
        tasks = (await send("task_list", assignee_name=MEMBER))["tasks"]
        task = next(t for t in tasks if t["id"] == task_id)
        assert SECRET not in str(task)
        assert display.count("Pack 模拟执行中") == int(kind != "gate"), (kind, rc, confirmations, task["status"])
        if kind == "ok":
            assert rc == 0 and confirmations == 2 and REPLY in display
            assert task["status"] == "review" and task["result"] == REPLY
            again, output, prompts = await invoke(task_id, "again")
            assert again != 0 and prompts == 0 and "Pack 模拟执行中" not in output
        elif kind == "gate":
            assert rc != 0 and confirmations == 0 and task["status"] == "open"
        elif kind == "remote":
            assert rc != 0 and confirmations == 1 and task["status"] == "cancelled"
        else:
            assert rc != 0 and confirmations == (2 if kind == "decline" else 1)
            assert task["status"] == "blocked" and task["fail_class"] == "unknown"
            assert task["assignee"] == MEMBER and REPLY not in task["result"]
            if kind == "login":
                assert "doubao login" in display and "doubao login" in task["result"]
    print("Doubao PTY: review, no replay, login, decline, local/remote stop, egress OK")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="pack-doubao-hub-") as temp:
        hub.BASE = temp
        hub.DB_PATH = os.path.join(temp, "pack.db")
        hub.ATTACH_DIR = os.path.join(temp, "attachments")
        hub.init()
        auth = (Path(temp) / ".dispatcher_token").read_text().strip()
        asyncio.run(exercise(Path(temp), start_hub(enabled=False), auth))
