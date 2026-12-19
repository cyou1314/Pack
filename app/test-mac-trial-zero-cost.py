#!/usr/bin/env python3
"""Verify the packaged trial can reserve, reopen and cancel without a Provider."""
import asyncio
import base64
import hashlib
import json
import os
import subprocess
import uuid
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


async def verify_handoff_adapter(work, team, earlier=None):
    """Exercise the bundled source transaction only. No Drive or model I/O."""
    config = settings(work)
    params = {"room_id": team["room_id"], "task_id": team["task_ids"][0], "recipient": "a"*64}

    async def reject(dispatcher, args, *, tool="room_team_move_v1"):
        denied = await dispatcher.call_tool(tool, args, raise_on_error=False)
        assert denied.is_error

    async with client(config["token"]) as dispatcher:
        seen = await call(dispatcher, "room_team_move", params)
        proof = seen["handoff"]
        assert proof["room"] == params["room_id"] and proof["task"] == params["task_id"]
        assert proof["recipient"] == params["recipient"] and proof["actor"] > 0
        assert not proof["fresh_stop"]
        if earlier is not None:
            assert seen["moved"] and seen["digest"] == earlier["digest"]
            assert proof["instance"] != earlier["handoff"]["instance"]
            await reject(dispatcher, dict(params, confirm=seen["digest"],
                                          expected_instance=earlier["handoff"]["instance"],
                                          expected_actor=proof["actor"]))
            return seen
        assert not seen["moved"]
        approved = dict(params, confirm=seen["digest"], expected_instance=proof["instance"],
                        expected_actor=proof["actor"])
        await reject(dispatcher, dict(params, confirm=seen["digest"]), tool="room_team_move")
        await reject(dispatcher, dict(params, confirm=seen["digest"]))  # v1 requires both independent pins
        await reject(dispatcher, dict(approved, expected_actor=proof["actor"] + 1))
        await reject(dispatcher, dict(approved, expected_instance="0"*32))
        async with client(config["ownerToken"]) as owner:
            rows = await call(owner, "task_list", {"room": "trial-team"})
            assert [row["status"] for row in rows["tasks"]] == ["open", "blocked"]
        committed = await call(dispatcher, "room_team_move_v1", approved)
        assert committed["moved"] and committed["handoff"]["fresh_stop"]
        assert committed["digest"] == seen["digest"]
        replay = await call(dispatcher, "room_team_move_v1", approved)
        assert replay["moved"] and not replay["handoff"]["fresh_stop"]
        await reject(dispatcher, dict(approved, recipient="b"*64))
        return committed


async def export(work):
    config = settings(work)
    ticket = uuid.uuid4().hex
    async with client(config["ownerToken"]) as owner:
        result = await owner.call_tool("workspace_export", {"ticket": ticket}, raise_on_error=False)
        assert result.is_error
    async with client(config["token"]) as dispatcher:
        result = await call(dispatcher, "workspace_export", {"ticket": ticket})
    raw = (work / (".pack-export-" + ticket)).read_bytes()
    assert result["bytes"] == len(raw) and config["token"].encode() not in raw
    assert config["ownerToken"].encode() not in raw
    agents = json.loads(raw)["agents"]
    assert "agent-provisioning.json" not in agents
    for blob in agents.values():
        content = base64.b64decode(blob, validate=True)
        assert not any(secret in content for secret in (b"test-private-value", b"synthetic-long-task-key"))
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


def seed(work, job):
    content = b"test document"
    digest = hashlib.sha256(content).hexdigest()
    files = work / "attachments" / digest[:2]
    files.mkdir(parents=True, exist_ok=True)
    (files / (digest + ".png")).write_bytes(content)
    with sqlite3.connect(work / "pack.db") as db:
        db.execute("INSERT INTO messages(room_id,author_id,kind,body,created_at) "
                   "VALUES(1,2,'approval_request','journal-approval',1)")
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
    profile = dict(id=PROFILE, providerID="openai", displayName="API", mode="officialAPI", modelID="gpt-6.2-sol",
                   contextBoundary="packWorkspace", memoryBoundary="packManaged", enabledCapabilities=["chat"],
                   credentialReference=dict(kind="apiKey", vaultKey=PROFILE))
    (root / "agent-registry.json").write_text(json.dumps(dict(schemaVersion=1, profiles=[profile])))
    (root / "agent-provisioning.json").write_text("test-private-value")
    jobs = root / "LongTasks"
    jobs.mkdir(mode=0o700)
    assert job["profileID"].lower() == PROFILE
    (jobs / (str(uuid.UUID(job["id"])) + ".json")).write_text(json.dumps(job))
    return digest


def stage(work, raw, *, journal=False):
    request = work / ".pack-restore-request"
    prefs = {"id": "c"*32, "drafts": {ROOM: "work"}, "seen": {}, "room": ROOM}
    if journal:
        prefs["journal"] = True
    request.write_bytes(json.dumps(prefs).encode() + b"\n" + raw)
    request.chmod(0o600)


def swift_fixture(root, phase):
    """Each invocation is a fresh process. A missing test/filter must not silently pass."""
    env = os.environ.copy()
    if phase == "seed":
        env["PACK_TEST_JOURNAL_OUTPUT"] = str(root)
        name = "AgentLongTaskQueueTests.testPortableJournalJob"
    else:
        env.update(PACK_TEST_JOURNAL_ROOT=str(root), PACK_TEST_JOURNAL_PHASE=phase)
        name = "WorkspaceDiskHistoryTests.testPackagedHistory"
    subprocess.run(["swift", "test", "--package-path", str(Path(__file__).resolve().parent),
                    "--skip-build", "--filter", name], env=env, check=True, timeout=120)
    if phase == "seed":
        job = json.loads((root / "queued.json").read_bytes())
        assert job["state"] == "queued" and job["steps"] and job["retry"]["attempt"] == 1
        return job
    witness = root / "phase-ok"
    if witness.read_text() != phase:
        raise RuntimeError("packaged Swift journal phase was not executed")
    witness.unlink()
    print("PASS journal phase:", phase, flush=True)


def uncertain_dispatch_copy(root, hub, log, run_hub):
    """Connect a real A queue's unknown receipt to a separately restored B."""
    source = root / "uncertain-source"
    destination = root / "uncertain-destination"
    for workspace in (source, destination):
        with run_hub(sys.executable, hub, workspace, log):
            pass
    identities = [settings(workspace) for workspace in (source, destination)]
    assert all(identities[0][key] != identities[1][key] for key in ("token", "ownerToken"))

    def queue(phase):
        env = dict(os.environ, PACK_TEST_JOURNAL_ROOT=str(root), PACK_TEST_UNCERTAIN_PHASE=phase)
        subprocess.run(["swift", "test", "--package-path", str(Path(__file__).resolve().parent),
                        "--skip-build", "--filter",
                        "AgentLongTaskQueueTests.testPackagedUncertainDispatchCopy"],
                       env=env, check=True, timeout=120)
        return json.loads((root / ("uncertain-" + phase + ".json")).read_bytes())

    a = queue("source")
    assert a["ordinals"] == [1, 2] and a["heldMicros"] > 0
    with run_hub(sys.executable, hub, source, log):
        raw = asyncio.run(export(source))
    emitted = json.loads(raw)["agents"]
    assert {"agent-execution-journal.json", "agent-cost-ledger.json"} <= set(emitted)
    swift_fixture(root, "uncertain-publish")
    swift_fixture(root, "uncertain-stage")
    with run_hub(sys.executable, hub, destination, log):
        receipt = json.loads((destination / ".pack-restore-receipt").read_bytes())
        assert receipt["room"] == "pack-main" and "journalBody" in receipt
        assert settings(destination) == identities[1]
    with run_hub(sys.executable, hub, destination, log):
        assert json.loads((destination / ".pack-restore-receipt").read_bytes()) == receipt
        assert settings(destination) == identities[1]
    b = queue("destination")
    assert a["workspace"] != b["workspace"] and a["job"] == b["job"] and a["steps"] == b["steps"]
    assert b["ordinals"] == [] and b["keyReads"] == 0
    assert b["heldMicros"] == a["heldMicros"]
    assert settings(source) == identities[0]
    print("PASS restored uncertain dispatch: source calls [1,2], distinct restored workspace same origin/steps; "
          "destination calls [], credential reads 0, unknown reservation preserved; no provider calls", flush=True)


async def change_local_name(work):
    async with client(settings(work)["token"]) as dispatcher:
        result = await call(dispatcher, "member_rename", {"name": "owner", "display_name": "Keep local name"})
        assert result["display_name"] == "Keep local name"


async def change_local_avatar(work):
    with sqlite3.connect(work / "pack.db") as db:
        used = {json.loads(row[0]).get("combo") for row in db.execute("SELECT avatar FROM members")}
    species = next(item for item in ("fox", "owl", "wolf") if f"{item}|ocean|none|mint" not in used)
    combo = dict(species=species, palette="ocean", accessory="none", bg="mint")
    async with client(settings(work)["token"]) as dispatcher:
        result = await call(dispatcher, "member_avatar_set", {"name": "owner", "avatar_combo": json.dumps(combo)})
        return result["avatar"]["combo"]


def verify_imported_job(root, job):
    original = json.loads((root / "queued.json").read_bytes())
    assert job["requiresDispatchAuthority"] is True
    assert job["id"] == original["id"]
    assert [s["id"] for s in job["steps"]] == [s["id"] for s in original["steps"]]


def journal_round_trip(root, hub, log, run_hub, work, raw, digest):
    b, c = root / "journal", root / "rollback"
    with run_hub(sys.executable, hub, b, log):
        original_b = settings(b)
    with run_hub(sys.executable, hub, c, log):
        original_c = settings(c)
    accounts = [settings(work), original_b, original_c]
    assert all(len({item[key] for item in accounts}) == 3 for key in ("token", "ownerToken"))

    def restored(target, original):
        assert settings(target) == original
        receipt = json.loads((target / ".pack-restore-receipt").read_text())
        assert receipt["room"] == "trial-team" and "journal" not in receipt
        assert receipt["drafts"] == {"trial-team": "shared-original"}
        exported = asyncio.run(export(target))
        assert hashlib.sha256(exported).hexdigest() == receipt["journalBody"]
        attachment = target / "attachments" / digest[:2] / (digest + ".png")
        assert hashlib.sha256(attachment.read_bytes()).hexdigest() == digest
        job = json.loads(next((target / "Agents/LongTasks").glob("*.json")).read_text())
        assert job["steps"] and job["state"] == "paused" and "retry" not in job
        verify_imported_job(root, job)
        assert not (target / "Agents/agent-provisioning.json").exists()
        with sqlite3.connect(target / "pack.db") as db:
            assert db.execute("SELECT kind FROM messages WHERE body='journal-approval'").fetchall() == [("chat",)]
            assert db.execute("SELECT COUNT(*) FROM messages").fetchone()[0] == len(json.loads(raw)["tables"]["messages"])
            assert db.execute("SELECT text FROM member_memory").fetchone() == ("memory",)
            assert db.execute("SELECT COUNT(*) FROM tasks").fetchone()[0] > 0
            assert not db.execute("SELECT 1 FROM tasks WHERE status NOT IN ('cancelled','blocked')").fetchone()
            assert not db.execute("SELECT 1 FROM collaboration_runs WHERE calls_used != 0 OR status='active'").fetchone()
            assert not db.execute("SELECT 1 FROM members WHERE token_hash='test-private-value'").fetchone()
            assert not db.execute("PRAGMA foreign_key_check").fetchone()
        return receipt["id"]

    # A -> encrypted disk journal -> blank B, using the actual packaged launcher.
    swift_fixture(root, "publish-a")
    swift_fixture(root, "stage-b")
    with run_hub(sys.executable, hub, b, log):
        ticket_b = restored(b, original_b)
    swift_fixture(root, "adopt-b")
    with run_hub(sys.executable, hub, b, log):
        assert restored(b, original_b) == ticket_b
    for phase in ("restart-b", "offline", "interrupt", "lost-ack", "reconnect-b", "retry-a",
                  "rollback", "stage-c"):
        swift_fixture(root, phase)
    with run_hub(sys.executable, hub, c, log):
        assert restored(c, original_c) != ticket_b
    swift_fixture(root, "verify-c")
    print("PASS journal: 3 isolated trials, durable encrypted fixture, edit/delete, 4 versions, "
          "interruption and lost ACK, append-only rollback, paused queue and zero provider calls")

    # No new room/message is required for the destination to contain user work.
    custom = root / "customized"
    with run_hub(sys.executable, hub, custom, log):
        asyncio.run(change_local_name(custom))
    stage(custom, raw, journal=True)
    with run_hub(sys.executable, hub, custom, log):
        assert (custom / ".pack-restore-error").read_text() == "occupied"
        assert not (custom / ".pack-restore-receipt").exists()
        with sqlite3.connect(custom / "pack.db") as db:
            assert db.execute("SELECT display_name FROM members WHERE name='owner'").fetchone() == ("Keep local name",)
    avatar = root / "customized-avatar"
    with run_hub(sys.executable, hub, avatar, log):
        expected = asyncio.run(change_local_avatar(avatar))
    stage(avatar, raw, journal=True)
    with run_hub(sys.executable, hub, avatar, log):
        assert (avatar / ".pack-restore-error").read_text() == "occupied"
        assert not (avatar / ".pack-restore-receipt").exists()
        with sqlite3.connect(avatar / "pack.db") as db:
            saved, = db.execute("SELECT avatar FROM members WHERE name='owner'").fetchone()
            assert json.loads(saved)["combo"] == expected
    print("PASS restore guard: changing only the owner name or only the avatar prevents replacement")


async def verify_staging_visibility(work, shared):
    """A second synthetic room member sees published media, never a pending upload."""
    config = settings(work)
    async with client(config["token"]) as dispatcher:
        peer = await call(dispatcher, "member_register", {"name": "fixture-viewer"})
    pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/lZkAAAAASUVORK5CYII="
    async with client(config["ownerToken"]) as owner:
        staged = await call(owner, "attachment_put", {
            "room": ROOM, "filename": "orphan.png", "mime": "image/png", "data_base64": pixel,
        })
        private_id = staged["attachment_id"]
        own = await call(owner, "attachment_list", {"room": ROOM})
        assert {x["id"] for x in own["attachments"]} == {shared, private_id}
        original = await call(owner, "attachment_get", {"attachment_id": private_id})
        assert original["data_base64"] == pixel
    async with client(peer["token"]) as viewer:
        visible = await call(viewer, "attachment_list", {"room": ROOM})
        assert [x["id"] for x in visible["attachments"]] == [shared]
        result = await call(viewer, "attachment_get", {"attachment_id": shared})
        assert result["mime"] == "image/jpeg" and result["data_base64"]
        try:
            await call(viewer, "attachment_get", {"attachment_id": private_id})
        except Exception as error:
            assert "no such attachment" in str(error), "unexpected rejection"
        else:
            raise AssertionError("peer could download an unbound upload")
    print("PASS attachment isolation: uploader-only orphan, published JPEG visible to room peer")


def verify_trial_presence(hub, work):
    # The Swift client runs against the already running *packaged* Hub.
    # A separate, independently provisioned owner is not a second credential
    # for this workspace, even when both trials use the same loopback port.
    assert settings(work)["ownerToken"] != settings(work.parent / "other-presence-owner")["ownerToken"]
    env = dict(os.environ, PACK_TEST_LOCAL_PRESENCE=str(work))
    subprocess.run(["swift", "test", "--package-path", str(Path(__file__).resolve().parent),
                    "--skip-build", "--filter", "HubPresenceTests.testPackagedHubPresence"],
                   env=env, check=True, timeout=120)
    assert (work / "presence-proof").read_bytes() == b"verified"
    assert not list(work.glob(".pack-presence-*"))
    assert not list((work.parent / "other-presence-owner").glob(".pack-presence-*"))

    # Deterministic server-side timing checks on the packaged module in a
    # separate scratch directory. No time-control endpoint on the live Hub.
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
    from unittest.mock import patch
    scratch = work.parent / "presence-time"
    scratch.mkdir(mode=0o700)
    module = runpy.run_path(str(hub / "workspace_presence.py"))
    workspace = uuid.uuid4().hex
    directory = module["Directory"](scratch, workspace, ("fixture",))
    key = Ed25519PrivateKey.generate()

    def request(action, ticket, now, consent=False):
        nonce = uuid.uuid4().hex
        packet = json.dumps({"action": action, "workspace": workspace, "nonce": nonce,
                             "target": "", "ticket": ticket, "key": key.public_key().public_bytes_raw().hex()})
        proof = key.sign(b"PackTrialPresenceRequest/v1|" + packet.encode()).hex()
        if consent:
            path = scratch / (".pack-presence-" + nonce)
            path.write_text(hashlib.sha256(packet.encode()).hexdigest())
            path.chmod(0o600)
        with patch.object(module["time"], "monotonic", return_value=now), \
                patch.object(module["time"], "time", return_value=now):
            result = directory.apply(packet, proof)
        return json.loads(base64.b64decode(result["payload"]))

    try:
        request("register", "", 1)
    except ValueError:
        pass
    else:
        raise AssertionError("enrolled without private workspace approval")
    registration = request("register", "", 2, consent=True)
    assert registration["devices"][0]["age"] == -1
    pulse = request("beat", registration["next"], 3)
    recent = request("read", pulse["next"], 47)
    assert 44000 <= recent["devices"][0]["age"] < 45000
    recent = request("read", recent["next"], 90)
    expired = request("read", recent["next"], 93)
    assert expired["devices"][0]["age"] == -1
    for tick in (92, 138):
        try:
            request("beat", expired["next"], tick)
        except ValueError:
            pass
        else:
            raise AssertionError("late or backwards-clock beat accepted")
    print("PASS trial presence clock: private consent required; 90s age unknown; delayed and regressing ticks denied")


def verify_chat_destination(work):
    """Exercise the real local transport and verify what room_post actually published."""
    env = dict(os.environ, PACK_TEST_CHAT_ROUTING=str(work))
    with sqlite3.connect(work / "pack.db") as db:
        before = db.execute("SELECT COALESCE(MAX(id), 0) FROM messages").fetchone()[0]
    subprocess.run(["swift", "test", "--package-path", str(Path(__file__).resolve().parent),
                    "--skip-build", "--filter", "ChatMediaTests.testPackagedAttachmentDestination"],
                   env=env, check=True, timeout=120)
    shared = int((work / "attachment-proof").read_text())
    with sqlite3.connect(work / "pack.db") as db:
        rows = db.execute("SELECT m.id, m.body, r.name FROM messages m JOIN rooms r ON r.id=m.room_id "
                          "WHERE m.id>? AND m.kind='chat' ORDER BY m.id", (before,)).fetchall()
        assert len(rows) == 1 and rows[0][1:] == ("share-proof", ROOM), "unexpected room broadcast"
        assert db.execute("SELECT id,message_id FROM attachments ORDER BY id").fetchall() == [
            (shared, rows[0][0])
        ], "unapproved source reached Hub, or approved image was not linked"
    asyncio.run(verify_staging_visibility(work, shared))
    print("PASS chat destination: local-only source, one confirmed image linked, no duplicate or retry post")


def main():
    kit = Path(sys.argv[1]).resolve(strict=True)
    hub = kit / "Hub"
    launcher = runpy.run_path(str(kit / "trial-launch.py"))
    run_hub = launcher["running_hub"]
    probe = runpy.run_path(str(Path(__file__).with_name("test-pack-keychain-probe.py")))
    with tempfile.TemporaryDirectory(prefix="pack-trial-zero-cost-") as directory:
        root = Path(directory)
        if probe["hosted"]():
            stage_app = root / "synthetic-keychain-probe"
            stage_app.mkdir(mode=0o700)
            # No trial workspace/Hub/profile exists. The diagnostic compiles
            # a temporary analogue; it never executes the delivered bundle.
            probe["run_synthetic_probe"](launcher["unpack_verified"](kit, stage_app))
        work = root / "trial workspace"
        log = root / "trial.log"
        # The CI invokes us using its isolated, same-version Hub Python. We
        # exercise the packaged Hub, not a historical regression fixture.
        handoff = root / "handoff-origin"
        with run_hub(sys.executable, hub, handoff, log):
            asyncio.run(reserve(handoff))
            handoff_team = asyncio.run(verify_selected_room(handoff))
            stopped = asyncio.run(verify_handoff_adapter(handoff, handoff_team))
        with run_hub(sys.executable, hub, handoff, log):
            asyncio.run(verify_handoff_adapter(handoff, handoff_team, earlier=stopped))
        print("PASS packaged handoff source: legacy read only, versioned actor/Hub hold, one new stop, no replay or restart grant")
        routing = root / "chat-destination"
        with run_hub(sys.executable, hub, root / "other-presence-owner", log):
            pass
        with run_hub(sys.executable, hub, routing, log):
            verify_trial_presence(hub, routing)
            verify_chat_destination(routing)
        with run_hub(sys.executable, hub, work, log):
            original = asyncio.run(reserve(work))
            team = asyncio.run(verify_selected_room(work))
        with run_hub(sys.executable, hub, work, log):
            asyncio.run(after_restart(work, original))
            asyncio.run(verify_selected_room(work, team))
        digest = seed(work, swift_fixture(root, "seed"))
        with run_hub(sys.executable, hub, work, log):
            raw = asyncio.run(export(work))
        journal_round_trip(root, hub, log, run_hub, work, raw, digest)
        uncertain_dispatch_copy(root, hub, log, run_hub)
        target = root / "clean"
        with run_hub(sys.executable, hub, target, log):
            own = settings(target)
        damaged = json.loads(raw)
        damaged["attachments"][digest] = base64.b64encode(b"corrupt").decode()
        stage(target, json.dumps(damaged).encode())
        with run_hub(sys.executable, hub, target, log):
            assert (target / ".pack-restore-error").read_text() == "invalid"
            assert not (target / ".pack-restore-receipt").exists()
        manual_source = root / "manual-source.json"
        # A pre-guard manual archive has no provenance marker. Import must
        # add one while preserving the stable operation IDs.
        manual = json.loads(raw)
        path = next(k for k in manual["agents"] if k.startswith("LongTasks/"))
        portable = json.loads(base64.b64decode(manual["agents"][path]))
        portable.pop("requiresDispatchAuthority")
        manual["agents"][path] = base64.b64encode(json.dumps(portable).encode()).decode()
        manual_source.write_bytes(json.dumps(manual).encode())
        manual_source.chmod(0o600)
        swift_fixture(root, "manual-stage")
        with run_hub(sys.executable, hub, target, log):
            receipt = json.loads((target / ".pack-restore-receipt").read_text())
            assert receipt["id"] == "c"*32 and receipt["drafts"] == {"trial-team": "manual draft"}
            assert "journalBody" not in receipt
            print("PASS manual and history recovery gate: shared pending-work guard, distinct validated receipt", flush=True)
            asyncio.run(reconnect(target))
            assert settings(target) == own and own != settings(work)
            assert (target / "attachments" / digest[:2] / (digest + ".png")).read_bytes() == b"test document"
            job = json.loads(next((target / "Agents/LongTasks").glob("*.json")).read_text())
            assert job["state"] == "paused" and "retry" not in job
            verify_imported_job(root, job)
            print("PASS restored dispatch guard: manual and history imports preserve origin IDs; no portable grant", flush=True)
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
