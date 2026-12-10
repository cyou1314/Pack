#!/usr/bin/env python3
"""Verify the packaged trial can reserve, reopen and cancel without a Provider."""
import asyncio
import json
import runpy
import sys
import tempfile
from pathlib import Path

from fastmcp import Client
from fastmcp.client.transports import StreamableHttpTransport

URL = "http://127.0.0.1:8794/mcp"
ROOM = "pack-main"


def settings(workspace):
    config = json.loads((workspace / "config.json").read_text(encoding="utf-8"))
    assert config["hubUrl"] == URL
    return config


def client(token):
    return Client(StreamableHttpTransport(URL, headers={"Authorization": f"Bearer {token}"}))


async def call(active, tool, args):
    result = await active.call_tool(tool, args)
    payload = result.structured_content
    if payload is None:
        payload = json.loads(result.content[0].text)
    assert isinstance(payload, dict), tool
    return payload


async def reserve(workspace):
    config = settings(workspace)
    # Both identities exist only inside this temporary packaged Hub.
    async with client(config["token"]) as dispatcher:
        a = await call(dispatcher, "member_register", {"name": "fixture-coder"})
        b = await call(dispatcher, "member_register", {"name": "fixture-auditor"})
    async with client(config["ownerToken"]) as owner:
        history = await call(owner, "room_read_new", {"room": ROOM})
        samples = [m for m in history["messages"] if m["author"] == "owner" and m["kind"] == "chat"]
        assert len(samples) == 1, "fresh trial must have one owner sample"
        source = samples[0]["id"]
        args = {"room": ROOM, "source_message_id": source, "mode": "compare",
                "leader_name": "fixture-coder", "worker_names": ["fixture-auditor"],
                "max_calls": 3}
        first = await call(owner, "collaboration_run_create", args)
        again = await call(owner, "collaboration_run_create", args)
        run = first["run"]
        assert again["run"] == run, "repeated reservation must be idempotent"
        assert run["source_message_id"] == source
        assert run["calls_used"] == 0 and run["status"] == "active"
        assert {step["key"] for step in run["steps"]} == {"analysis-0", "analysis-1", "final"}
        assert {step["member_id"] for step in run["steps"]} == {a["member_id"], b["member_id"]}
        assert all(step["status"] == "pending" for step in run["steps"])
        task_ids = {step["task_id"] for step in run["steps"]}
        assert len(task_ids) == 3 and all(isinstance(tid, int) and tid > 0 for tid in task_ids)
        return run


async def after_restart(workspace, original):
    config = settings(workspace)
    async with client(config["ownerToken"]) as owner:
        for step in original["steps"]:
            opened = await call(owner, "collaboration_run_get",
                                {"task_id": step["task_id"], "room_id": original["room_id"]})
            assert opened["run"] == original, "the original task card must survive a Hub restart"
        stopped = await call(owner, "collaboration_run_cancel", {"run_id": original["id"]})
        assert stopped["changed"] and stopped["run"]["status"] == "cancelled"
        assert stopped["run"]["calls_used"] == 0
        history = await call(owner, "room_read_new", {"room": ROOM})
        samples = [m for m in history["messages"] if m["author"] == "owner" and m["kind"] == "chat"]
        assert [m["id"] for m in samples] == [original["source_message_id"]], "sample must not be reposted"
        cards = [m["task_id"] for m in history["messages"] if m["kind"] == "task_card"]
        assert sorted(cards) == sorted(step["task_id"] for step in original["steps"]), "retry must not post duplicate cards"
        assert "publication_message_id" not in stopped["run"], "cancelling must not publish a model result"


async def verify_selected_room(workspace, team=None):
    config = settings(workspace)
    async with client(config["ownerToken"]) as owner:
        if team is None:
            room = await call(owner, "room_team_create", {
                "name": "trial-team", "member_names": ["fixture-coder", "fixture-auditor"], "operation_id": "d" * 32,
            })
            return await call(owner, "room_team_launch", {
                "room_id": room["room_id"], "title": "Trial parallel work", "brief": "Use synthetic input only",
                "lanes": [{"member": "fixture-coder", "work": "Inspect"}],
                "reviewer": {"member": "fixture-auditor", "work": "Review the saved result"},
                "operation_id": "e" * 32,
            })
        roster = await call(owner, "room_team_get", {"room": "trial-team"})
        assert roster["room_id"] == team["room_id"] and roster["scoped"]
        assert {m["name"] for m in roster["members"]} == {"fixture-coder", "fixture-auditor"}
        rows = await call(owner, "task_list", {"room": "trial-team"})
        assert [row["id"] for row in rows["tasks"]] == team["task_ids"]
        assert [row["status"] for row in rows["tasks"]] == ["open", "blocked"]


def main():
    kit = Path(sys.argv[1]).resolve(strict=True)
    hub = kit / "Hub"
    launcher = runpy.run_path(str(kit / "trial-launch.py"))
    run_hub = launcher["running_hub"]
    with tempfile.TemporaryDirectory(prefix="pack-trial-zero-cost-") as directory:
        root = Path(directory)
        work = root / "trial workspace"
        log = root / "trial.log"
        # The CI invokes us using its isolated, same-version Hub Python. We
        # exercise the packaged Hub, not a historical regression fixture.
        with run_hub(sys.executable, hub, work, log):
            original = asyncio.run(reserve(work))
            team = asyncio.run(verify_selected_room(work))
        with run_hub(sys.executable, hub, work, log):
            asyncio.run(after_restart(work, original))
            asyncio.run(verify_selected_room(work, team))
    print("PASS packaged trial: two synthetic Agents, idempotent reservation, task-card reopen, cancellation, selected roster and review queue, zero model calls")


if __name__ == "__main__":
    main()
