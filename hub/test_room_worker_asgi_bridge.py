"""Owned, socket-free FastMCP witness for synthetic Swift worker tests."""
import asyncio
import contextlib
import json
import os
from pathlib import Path
import sys

import httpx2
import hub

LIMIT = 65536
TOOL_ALLOWLIST = {
    "member_register", "member_quota_set", "heartbeat", "room_team_create",
    "room_team_roster", "room_team_launch", "task_claim", "task_team_checkpoint",
    "task_team_api_poll", "task_accept_transfer", "task_team_context",
    "run_start", "task_complete", "task_block", "task_list",
}


def unpack(response):
    if response.status_code != 200:
        raise RuntimeError("fixture MCP HTTP-shaped request rejected")
    payload = response.json()
    result = payload.get("result", {})
    if "error" in payload or result.get("isError"):
        raise RuntimeError("fixture MCP tool rejected")
    value = result.get("structuredContent")
    if isinstance(value, dict):
        return value
    return json.loads(result["content"][0]["text"])


async def run(output):
    root = Path.cwd()
    if not root.name.startswith("PackProviderAdapter-"):
        raise RuntimeError("unsafe fixture directory")
    hub.BASE = str(root)
    hub.DB_PATH = str(root / "fixture.sqlite")
    hub.ATTACH_DIR = str(root / "attachments")
    hub.init()
    tokens = {"dispatcher": (root / ".dispatcher_token").read_text().strip()}
    app = hub.build_server().http_app(path="/mcp", transport="streamable-http",
                                     stateless_http=True, json_response=True)
    async with app.router.lifespan_context(app):
        async with httpx2.AsyncClient(
            transport=httpx2.ASGITransport(app=app), trust_env=False,
            base_url="http://127.0.0.1:8794",
        ) as client:
            rpc_id = 0
            while line := sys.stdin.buffer.readline(LIMIT + 1):
                # No account material enters or exits the bridge. Every token
                # belongs to a disposable actor in this process's own database.
                if len(line) > LIMIT or not line.endswith(b"\n"):
                    raise RuntimeError("fixture input overflow")
                request = json.loads(line)
                actor, tool, args = (request[key] for key in ("actor", "tool", "args"))
                rpc_id += 1
                try:
                    assert tool in TOOL_ALLOWLIST and actor in tokens
                    headers = {"Authorization": f"Bearer {tokens[actor]}",
                               "Accept": "application/json, text/event-stream",
                               "MCP-Protocol-Version": "2025-03-26"}
                    response = await client.post("/mcp", headers=headers, json={
                        "jsonrpc": "2.0", "id": rpc_id, "method": "tools/call",
                        "params": {"name": tool, "arguments": args}})
                    result = unpack(response)
                    if tool == "member_register":
                        tokens[args["name"]] = result.pop("token")
                    data = dict(result=result)
                except Exception as exc:
                    print(f"fixture tool {tool}: {type(exc).__name__}", file=sys.stderr)
                    data = {"error": "bridge rejected " + tool}
                encoded = json.dumps(data, separators=(",", ":"))
                if len(encoded.encode()) >= LIMIT:
                    raise RuntimeError("fixture output overflow")
                print(encoded, file=output, flush=True)


if __name__ == "__main__":
    if os.environ.get("PACK_ROOM_ASGI_READY") != "1":
        raise SystemExit("fixture must be launched by the deny-all harness")
    # Reserve stdout solely for IPC. Never print auth headers or arguments.
    with contextlib.redirect_stdout(sys.stderr):
        asyncio.run(run(sys.__stdout__))
