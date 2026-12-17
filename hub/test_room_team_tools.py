#!/usr/bin/env python3
"""Exercise selected rooms, parallel work, account handoff and delegated subrooms."""
import asyncio
import base64
import json
import os
import sqlite3
import tempfile
import time
import uuid
from contextlib import closing, contextmanager
from pathlib import Path
from unittest.mock import patch

import hub
import room_team
import workspace_snapshot
from test_collaboration_tools import call, start_hub


def op():
    return uuid.uuid4().hex


def confirmed(value):
    assert "error" not in value, value
    return value


def denied(value):
    assert "error" in value, value


def check_frozen_comparison():
    """A re-submission need not mean the old review covered the current text."""
    with sqlite3.connect(":memory:") as db:
        db.row_factory = sqlite3.Row
        db.execute("CREATE TABLE tasks(id INTEGER,room_id INTEGER,title TEXT,result TEXT)")
        db.execute("INSERT INTO tasks VALUES(11,23,'复核 A','')")
        db.commit()

        def compare(original, current, status="review", **overrides):
            db.execute("UPDATE tasks SET result=?", (current,))
            snapshot = dict(task_id=11, title="复核 A", excerpt=original[:1000], truncated=len(original) > 1000)
            snapshot.update(overrides)
            before = db.total_changes
            value = room_team._frozen_text_state(db, 23, 11, status, json.dumps(snapshot, ensure_ascii=False))
            assert before == db.total_changes
            return value

        assert compare("A", "A") == "same_text"
        assert compare("", "") == "same_text"
        assert compare("A", "A", status="open") == "not_delivered"
        assert compare("A", "A", title="复核 B") == "changed"
        assert compare("A\0B", "A\0C", status="done") == "changed"
        assert compare("A", "A", task_id=12) == "unknown"
        assert compare("A", "A", truncated=True) == "unknown"
        assert compare("A", "A", truncated=0) == "unknown"
        for damaged in [None, "not json", "{}", "[" * 2000 + "]" * 2000]:
            assert room_team._frozen_text_state(db, 23, 11, "review", damaged) == "unknown"
        prefix = "🎬" * 1000
        assert compare(prefix, prefix) == "same_text"
        assert compare(prefix, prefix + "A") == "changed"
        assert compare(prefix + "A", prefix) == "changed"
        assert compare(prefix + "A", prefix + "B") == "excerpt_only"
        assert compare(prefix + "A", "🎥" + prefix) == "changed"
        assert compare(prefix + "A", prefix + "A") == "excerpt_only"
    print("PASS frozen review: exact text, changed title or result, UTF-8 truncation, invalid snapshots, no writes")


def check_reviewed_workspace_import():
    """A portable import preserves finished review data, not a live queue."""
    @contextmanager
    def fixture_db(path, extra_members=()):
        path.mkdir(mode=0o700)
        with patch.multiple(hub, BASE=str(path), DB_PATH=str(path / "pack.db"),
                            ATTACH_DIR=str(path / "attachments")):
            hub.init()
            with closing(hub.db()) as db:
                with db:
                    db.executemany(
                        "INSERT INTO members(name,role,token_hash,created_at) VALUES(?,'member',?,0)",
                        [(name, f"fixture-only-{path.name}-{name}") for name in ("owner", *extra_members)],
                    )
                yield db

    result = "Two checklist headings verified."
    review_result = "Read the original checklist."
    note = "Closed by the fixture owner."
    review_rows = "SELECT reviewer_task_id,source_task_id,snapshot FROM room_team_review_inputs"

    with tempfile.TemporaryDirectory(prefix="pack-reviewed-import-") as base:
        source, destination = Path(base) / "source", Path(base) / "destination"
        with fixture_db(source, ("reviewed-worker", "reviewed-checker")) as db:
            members = [dict(row) for row in db.execute("SELECT id FROM members WHERE id > 2 ORDER BY id")]
            with db:
                room = room_team.create(db, "reviewed-work", members, now=1)
                work, reviewer = room_team.insert_lanes(
                    db, room_id=room, actor_id=2, title="Checklist", brief="Verify two headings",
                    plan=[(members[0], result, []), (members[1], review_result, [])], now=1, review=True,
                )
                # Seed accepted historical rows; the room code freezes the actual source result.
                db.execute("UPDATE tasks SET status='review',result=?,attempts=1 WHERE id=?", (result, work))
                room_team.release_ready_reviews(db, work, now=2)
                db.executemany("UPDATE tasks SET status='done',result=?,review_note=?,attempts=1 WHERE id=?",
                               [(result, note, work), (review_result, note, reviewer)])
            document = json.loads(workspace_snapshot.snapshot(source, hub))
            original, = map(tuple, db.execute(review_rows))
            assert original[:2] == (reviewer, work)
            title = db.execute("SELECT title FROM tasks WHERE id=?", (work,)).fetchone()[0]
            assert json.loads(original[2]) == dict(task_id=work, title=title, excerpt=result, truncated=False)
            assert document["schema"] == 1 and not document["agents"] and not document["attachments"]
            assert document["tables"]["room_team_review_inputs"] == [
                dict(reviewer_task_id=reviewer, source_task_id=work, snapshot=original[2])
            ]
        with fixture_db(destination) as db:
            with db:
                workspace_snapshot.import_tables(db, document["tables"])
            tasks = db.execute(
                "SELECT id,status,result,review_note,claim_token,lease_expires FROM tasks ORDER BY id"
            )
            assert list(map(tuple, tasks)) == [
                (work, "done", result, note, None, None),
                (reviewer, "done", review_result, note, None, None),
            ]
            assert list(map(tuple, db.execute(review_rows))) == [original]
            progress = room_team.progress(db, room, reviewer, now=3)["progress"]
            assert progress["status"] == "done" and progress["dispatch"] == "result_recorded"
            assert progress["review_total"] == progress["review_ready"] == 1
            for table in ("runs", "room_team_operations", "room_team_api_slots", "collaboration_runs", "task_transfers"):
                assert db.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] == 0
    print("PASS portable workspace import: one frozen review, completed tasks and no live work")


async def check_attachment_lifecycle(send):
    """Two chat posts share the bytes, but each has its own publication."""
    room = "pack-main"
    pixel = ("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/"
             "x8AAwMCAO+/lZkAAAAASUVORK5CYII=")

    async def publish(name):
        upload = confirmed(await send("owner", "attachment_put", room=room, filename=name,
                                      mime="image/png", data_base64=pixel))
        aid = upload["attachment_id"]
        post = confirmed(await send("owner", "room_post", room=room, body=name,
                                    attachment_ids=json.dumps([aid])))
        return post["message_id"], aid, upload["sha256"]

    first, old_id, digest = await publish("first.png")
    second, live_id, same_digest = await publish("second.png")
    assert first != second and old_id != live_id and digest == same_digest
    path = Path(hub._attach_path(digest, "image/png"))

    async def check_peer(deleted):
        for tool in ("room_read_new", "inbox_pull"):
            response = confirmed(await send("muse-a", tool, room=room, since_id=first - 1))
            messages = {row["id"]: row for row in response["messages"]}
            assert messages[first]["deleted"] == deleted
            assert [a["id"] for a in messages[first]["attachments"]] == ([] if deleted else [old_id])
            assert [a["id"] for a in messages[second]["attachments"]] == [live_id]
        visible = confirmed(await send("muse-a", "attachment_list", room=room))
        assert [a["id"] for a in visible["attachments"]] == ([live_id] if deleted else [old_id, live_id])
        scoped = confirmed(await send("muse-a", "attachment_list", room=room, message_id=first))
        assert [a["id"] for a in scoped["attachments"]] == ([] if deleted else [old_id])
        original = await send("muse-a", "attachment_get", attachment_id=old_id)
        if deleted:
            assert "no such attachment" in original.get("error", ""), original
        else:
            assert confirmed(original)["data_base64"] == pixel
        live = confirmed(await send("muse-a", "attachment_get", attachment_id=live_id))
        assert live["data_base64"] == pixel

    await check_peer(False)
    confirmed(await send("owner", "message_delete", message_id=first))
    await check_peer(True)
    confirmed(await send("owner", "message_delete", message_id=second))
    assert not confirmed(await send("muse-a", "attachment_list", room=room))["attachments"]
    assert path.read_bytes() == base64.b64decode(pixel)
    with sqlite3.connect(hub.DB_PATH) as db:
        rows = db.execute("SELECT id, message_id FROM attachments WHERE id IN (?, ?) ORDER BY id",
                          (old_id, live_id)).fetchall()
        assert rows == [(old_id, first), (live_id, second)]
    print("PASS chat attachment lifecycle: deleted links hidden, independent live reference and bytes preserved")


async def scenario(port, dispatcher):
    async def register(name, provider="", profile=""):
        return confirmed(await call(port, dispatcher, "member_register",
                                    {"name": name, "provider": provider, "profile": profile}))["token"]

    tokens = {
        "owner": await register("owner"),
        "muse-a": await register("muse-a", "muse"),
        "muse-b": await register("muse-b", "muse"),
        "muse-c": await register("muse-c", "muse"),
        "other-ai": await register("other-ai", "other-provider"),
        "pack-agent-openai-fixture": await register("pack-agent-openai-fixture", profile="Pack API Agent · openai"),
        "pack-agent-gemini-fixture": await register("pack-agent-gemini-fixture", profile="Pack API Agent · gemini-api"),
        "outsider": await register("outsider", "muse"),
    }

    async def send(actor, tool_name, **args):
        return await call(port, dispatcher if actor == "dispatcher" else tokens[actor], tool_name, args)

    await check_attachment_lifecycle(send)

    async def quota(member, percent):
        confirmed(await send(member, "heartbeat"))
        confirmed(await send("dispatcher", "member_quota_set", member_name=member, week_used_pct=percent))

    root = {"name": "selected-room", "member_names": [
        "muse-a", "muse-b", "muse-c", "other-ai", "pack-agent-openai-fixture", "pack-agent-gemini-fixture"
    ], "operation_id": op()}
    created = confirmed(await send("owner", "room_team_create", **root))
    room_id = created["room_id"]
    repeated = confirmed(await send("owner", "room_team_create", **root))
    assert repeated["room_id"] == room_id and repeated["replayed"], repeated
    denied(await send("owner", "room_team_create", **{**root, "name": "changed-room"}))
    denied(await send("muse-a", "room_team_create", **{**root, "operation_id": op()}))
    roster = confirmed(await send("muse-a", "room_team_get", room=root["name"]))
    assert roster["scoped"] and len(roster["members"]) == 6
    assert sum(m["local_api"] for m in roster["members"]) == 2
    denied(await send("outsider", "room_team_get", room=root["name"]))
    outsider_rooms = confirmed(await send("outsider", "room_list"))["rooms"]
    assert [room["name"] for room in outsider_rooms] == ["pack-main"], outsider_rooms

    source = confirmed(await send("owner", "room_post", room=root["name"], body="Restricted room brief"))
    confirmed(await send("dispatcher", "room_summary_set", room=root["name"],
                         summary='{"decided":["Room-only decision"]}'))
    confirmed(await send("dispatcher", "memory_write", scope="room-shared", key="",
                         text="Global legacy memory must not be copied into the team context"))
    denied(await send("outsider", "room_read_new", room=root["name"]))
    denied(await send("outsider", "room_summary_get", room=root["name"]))
    denied(await send("outsider", "inbox_pull", room=root["name"]))
    denied(await send("outsider", "room_post", room=root["name"], body="Not a roster member"))
    legacy = confirmed(await send("outsider", "room_read_new", room="pack-main"))
    assert isinstance(legacy["messages"], list)

    denied(await send("dispatcher", "task_create", room=root["name"], title="outside roster",
                      body="input", assignee_name="outsider"))
    invalid = {"room_id": room_id, "title": "Invalid plan", "brief": "Prepare results",
               "operation_id": op(), "lanes": [{"member": "muse-a", "work": "Review", "backups": ["outsider"]}]}
    denied(await send("owner", "room_team_launch", **invalid))
    denied(await send("owner", "room_team_launch", **{**invalid, "lanes": [
        {"member": "pack-agent-openai-fixture", "work": "Use the approved local route"}
    ]}))
    team = {"room_id": room_id, "title": "Different AIs in parallel", "brief": "Inspect both workstreams",
            "operation_id": op(), "delegate": True, "lanes": [
                {"member": "muse-a", "work": "Analyze data", "backups": ["other-ai", "muse-b"]},
                {"member": "muse-c", "work": "Review requirements independently"},
            ]}
    first = confirmed(await send("owner", "room_team_launch", **team))
    task_a, task_other = first["task_ids"]
    same = confirmed(await send("owner", "room_team_launch", **team))
    assert same["task_ids"] == [task_a, task_other] and same["replayed"]
    hidden = confirmed(await send("outsider", "task_list", room=root["name"]))["tasks"]
    assert not hidden, hidden
    denied(await send("outsider", "task_claim", task_id=task_a))
    denied(await send("muse-b", "task_claim", task_id=task_a))
    claim_a, claim_other = map(confirmed, await asyncio.gather(
        send("muse-a", "task_claim", task_id=task_a),
        send("muse-c", "task_claim", task_id=task_other),
    ))
    token_a, token_other = claim_a["claim_token"], claim_other["claim_token"]
    await quota("muse-a", 100)
    await quota("muse-b", 50)
    await quota("muse-c", 3)
    await quota("other-ai", 40)
    await quota("outsider", 0)
    saved = confirmed(await send("muse-a", "task_team_checkpoint", task_id=task_a,
                                 claim_token=token_a, body="Part one complete; continue part two.",
                                 expected_revision=0))
    assert saved["revision"] == 1
    denied(await send("muse-a", "task_team_checkpoint", task_id=task_a,
                      claim_token=token_a, body="Conflicting save", expected_revision=0))
    handoff = confirmed(await send("muse-a", "task_block", task_id=task_a, claim_token=token_a,
                                   reason="Confirmed prior to send", fail_class="quota", verified_not_sent=True))
    assert handoff["relayed_to"] == "other-ai", handoff
    denied(await send("muse-c", "task_accept_transfer", task_id=task_a))
    denied(await send("muse-a", "task_team_context", task_id=task_a, claim_token=token_a))
    token_b = confirmed(await send("other-ai", "task_accept_transfer", task_id=task_a))["claim_token"]
    context = confirmed(await send("other-ai", "task_team_context", task_id=task_a, claim_token=token_b))
    assert context["checkpoint"]["body"] == saved["body"]
    assert context["summary"]["decided"] == ["Room-only decision"]
    assert "Global legacy memory" not in str(context)
    assert context["may_delegate"] and "outsider" not in context["allowed_team"], context

    proposed = {"task_id": task_a, "claim_token": token_b, "name": "private-subteam", "title": "Evidence review",
                "brief": "Verify this specific source", "operation_id": op(),
                "lanes": [{"member": "muse-c", "work": "Review the source evidence"}]}
    denied(await send("other-ai", "task_team_child_create", **{**proposed, "lanes": [
        {"member": "outsider", "work": "Outside the authorized roster"}
    ]}))
    denied(await send("muse-a", "task_team_child_create", **{**proposed, "task_id": task_other,
                      "operation_id": op(), "claim_token": token_other}))
    child = confirmed(await send("other-ai", "task_team_child_create", **proposed))
    assert confirmed(await send("other-ai", "task_team_child_create", **proposed))["task_ids"] == child["task_ids"]
    denied(await send("other-ai", "task_team_child_create", **{**proposed, "name": "second-child", "operation_id": op()}))
    denied(await send("muse-a", "room_read_new", room=proposed["name"]))
    child_id = child["task_ids"][0]
    token_child = confirmed(await send("muse-c", "task_claim", task_id=child_id))["claim_token"]
    denied(await send("muse-c", "task_team_child_create", **{**proposed, "task_id": child_id,
                      "operation_id": op(), "claim_token": token_child}))
    confirmed(await send("muse-c", "task_complete", task_id=task_other,
                         claim_token=token_other, result="Independent findings"))
    confirmed(await send("muse-c", "run_start", task_id=child_id, claim_token=token_child))
    confirmed(await send("muse-c", "task_complete", task_id=child_id,
                         claim_token=token_child, result="Evidence verified"))
    denied(await send("muse-c", "task_complete", task_id=child_id, claim_token=token_child,
                      result="Duplicate result"))
    reports = confirmed(await send("owner", "room_read_new", room=root["name"]))["messages"]
    returns = [m for m in reports if "Evidence verified" in m["body"]]
    assert len(returns) == 1 and returns[0]["task_id"] == task_a, reports

    confirmed(await send("other-ai", "run_start", task_id=task_a, claim_token=token_b))
    await quota("other-ai", 100)
    denied(await send("other-ai", "task_block", task_id=task_a, claim_token=token_b,
                      reason="Too late for pre-dispatch handoff", fail_class="quota", verified_not_sent=True))
    with sqlite3.connect(hub.DB_PATH) as db:
        db.execute("UPDATE tasks SET lease_expires=? WHERE id=?", (time.time() - 10, task_a))
    hub.sweep_once()
    jobs = confirmed(await send("owner", "task_list", room=root["name"]))["tasks"]
    by_id = {j["id"]: j for j in jobs}
    assert by_id[task_a]["status"] == "blocked" and by_id[task_a]["fail_class"] == "unknown", by_id[task_a]
    assert by_id[task_a]["assignee"] == "other-ai" and by_id[task_other]["result"] == "Independent findings"


    joined = confirmed(await send("owner", "room_team_launch", room_id=room_id, title="Parallel accounts and review",
                                  operation_id=op(), brief="Compare two independent passes",
                                  lanes=[{"member": "muse-a", "work": "First pass"},
                                         {"member": "muse-b", "work": "Second pass"}],
                                  reviewer={"member": "other-ai", "work": "Reconcile both passes"}))
    work_a, work_b, review_id = joined["task_ids"]
    denied(await send("other-ai", "task_claim", task_id=review_id))
    denied(await send("dispatcher", "task_release", task_id=review_id))
    first_a, first_b = map(confirmed, await asyncio.gather(
        send("muse-a", "task_claim", task_id=work_a), send("muse-b", "task_claim", task_id=work_b)))
    confirmed(await send("muse-a", "task_complete", task_id=work_a,
                         claim_token=first_a["claim_token"], result="Independent evidence A"))
    denied(await send("other-ai", "task_claim", task_id=review_id))
    confirmed(await send("muse-b", "task_complete", task_id=work_b,
                         claim_token=first_b["claim_token"], result="Independent evidence B"))
    review = confirmed(await send("other-ai", "task_claim", task_id=review_id))
    inputs = confirmed(await send("other-ai", "task_team_context", task_id=review_id,
                                  claim_token=review["claim_token"]))["review_inputs"]
    assert [item["task_id"] for item in inputs] == [work_a, work_b], inputs
    assert [item["excerpt"] for item in inputs] == ["Independent evidence A", "Independent evidence B"]

    openai = "pack-agent-openai-fixture"
    gemini = "pack-agent-gemini-fixture"
    operation = op()
    mixed = dict(room_id=room_id, title="Mixed team", operation_id=operation, brief="Inspect this record",
                 lanes=[{"member": "muse-a", "work": "Inspect", "backups": [openai, gemini]},
                        {"member": "muse-c", "work": "Independent evidence"}],
                 api_members=[openai, gemini])
    denied(await send("owner", "room_team_launch", **{**mixed, "api_members": [openai]}))
    plan = confirmed(await send("owner", "room_team_launch", **mixed))
    task, independent = plan["task_ids"]
    assert confirmed(await send("owner", "room_team_launch", **mixed))["task_ids"] == [task, independent]
    poll = dict(operation_id=operation, task_id=task, room_id=room_id)
    denied(await send("outsider", "task_team_api_poll", **poll))
    denied(await send(openai, "task_team_api_poll", **{**poll, "task_id": independent}))
    denied(await send(openai, "task_team_api_poll", **{**poll, "operation_id": op()}))
    assert confirmed(await send(gemini, "task_team_api_poll", **poll))["action"] == "wait"
    original = confirmed(await send("muse-a", "task_claim", task_id=task))["claim_token"]
    confirmed(await send("muse-a", "task_team_checkpoint", task_id=task, claim_token=original,
                         expected_revision=0, body="A finished. Continue at B."))
    await quota("muse-a", 100)
    handed = confirmed(await send("muse-a", "task_block", task_id=task, claim_token=original,
                                  reason="Quota", fail_class="quota", verified_not_sent=True))
    assert handed["relayed_to"] == openai, handed
    assert confirmed(await send(openai, "task_team_api_poll", **poll))["action"] == "accept"
    key = confirmed(await send(openai, "task_accept_transfer", task_id=task))["claim_token"]
    refusal = dict(task_id=task, claim_token=key, fail_class="quota", reason="Explicit rejection",
                   api_quota_rejection="insufficient_quota")
    denied(await send(openai, "task_block", **refusal))
    confirmed(await send(openai, "run_start", task_id=task, claim_token=key))
    denied(await send(openai, "run_start", task_id=task, claim_token=key))
    denied(await send(openai, "task_block", **{**refusal, "api_quota_rejection": "daily_quota"}))
    next_ai = confirmed(await send(openai, "task_block", **refusal))
    assert next_ai["relayed_to"] == gemini and not next_ai["quota_marked_exhausted"], next_ai
    denied(await send(openai, "task_block", **refusal))
    assert confirmed(await send(gemini, "task_team_api_poll", **poll))["action"] == "accept"
    final_key = confirmed(await send(gemini, "task_accept_transfer", task_id=task))["claim_token"]
    context = confirmed(await send(gemini, "task_team_context", task_id=task, claim_token=final_key))
    assert context["checkpoint"]["body"] == "A finished. Continue at B."
    assert context["transferred_memory"] == ""
    assert context["local_api_slot"] == {
        "operation_id": operation, "task_id": task,
        "member_id": next(m["id"] for m in roster["members"] if m["name"] == gemini),
    }
    assert context["summary"]["decided"] == ["Room-only decision"] and "Global legacy" not in str(context)
    confirmed(await send(gemini, "run_start", task_id=task, claim_token=final_key))
    confirmed(await send(gemini, "task_complete", task_id=task, claim_token=final_key, result="B done"))
    assert confirmed(await send(openai, "task_team_api_poll", **poll))["action"] == "stop"
    assert confirmed(await send(gemini, "task_team_api_poll", **poll))["action"] == "stop"

    api_op = op()
    direct = confirmed(await send("owner", "room_team_launch", room_id=room_id, operation_id=api_op,
                                  title="API primary", brief="Two roles", api_members=[openai, gemini],
                                  lanes=[{"member": openai, "work": "Check"}],
                                  reviewer={"member": gemini, "work": "Review"}))
    direct_id, review_id = direct["task_ids"]
    async def action(name, task_id):
        return confirmed(await send(name, "task_team_api_poll", room_id=room_id,
                                    task_id=task_id, operation_id=api_op))["action"]

    assert await action(openai, direct_id) == "claim"
    assert await action(gemini, review_id) == "wait"
    key = confirmed(await send(openai, "task_claim", task_id=direct_id))["claim_token"]
    confirmed(await send(openai, "run_start", task_id=direct_id, claim_token=key))
    confirmed(await send(openai, "task_complete", task_id=direct_id, claim_token=key, result="Checked"))
    assert await action(gemini, review_id) == "claim"
    with sqlite3.connect(hub.DB_PATH) as db:
        db.execute("UPDATE room_team_api_slots SET expires_at=? WHERE task_id=?", (time.time() - 1, review_id))
    denied(await send(gemini, "task_claim", task_id=review_id))
    hub.sweep_once()
    assert await action(gemini, review_id) == "stop"
    with sqlite3.connect(hub.DB_PATH) as db:
        assert db.execute("SELECT status FROM tasks WHERE id=?", (review_id,)).fetchone()[0] == "blocked"
    print("PASS scoped API primary, review, Muse to OpenAI to Gemini checkpoint transfer and dispatch fence")

    # A pre-upgrade Hub could have both a live API slot and a transferred
    # origin, even with an already-claimed task. Neither slot can be renewed,
    # claimed or consumed on the new Hub, including after a lost receipt.
    legacy_id = op()
    legacy = confirmed(await send("dispatcher", "room_team_launch", room_id=room_id, operation_id=legacy_id,
                                  title="Stale positions", brief="Two slots", api_members=[openai, gemini],
                                  lanes=[{"member": openai, "work": "A"}, {"member": gemini, "work": "B"}]))
    held, idle = legacy["task_ids"]
    old_key = confirmed(await send(openai, "task_claim", task_id=held))["claim_token"]
    with sqlite3.connect(hub.DB_PATH) as db:
        db.executemany("INSERT INTO room_team_origin VALUES(?,?)", [(held, "Another Mac"), (idle, "")])
        initial = db.execute("SELECT * FROM room_team_api_slots WHERE operation_id=? ORDER BY task_id",
                             (legacy_id,)).fetchall()
        assert len(initial) == 2 and all(row[-1] is None for row in initial)
    for member, task_id in ((openai, held), (gemini, idle)):
        stopped = confirmed(await send(member, "task_team_api_poll", room_id=room_id,
                                       operation_id=legacy_id, task_id=task_id))
        assert stopped["action"] == "stop"
    denied(await send(gemini, "task_claim", task_id=idle))
    old_context = confirmed(await send(openai, "task_team_context", task_id=held, claim_token=old_key))
    assert old_context.get("local_api_slot") is None and old_context["transferred_memory"] == "Another Mac"
    for _ in range(2):
        denied(await send(openai, "run_start", task_id=held, claim_token=old_key))
    with sqlite3.connect(hub.DB_PATH) as db:
        assert not db.execute("SELECT 1 FROM runs WHERE task_id IN (?,?)", (held, idle)).fetchone()
        assert db.execute("SELECT * FROM room_team_api_slots WHERE operation_id=? ORDER BY task_id",
                          (legacy_id,)).fetchall() == initial
    print("PASS stale Mac handoff API slots stopped before renewal, claim or repeated run_start")

    move_plan = confirmed(await send("dispatcher", "room_team_launch", room_id=room_id,
                                     title="Across Macs", brief="Keep this goal", operation_id=op(),
                                     lanes=[{"member": "muse-a", "work": "A"},
                                            {"member": "muse-b", "work": "B"}],
                                     reviewer={"member": "muse-c", "work": "Review"}))
    finished, remaining, waiting = move_plan["task_ids"]
    move = dict(room_id=room_id, task_id=remaining, recipient="a" * 64)
    denied(await send("outsider", "room_team_move", **move))
    denied(await send("owner", "room_team_move", **move))
    async def stop_handoff(preview, caller="dispatcher"):
        scope = preview["handoff"]
        return await send(caller, "room_team_move_v1", **move, confirm=preview["digest"],
                          expected_instance=scope["instance"], expected_actor=scope["actor"])

    before = confirmed(await send("dispatcher", "room_team_move", **move))
    assert not before["moved"] and not before["handoff"]["fresh_stop"] and len(before["snapshot"]["items"]) == 3
    denied(await stop_handoff(before, "owner"))
    denied(await stop_handoff(before, "outsider"))
    denied(await send("dispatcher", "room_team_move", **move, confirm=before["digest"]))  # legacy is read-only
    akey = confirmed(await send("muse-a", "task_claim", task_id=finished))["claim_token"]
    denied(await stop_handoff(before))
    confirmed(await send("muse-a", "task_complete", task_id=finished, claim_token=akey, result="Accepted evidence"))
    denied(await send("dispatcher", "room_team_move", **move))
    confirmed(await send("dispatcher", "task_review", task_id=finished, approve=True))
    bkey = confirmed(await send("muse-b", "task_claim", task_id=remaining))["claim_token"]
    confirmed(await send("muse-b", "task_team_checkpoint", task_id=remaining, claim_token=bkey,
                         expected_revision=0, body="Resume at section 4"))
    await quota("muse-b", 100)
    confirmed(await send("muse-b", "task_block", task_id=remaining, claim_token=bkey, reason="quota",
                         fail_class="quota", verified_not_sent=True))
    denied(await stop_handoff(before))
    preview = confirmed(await send("dispatcher", "room_team_move", **move))
    batch = preview["snapshot"]
    assert len(batch["items"]) == 2 and batch["items"][1]["review"]
    assert batch["items"][0]["checkpoint"] == "Resume at section 4"
    assert "Accepted evidence" in batch["memory"] and "Room-only decision" in batch["memory"]
    assert "Global legacy" not in str(batch) and bkey not in str(batch)
    committed = confirmed(await stop_handoff(preview))
    assert committed["moved"] and committed["snapshot"] == batch and committed["handoff"]["fresh_stop"]
    replay = confirmed(await stop_handoff(preview))
    readonly = confirmed(await send("dispatcher", "room_team_move", **move))
    assert replay == readonly == {**committed, "handoff": {**committed["handoff"], "fresh_stop": False}}
    print("PASS handoff stop contract: legacy readonly, original guarded stop, replay yields no fresh upload proof")
    denied(await send("dispatcher", "room_team_move", **{**move, "recipient": "b" * 64}))
    denied(await send("dispatcher", "task_release", task_id=remaining))
    denied(await send("muse-c", "task_claim", task_id=waiting))
    target_room = confirmed(await send("dispatcher", "room_team_create", name="destination",
                                       member_names=["other-ai", "muse-c"], operation_id=op()))
    resume = {"room_id": target_room["room_id"], "title": batch["title"], "brief": batch["brief"],
              "operation_id": batch["id"], "lanes": [{"member": "other-ai", "work": batch["items"][0]["work"]}],
              "reviewer": {"member": "muse-c", "work": "Review"},
              "resume": {"memory": batch["memory"], "checkpoints": [i["checkpoint"] for i in batch["items"]]}}
    # Use the genuine transfer payload in a valid room with an API member,
    # bypassing the App and its confirmation UI. Even repeated attempts must
    # leave the operation available for a non-API handoff, with no side effects.
    def team_counts():
        with sqlite3.connect(hub.DB_PATH) as db:
            return tuple(db.execute("SELECT COUNT(*) FROM " + table).fetchone()[0] for table in (
                "tasks", "room_team_lanes", "room_team_operations", "room_team_origin", "room_team_api_slots", "runs"))

    original_counts = team_counts()
    for primary, backups, reviewer in ((openai, [], "muse-c"), ("other-ai", [openai], "muse-c"),
                                       ("other-ai", [], openai)):
        paid = {**resume, "room_id": room_id,
                "lanes": [{"member": primary, "work": batch["items"][0]["work"], "backups": backups}],
                "reviewer": {"member": reviewer, "work": "Review"}, "api_members": [openai]}
        for _ in range(2):
            refusal = await send("dispatcher", "room_team_launch", **paid)
            assert "跨 Mac" in refusal.get("error", ""), refusal
        denied(await send("dispatcher", "room_team_launch", **{**paid, "api_members": []}))
        del paid["api_members"]
        denied(await send("dispatcher", "room_team_launch", **paid))
        assert team_counts() == original_counts
    print("PASS Mac handoff blocks API primary, standby and review without creating tasks or slots")
    denied(await send("dispatcher", "room_team_launch", **{**resume, "resume": {"memory": "x", "checkpoints": []}}))
    new_plan = confirmed(await send("dispatcher", "room_team_launch", **resume))
    assert confirmed(await send("dispatcher", "room_team_launch", **resume))["replayed"]
    denied(await send("dispatcher", "room_team_launch", **{**resume, "title": "different"}))
    moved_task = new_plan["task_ids"][0]
    new_key = confirmed(await send("other-ai", "task_claim", task_id=moved_task))["claim_token"]
    context = confirmed(await send("other-ai", "task_team_context", task_id=moved_task, claim_token=new_key))
    assert context["checkpoint"]["body"] == "Resume at section 4"
    assert "Accepted evidence" in context["transferred_memory"] and context.get("local_api_slot") is None
    assert "Room-only decision" in context["transferred_memory"] and context["summary"]["decided"] == []
    print("PASS Mac handoff preview, atomic stop, same-device recovery, replay and scoped task history")

    # The same room admits a multi-provider official API plan through the
    # existing signed, budgeted client path.
    registration = {"room": root["name"], "source_message_id": source["message_id"], "mode": "compare",
                    "leader_name": "pack-agent-openai-fixture", "worker_names": ["pack-agent-gemini-fixture"],
                    "max_calls": 3}
    denied(await send("owner", "collaboration_run_create", **{**registration, "worker_names": ["outsider"]}))
    api = confirmed(await send("owner", "collaboration_run_create", **registration))
    assert len(api["run"]["steps"]) == 3, api
    assert len({step["member_id"] for step in api["run"]["steps"]}) == 2
    denied(await send("outsider", "collaboration_run_get", run_id=api["run"]["id"]))
    print("PASS selected room, multi-AI lanes, cross-provider quota handoff, scoped checkpoint, one child return and API roster")


if __name__ == "__main__":
    check_frozen_comparison()
    check_reviewed_workspace_import()
    with tempfile.TemporaryDirectory(prefix="pack-room-teams-") as base:
        hub.BASE = base
        hub.DB_PATH = os.path.join(base, "pack.db")
        hub.ATTACH_DIR = os.path.join(base, "attachments")
        hub.init()
        token = Path(base, ".dispatcher_token").read_text().strip()
        asyncio.run(scenario(start_hub(enabled=True), token))
