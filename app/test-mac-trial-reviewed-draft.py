#!/usr/bin/env python3
"""Synthetic, local-Hub acceptance for restoring an already reviewed room task.

The draft is checked in the actual restore receipt, not by opening Pack or the
system file picker. Historical review data is read through ordinary status and
a read-only assertion against the fixture database, not used as live approval.
No models, paid actions, real credentials, historical packages or remote calls.
"""
import asyncio
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import runpy
import socket
import sqlite3
import sys
import tempfile
import uuid

PRODUCT = "d7435f4fdb4fe846f047ab9c42197fe23f3c83d0"
ROOT = Path(__file__).resolve().parents[1]
ROOM = "fixture-review-room"
WORKER, CHECKER = "fixture-local-work", "fixture-local-review"
WORK_RESULT = "Synthetic scene checklist: two headings verified."
REVIEW_RESULT = "Synthetic review: the same checklist was read."
WORK_NOTE = "Fixture owner preserved the original checklist."
REVIEW_NOTE = "Fixture owner archived this completed review."
DRAFT = "Synthetic follow-up draft stays unsent after reopening."
HUB = "http://127.0.0.1:8794/mcp"
# Stage only the same owned source files bundled in the d743 trial's Hub. This
# fixture does not unpack a user package or import Python from external paths.
PINS = {
    "app/trial-launch.py": "bb715bc1fbe5e4b7ac4b45e033c35cb38162cfa9",
    "hub/hub.py": "947ecc8f1f836025d03f057d0b1afa1ab89debae",
    "hub/collaboration_policy.py": "f2f6d0fab29e469b2e37c0ddf2a4ab98feeec59f",
    "hub/collaboration_store.py": "b79f911e3683b77b3359f810bc0f00400bf84788",
    "hub/collaboration_task_adapter.py": "4d8b65c49e13194010617049c9dfc34191afbdc2",
    "hub/room_team.py": "81d3fb420a754aa31d2103f788bf085639002a86",
    "hub/workspace_snapshot.py": "2030c4f3ff8f131a68dfdd855717d6c9a5b8580b",
    "hub/workspace_presence.py": "047ee3fb568b9e763cbd167be69c3187bb1739bf",
    "hub/mac-trial.py": "f3ee4922d8f308173cd766492e4396dc658b4673",
}


class FixtureError(AssertionError):
    """Messages are fixed fixture diagnostics, never server text."""


class FixtureCallError(RuntimeError):
    """Carry only the fixed fixture tool name, not the transport response."""


def require(ok, reason):
    if not ok:
        raise FixtureError(reason)


def stage_runtime(root):
    hub = root / "pinned-hub"
    hub.mkdir(mode=0o700)
    for path, expected in PINS.items():
        source = ROOT / path
        original = source.read_bytes()
        digest = hashlib.sha1(f"blob {len(original)}\0".encode() + original).hexdigest()
        require(digest == expected, "source is not the frozen d743 Hub or test launcher")
        copy = (root if path.startswith("app/") else hub) / source.name
        with copy.open("xb") as f:
            f.write(original)
    (hub / "SOURCE-REVISION").write_text(PRODUCT + "\n", encoding="utf-8")
    runner = runpy.run_path(str(root / "trial-launch.py"))["running_hub"]
    return hub, runner


def config(workspace):
    result = json.loads((workspace / "config.json").read_text(encoding="utf-8"))
    require(result["hubUrl"] == HUB, "fixture Hub must be numeric loopback")
    return result


def client(token):
    from fastmcp import Client
    from fastmcp.client.transports import StreamableHttpTransport
    return Client(StreamableHttpTransport(HUB, headers={"Authorization": f"Bearer {token}"}))


async def call(active, tool, args):
    try:
        result = await active.call_tool(tool, args)
        data = result.structured_content
        if data is None:
            data = json.loads(result.content[0].text)
        require(isinstance(data, dict), "fixture tool result is not an object")
        return data
    except Exception:
        raise FixtureCallError(tool) from None


async def completed_batch(source):
    cfg = config(source)
    async with client(cfg["token"]) as dispatcher:
        registered = {}
        for name in (WORKER, CHECKER):
            # Plain local fixture members, not API profiles and no execution agent.
            row = await call(dispatcher, "member_register", {"name": name})
            registered[name] = row["token"]
    operation = uuid.uuid4().hex
    async with client(cfg["ownerToken"]) as owner:
        room = await call(owner, "room_team_create",
                          {"name": ROOM, "member_names": [WORKER, CHECKER], "operation_id": uuid.uuid4().hex})
        room_id = room["room_id"]
        scope = await call(owner, "room_team_launch_status", {"room_id": room_id, "operation_id": operation})
        require(scope["observed"] == "not_found", "there must be no previous fixture launch")
        scoped = {"expected_hub_id": scope["hub_id"], "expected_actor_id": scope["actor_id"]}
        created = await call(owner, "room_team_launch_v1", {
            "room_id": room_id, "operation_id": operation, **scoped,
            "title": "Fixture continuity", "brief": "Read the synthetic checklist.",
            "lanes": [{"member": WORKER, "work": "Record two checked headings."}],
            "reviewer": {"member": CHECKER, "work": "Read the original checklist."},
        })
        work, review = created["task_ids"]
        require(type(work) is int and type(review) is int and work != review, "fixture requires two distinct tasks")

    async with client(registered[WORKER]) as worker:
        claim = await call(worker, "task_claim", {"task_id": work})
        submitted = await call(worker, "task_complete",
                               {"task_id": work, "claim_token": claim["claim_token"], "result": WORK_RESULT})
        require(submitted["status"] == "review", "local authored result must await acceptance")
    async with client(cfg["token"]) as dispatcher:
        approved = await call(dispatcher, "task_review", {"task_id": work, "approve": True, "note": WORK_NOTE})
        require(approved["status"] == "done", "local fixture task must be accepted before exporting")

    async with client(registered[CHECKER]) as reviewer:
        claim = await call(reviewer, "task_claim", {"task_id": review})
        context = await call(reviewer, "task_team_context", {"task_id": review, "claim_token": claim["claim_token"]})
        inputs = context["review_inputs"]
        require(len(inputs) == 1 and inputs[0]["task_id"] == work and inputs[0]["excerpt"] == WORK_RESULT
                and inputs[0]["truncated"] is False, "review must read the original complete local text")
        submitted = await call(reviewer, "task_complete",
                               {"task_id": review, "claim_token": claim["claim_token"], "result": REVIEW_RESULT})
        require(submitted["status"] == "review", "local review must await acceptance")
    async with client(cfg["token"]) as dispatcher:
        approved = await call(dispatcher, "task_review",
                              {"task_id": review, "approve": True, "note": REVIEW_NOTE})
        require(approved["status"] == "done", "local fixture review must be accepted")
    async with client(cfg["ownerToken"]) as owner:
        frozen = await call(owner, "room_team_progress",
                            {"room_id": room_id, "task_id": review,
                             "expected_operation_id": operation, **scoped})
        require([r["task_id"] for r in frozen["batch"]] == [work, review]
                and frozen["batch"][0]["frozen_text"] == "same_text", "source review is not the original batch")
        require(frozen["progress"]["review_total"] == frozen["progress"]["review_ready"] == 1,
                "source review has no exact frozen input")
    # This is a permitted, explicitly requested export by the fixture dispatcher.
    # No claim, token, external identity or API reservation is delivered to B.
    ticket = uuid.uuid4().hex
    async with client(cfg["token"]) as dispatcher:
        response = await call(dispatcher, "workspace_export", {"ticket": ticket})
    path = source / (".pack-export-" + ticket)
    raw = path.read_bytes()
    require(response["ticket"] == ticket and response["bytes"] == len(raw) and len(raw) < 1024 * 1024,
            "fixture export did not match its own local ticket")
    require(cfg["token"].encode() not in raw and cfg["ownerToken"].encode() not in raw,
            "temporary source credentials are not portable")
    return room_id, work, review, raw


def check_portable(raw, room_id, work, review):
    doc = json.loads(raw)
    require(doc["schema"] == 1 and doc["agents"] == {} and doc["attachments"] == {},
            "fixture should contain no agents, keys or attachments")
    tables = doc["tables"]
    tasks = {r["id"]: r for r in tables["tasks"]}
    require(set(tasks) == {work, review}, "portable fixture is exactly one work task and one review")
    for tid, result, note in ((work, WORK_RESULT, WORK_NOTE), (review, REVIEW_RESULT, REVIEW_NOTE)):
        row = tasks[tid]
        require((row["room_id"], row["status"], row["result"], row["review_note"]) ==
                (room_id, "done", result, note), "portable record must remain legitimately completed")
    records = tables["room_team_review_inputs"]
    require(len(records) == 1 and records[0]["reviewer_task_id"] == review
            and records[0]["source_task_id"] == work, "one exact review record should be portable")
    frozen = records[0]["snapshot"]
    require(json.loads(frozen) == {"task_id": work, "title": tasks[work]["title"],
                                  "excerpt": WORK_RESULT, "truncated": False},
            "portable review evidence must describe the accepted source")
    require("room_team_operations" not in tables and "room_team_api_slots" not in tables
            and "runs" not in tables and not tables["collaboration_runs"],
            "an inert record is not portable dispatch authority")
    require(DRAFT.encode() not in raw, "local draft is not a posted Hub message")
    return frozen


def sqlite_view(workspace, work, review, *, source):
    db_url = (workspace / "pack.db").resolve(strict=True).as_uri() + "?mode=ro"
    with closing(sqlite3.connect(db_url, uri=True)) as db:
        db.execute("BEGIN")
        review_record = db.execute(
            "SELECT reviewer_task_id, source_task_id, snapshot FROM room_team_review_inputs"
        ).fetchall()
        tasks = db.execute("SELECT id, status, result, review_note, claim_token, lease_expires "
                           "FROM tasks ORDER BY id").fetchall()
        messages = db.execute("SELECT id, room_id, kind, body, task_id FROM messages ORDER BY id").fetchall()
        active = db.execute("SELECT COUNT(*) FROM tasks WHERE status <> 'done'").fetchone()[0]
        own_ops = db.execute("SELECT COUNT(*) FROM room_team_operations").fetchone()[0]
        provider_runs = db.execute("SELECT COUNT(*) FROM runs").fetchone()[0]
        api_slots = db.execute("SELECT COUNT(*) FROM room_team_api_slots").fetchone()[0]
        transfers = db.execute("SELECT COUNT(*) FROM task_transfers").fetchone()[0]
        require(not (active or provider_runs or api_slots or transfers), "fixture unexpectedly has work to run")
        require(len(tasks) == 2 and {r[0] for r in tasks} == {work, review} and
                all(row[4:] == (None, None) for row in tasks), "tasks must be completed without residual claims")
        require((own_ops > 0) if source else (own_ops == 0), "launch provenance belongs to source only")
        require(len(review_record) == 1 and review_record[0][:2] == (review, work),
                "database should retain just the original frozen relation")
        require(all(DRAFT not in (msg[3] or "") for msg in messages), "draft is still unsent")
        return (tuple(tasks), tuple(messages), tuple(review_record))


async def restored_view(destination, room_id, work, review):
    cfg = config(destination)
    async with client(cfg["ownerToken"]) as owner:
        rows = (await call(owner, "task_list", {"room": ROOM}))["tasks"]
        require([(r["id"], r["status"], r["review_note"]) for r in rows] ==
                [(work, "done", WORK_NOTE), (review, "done", REVIEW_NOTE)],
                "destination owner should see the original completed tasks, not a live queue")
        status = await call(owner, "room_team_progress", {"room_id": room_id, "task_id": review})
        progress = status["progress"]
        require(progress["status"] == "done" and progress["dispatch"] == "result_recorded"
                and progress["review_ready"] == progress["review_total"] == 1
                and "batch" not in status and "batch_scope" not in status,
                "destination may read historical single-task status, not a current batch approval")


def isolated_environment(home):
    keep = ("PATH", "RUNNER_TRACKING_ID")
    env = {k: os.environ[k] for k in keep if k in os.environ}
    env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), PYTHONDONTWRITEBYTECODE="1",
               NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")
    return env


def fixture():
    require(sys.platform == "linux" and sys.version_info[:2] == (3, 12) and os.environ.get("GITHUB_ACTIONS") == "true"
            and os.geteuid() != 0 and __debug__, "requires unprivileged Python 3.12 on disposable hosted Linux")
    require([name for _, name in socket.if_nameindex()] == ["lo"],
            "requires an isolated network namespace with only loopback")
    print("CHECK runtime: isolated Linux loopback and unprivileged Python 3.12")
    # Do not inherit an HTTP proxy for the numeric loopback client in this
    # disposable runner, or forward ambient credentials to the fixture Hub.
    os.environ["NO_PROXY"] = os.environ["no_proxy"] = "127.0.0.1"
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="pack-reviewed-draft-") as directory:
        root = Path(directory)
        home = root / "fixture-home"
        home.mkdir(mode=0o700)
        env = isolated_environment(home)
        hub, run_hub = stage_runtime(root)
        print("CHECK source pin: exact d743 launcher and eight Hub modules")
        source, destination, log = root / "source", root / "destination", root / "fixture.log"
        with run_hub(sys.executable, hub, source, log, environment=env):
            room_id, work, review, raw = asyncio.run(asyncio.wait_for(completed_batch(source), 45))
            frozen = check_portable(raw, room_id, work, review)
            before = sqlite_view(source, work, review, source=True)
            require(before[2][0][2] == frozen, "original database and export disagree about frozen evidence")
            old_identity = config(source)
        print("CHECK source A: ordinary completed work and review exported, one frozen input")
        with run_hub(sys.executable, hub, destination, log, environment=env):
            local_identity = config(destination)
            blank = (destination / "pack.db").resolve(strict=True).as_uri() + "?mode=ro"
            with closing(sqlite3.connect(blank, uri=True)) as db:
                require(db.execute("SELECT COUNT(*) FROM tasks").fetchone() == (0,)
                        and db.execute("SELECT COUNT(*) FROM room_team_review_inputs").fetchone() == (0,)
                        and not (destination / ".pack-restore-receipt").exists(),
                        "destination should be blank before the ordinary restore")
        require(local_identity["ownerToken"] != old_identity["ownerToken"]
                and local_identity["token"] != old_identity["token"], "destination must be a distinct local trial")
        print("CHECK blank destination B: independently initialized")
        request = {"id": uuid.uuid4().hex, "drafts": {ROOM: DRAFT}, "seen": {}, "room": ROOM}
        with (destination / ".pack-restore-request").open("xb") as output:
            output.write(json.dumps(request).encode("utf-8") + b"\n" + raw)
        # Reopen once after import. No visible read operation may schedule or repost.
        for phase in ("restore", "reopen"):
            with run_hub(sys.executable, hub, destination, log, environment=env):
                require(config(destination) == local_identity
                        and not (destination / ".pack-restore-request").exists()
                        and not (destination / ".pack-restore-error").exists(),
                        "restore should consume the request and preserve destination identity")
                receipt = json.loads((destination / ".pack-restore-receipt").read_text(encoding="utf-8"))
                require(receipt == request, "the ordinary room draft must be available as an inert receipt")
                asyncio.run(asyncio.wait_for(restored_view(destination, room_id, work, review), 20))
                require(sqlite_view(destination, work, review, source=False) == before,
                        "restore or status read changed task, chat history or frozen review evidence")
            print(f"CHECK destination {phase}: draft receipt unsent, immutable review, no live work")
        require(sqlite_view(source, work, review, source=True) == before,
                "reading the restored trial must not alter the originating record")
        print("CHECK source A: original task, chat and review unchanged")
        print("PASS reviewed draft restore fixture: original completed work and frozen review, "
              "unsent draft receipt, destination read-only progress without batch authorization, zero provider or new tasks")


if __name__ == "__main__":
    try:
        fixture()
    except FixtureCallError as error:
        raise SystemExit("PACK_REVIEWED_DRAFT_FAIL api:" + str(error)) from None
    except FixtureError as error:
        raise SystemExit("PACK_REVIEWED_DRAFT_FAIL invariant: " + str(error)) from None
    except (OSError, sqlite3.Error, TimeoutError, RuntimeError, ValueError) as error:
        kind = next(label for klass, label in (
            (TimeoutError, "timeout"), (OSError, "io"), (sqlite3.Error, "sqlite"),
            (RuntimeError, "hub-runtime"), (ValueError, "value"),
        ) if isinstance(error, klass))
        raise SystemExit("PACK_REVIEWED_DRAFT_FAIL " + kind) from None
    except Exception:
        # Never print a raw transport exception, temporary paths or the token.
        raise SystemExit("PACK_REVIEWED_DRAFT_FAIL api-or-unexpected") from None

