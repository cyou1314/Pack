#!/usr/bin/env python3
"""Verify the packaged trial can reserve, reopen and cancel without a Provider."""
import asyncio
import base64
import hashlib
import json
import sqlite3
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


async def export(work):
    config = settings(work)
    ticket = "b" * 32
    async with client(config["ownerToken"]) as owner:
        result = await owner.call_tool("workspace_export", {"ticket": ticket}, raise_on_error=False)
        assert result.is_error
    async with client(config["token"]) as dispatcher:
        result = await call(dispatcher, "workspace_export", {"ticket": ticket})
    raw = (work / (".pack-export-" + ticket)).read_bytes()
    assert result["bytes"] == len(raw) and config["token"].encode() not in raw
    assert not any(key in raw for key in (b"token_hash", b"claim_token", b"test-private-value"))
    return raw


PROFILE = "11111111-2222-3333-4444-555555555555"
MEMBER = "pack-agent-openai-" + PROFILE.replace("-", "") + "-abcdef12"


async def reconnect(work):
    config = settings(work)
    params = {"member_id": 5, "name": MEMBER, "digest": hashlib.sha256(b"trial-only").hexdigest()}
    async with client(config["token"]) as dispatcher:
        for _ in range(2):
            assert (await call(dispatcher, "workspace_reconnect", params))["bound"]
        assert not (await call(dispatcher, "workspace_reconnect", dict(params, digest="d"*64)))["bound"]
    async with client("trial-only") as member:
        listing = await call(member, "member_list", {})
        restored = next(m for m in listing["members"] if m["name"] == MEMBER)
        assert restored["id"] == 5 and restored["access_mode"] == "workspace"


def seed(work):
    content = b"test document"
    digest = hashlib.sha256(content).hexdigest()
    files = work / "attachments" / digest[:2]
    files.mkdir(parents=True, exist_ok=True)
    (files / (digest + ".png")).write_bytes(content)
    with sqlite3.connect(work / "pack.db") as db:
        db.execute("INSERT INTO attachments VALUES(1,?,'image/png',?,'demo.png',2,1,1,1)", (digest, len(content)))
        db.execute("INSERT INTO members(id,name,role,token_hash,profile,created_at) "
                   "VALUES(5,?,'member','test-private-value','Pack API Agent · openai',1)", (MEMBER,))
        db.execute("INSERT INTO skills VALUES(1,'assistant','test',1,1)")
        db.execute("INSERT INTO skill_versions VALUES(1,1,1,'skill body','owner',1)")
        db.execute("INSERT INTO member_skills VALUES(3,1,1)")
        db.execute("INSERT INTO member_memory_versions VALUES(1,'fixture-coder','global','','memory','owner','test','[]',6,1)")
        db.execute("INSERT INTO member_memory VALUES('fixture-coder','global','','memory',1,1)")
        db.execute("INSERT INTO collaboration_room_extensions VALUES(1,?,?,NULL)", ("a"*32, "a"*32 + ":1@" + "b"*40))
    root = work / "Agents"
    root.mkdir(mode=0o700)
    profile = dict(id=PROFILE, providerID="openai", displayName="API", mode="officialAPI", modelID="demo",
                   contextBoundary="packWorkspace", memoryBoundary="packManaged", enabledCapabilities=["chat"],
                   credentialReference=dict(kind="apiKey", vaultKey=PROFILE))
    (root / "agent-registry.json").write_text(json.dumps(dict(schemaVersion=1, profiles=[profile])))
    (root / "agent-provisioning.json").write_text("test-private-value")
    jobs = root / "LongTasks"
    jobs.mkdir(mode=0o700)
    ident = "11111111-2222-3333-4444-555555555555"
    (jobs / (ident + ".json")).write_text(json.dumps(dict(schemaVersion=1, id=ident, state="queued", retry={})))
    return digest


def stage(work, raw, *, journal=False):
    request = work / ".pack-restore-request"
    prefs = {"id": "c"*32, "drafts": {ROOM: "work"}, "seen": {}, "room": ROOM}
    if journal:
        prefs["journal"] = True
    request.write_bytes(json.dumps(prefs).encode() + b"\n" + raw)
    request.chmod(0o600)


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
        digest = seed(work)
        with run_hub(sys.executable, hub, work, log):
            raw = asyncio.run(export(work))
        # The v2 journal reuses the blank-only importer. Its receipt must describe
        # the actual sanitized export, not the pre-import task execution state.
        journal = root / "journal"
        with run_hub(sys.executable, hub, journal, log):
            pass
        stage(journal, raw, journal=True)
        with run_hub(sys.executable, hub, journal, log):
            receipt = json.loads((journal / ".pack-restore-receipt").read_text())
            after = asyncio.run(export(journal))
            assert hashlib.sha256(after).hexdigest() == receipt["journalBody"]
            assert "journal" not in receipt
            assert all(t["status"] in {"cancelled", "blocked"} for t in json.loads(after)["tables"]["tasks"])
        target = root / "clean"
        with run_hub(sys.executable, hub, target, log):
            own = settings(target)
        damaged = json.loads(raw)
        damaged["attachments"][digest] = base64.b64encode(b"corrupt").decode()
        stage(target, json.dumps(damaged).encode())
        with run_hub(sys.executable, hub, target, log):
            assert (target / ".pack-restore-error").read_text() == "invalid"
            assert not (target / ".pack-restore-receipt").exists()
        stage(target, raw)
        with run_hub(sys.executable, hub, target, log):
            assert (target / ".pack-restore-receipt").exists(), log.read_text()
            asyncio.run(reconnect(target))
            assert settings(target) == own and own != settings(work)
            assert (target / "attachments" / digest[:2] / (digest + ".png")).read_bytes() == b"test document"
            job = json.loads(next((target / "Agents/LongTasks").glob("*.json")).read_text())
            assert job["state"] == "paused" and "retry" not in job
            with sqlite3.connect(target / "pack.db") as db:
                assert db.execute("SELECT body FROM skill_versions").fetchone() == ("skill body",)
                assert db.execute("SELECT text FROM member_memory").fetchone() == ("memory",)
                assert db.execute("SELECT COUNT(*) FROM room_team_members").fetchone()[0] >= 2
                assert db.execute("SELECT COUNT(*) FROM collaboration_task_links").fetchone() == (3,)
                assert db.execute("SELECT COUNT(*) FROM collaboration_room_extensions").fetchone() == (1,)
                assert not db.execute("SELECT 1 FROM tasks WHERE status NOT IN ('cancelled','blocked')").fetchone()
                assert not db.execute("PRAGMA foreign_key_check").fetchone()
                db.execute("UPDATE member_memory SET text='newer'")
        stage(target, raw)
        with run_hub(sys.executable, hub, target, log):
            assert (target / ".pack-restore-error").read_text() == "occupied"
            with sqlite3.connect(target / "pack.db") as db:
                assert db.execute("SELECT text FROM member_memory").fetchone() == ("newer",)
        print("PASS workspace restore: fresh credentials, room, task, skill, extension, memory, attachment, no replay")
    print("PASS packaged trial: two synthetic Agents, idempotent reservation, task-card reopen, cancellation, selected roster and review queue, zero model calls")


if __name__ == "__main__":
    main()
