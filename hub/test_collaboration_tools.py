#!/usr/bin/env python3
"""Owner-scoped collaboration reservation MCP tool regressions."""
import asyncio
import json
import multiprocessing
import os
import socket
import sqlite3
import tempfile
import threading
import time
import uuid
from contextlib import closing, contextmanager
from unittest.mock import patch

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

from fastmcp import Client, FastMCP
from fastmcp.client.transports import StreamableHttpTransport

import collaboration_store
import collaboration_task_adapter
import hub


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def wait_port(port, timeout=10):
    deadline = time.time() + timeout
    while time.time() < deadline:
        with socket.socket() as sock:
            sock.settimeout(0.2)
            if sock.connect_ex(("127.0.0.1", port)) == 0:
                return True
        time.sleep(0.05)
    return False


async def call(port, token, name, args):
    transport = StreamableHttpTransport(
        f"http://127.0.0.1:{port}/mcp",
        headers={"Authorization": f"Bearer {token}"})
    try:
        async with Client(transport) as client:
            result = await client.call_tool(name, args)
            if getattr(result, "isError", False):
                return {"error": result.content[0].text if result.content else "tool_error"}
            structured = getattr(result, "structured_content", None)
            if structured is not None:
                return structured
            return json.loads(result.content[0].text)
    except Exception as exc:
        return {"error": str(exc)}


def start_hub(*, enabled):
    port = free_port()
    with patch.dict(os.environ, {"PACK_COLLABORATION_EXECUTOR_TRANSPORT": "1" if enabled else "0"}):
        server = hub.build_server()
    thread = threading.Thread(
        target=server.run,
        kwargs={"transport": "http", "host": "127.0.0.1", "port": port, "path": "/mcp"},
        daemon=True,
    )
    thread.start()
    assert wait_port(port), "MCP test server did not start"
    return port


def copy_database(source, target):
    with closing(sqlite3.connect(source)) as src, closing(sqlite3.connect(target)) as dst:
        src.backup(dst)


async def extension_listing(port, token, room_id):
    return await call(port, token, "collaboration_extension_list",
                      {"room_id": room_id, "include_submission_scope": True})


async def extension_review(port, token, room_id, family, target):
    listing = await extension_listing(port, token, room_id)
    assert listing["scoped_release_version"] == 2, listing
    scope = listing["submission_scope"]
    release = next((x for x in listing["extensions"] if x["family_id"] == family), {})
    args = {"room_id": room_id, "family_id": family, "workflow_ref": target,
            "expected_ref": release.get("active_ref") or "", "expected_previous_ref": release.get("previous_ref") or "",
            "expected_revision": release.get("release_revision", 0),
            "expected_instance_id": scope["instance_id"], "expected_owner_id": scope["owner_id"]}
    proof = await call(port, token, "collaboration_extension_review_v2", args)
    assert proof["submission_scope"] == scope and proof["release_revision"] == args["expected_revision"], proof
    assert proof["expires_in"] == hub.EXTENSION_RELEASE_REVIEW_TTL_SECONDS
    return {**args, "review_proof": proof["review_proof"]}


def start_release_replacement(base, port):
    # Own process, same synthetic database, with no inherited signing key.
    hub.BASE = base
    hub.DB_PATH = os.path.join(base, "pack.db")
    hub.ATTACH_DIR = os.path.join(base, "attachments")
    hub.init()
    with patch.dict(os.environ, {"PACK_COLLABORATION_EXECUTOR_TRANSPORT": "1"}):
        server = hub.build_server()
    server.run(transport="http", host="127.0.0.1", port=port, path="/mcp")


async def verify_scoped_releases(port, token, room_id):
    family = uuid.uuid4().hex
    first, second, third = [f"{family}:{i}@" + c * 40 for i, c in enumerate("abc", 1)]
    write_name = "collaboration_extension_set_v2"

    async def set_release(args, endpoint=port):
        return await call(endpoint, token, write_name, args)

    async def change(target):
        review = await extension_review(port, token, room_id, family, target)
        result = await set_release(review)
        assert result["active_ref"] == (target or None), result
        assert result["release_revision"] == review["expected_revision"] + 1, result
        return result

    initial = await extension_listing(port, token, room_id)
    first_review = await extension_review(port, token, room_id, family, first)
    assert await extension_listing(port, token, room_id) == initial  # issuing a proof is read-only
    for legacy in ["collaboration_extension_set", "collaboration_extension_set_v1"]:
        assert "error" in await call(port, token, legacy, first_review)
    for override in [{"workflow_ref": second}, {"expected_owner_id": first_review["expected_owner_id"] + 1},
                     {"expected_instance_id": uuid.uuid4().hex}, {"expected_revision": 1},
                     {"review_proof": "0." + "0" * 64}]:
        assert "error" in await set_release({**first_review, **override})
        assert await extension_listing(port, token, room_id) == initial

    enabled = await set_release(first_review)
    assert enabled["release_revision"] == 1 and enabled["active_ref"] == first
    assert "error" in await set_release(first_review)
    await change(second)
    pair = await change(first)
    old_review = await extension_review(port, token, room_id, family, third)
    await change(second)
    restored = await change(first)
    assert (pair["active_ref"], pair["previous_ref"]) == (restored["active_ref"], restored["previous_ref"])
    assert restored["release_revision"] == pair["release_revision"] + 2
    assert "error" in await set_release(old_review)

    # Legacy-shaped UPDATEs never went through the v2 API, but must still
    # invalidate v2 approvals even when they restore the same visible pair.
    old_review = await extension_review(port, token, room_id, family, third)
    with closing(hub.db()) as conn:
        for active, previous in [(second, first), (first, second)]:
            conn.execute("UPDATE collaboration_room_extensions SET active_ref=?,previous_ref=? WHERE room_id=? AND family_id=?",
                         (active, previous, room_id, family))
        conn.commit()
    before_race = await extension_review(port, token, room_id, family, third)
    assert before_race["expected_revision"] == old_review["expected_revision"] + 2
    assert "error" in await set_release(old_review)
    print("PASS extension release ABA: stale review refused after visible pair and legacy-shaped writes")

    one, two = await asyncio.gather(set_release(before_race), set_release(before_race))
    accepted = [x for x in (one, two) if "error" not in x]
    assert len(accepted) == 1 and accepted[0]["release_revision"] == before_race["expected_revision"] + 1
    print("PASS extension release contention: one token consumed once across two MCP sessions")

    # Delay lock acquisition until the TTL expires. Success would indicate
    # checking the clock outside the transaction or checking it only at issue.
    entered = threading.Event()
    real_write = collaboration_store.write_transaction

    @contextmanager
    def observe_lock(conn):
        entered.set()
        with real_write(conn):
            yield

    with patch.object(hub, "_extension_release_clock_ns", return_value=1_000_000_000) as clock:
        expires = await extension_review(port, token, room_id, family, second)
        before_expiry = await extension_listing(port, token, room_id)
        with patch.object(collaboration_store, "write_transaction", observe_lock), closing(hub.db()) as blocker:
            blocker.execute("BEGIN IMMEDIATE")
            contender = asyncio.create_task(set_release(expires))
            try:
                assert await asyncio.to_thread(entered.wait, 5)
                clock.return_value += hub.EXTENSION_RELEASE_REVIEW_TTL_SECONDS * 1_000_000_000
            finally:
                blocker.rollback()
            assert "error" in await contender
        assert await extension_listing(port, token, room_id) == before_expiry
    print("PASS extension release expiry: expired while waiting for SQLite write lock; no mutation")

    same_scope = await extension_review(port, token, room_id, family, "")
    replacement_port = free_port()
    process = multiprocessing.get_context("spawn").Process(target=start_release_replacement,
                                                             args=(hub.BASE, replacement_port))
    process.start()
    try:
        assert await asyncio.to_thread(wait_port, replacement_port), "replacement Hub did not start"
        before = await extension_listing(port, token, room_id)
        assert await extension_listing(replacement_port, token, room_id) == before
        assert "error" in await set_release(same_scope, endpoint=replacement_port)
        fresh = await extension_review(replacement_port, token, room_id, family, "")
        disabled = await set_release(fresh, endpoint=replacement_port)
        assert disabled["active_ref"] is None and disabled["previous_ref"] == third
        assert disabled["release_revision"] == fresh["expected_revision"] + 1
    finally:
        process.terminate()
        process.join(timeout=5)
        if process.is_alive():
            process.kill()
            process.join(timeout=5)
    print("PASS extension release process replacement: same durable scope and revision cannot reuse proof")


async def verify_scoped_form_publish(port, token, room_id):
    listed = await call(port, token, "collaboration_extension_list",
                        {"room_id": room_id, "include_submission_scope": True})
    assert listed["scoped_submission_version"] == 1, listed
    scope = listed["submission_scope"]
    family = uuid.uuid4().hex
    version = f"{family}:1@" + "c" * 40
    operation = uuid.uuid4().hex
    owner_scope = {"expected_instance_id": scope["instance_id"], "expected_owner_id": scope["owner_id"]}
    release = await extension_review(port, token, room_id, family, version)
    activated = await call(port, token, "collaboration_extension_set_v2", release)
    assert activated["active_ref"] == version
    form = {"room_id": room_id, "workflow_ref": version, "operation_id": operation,
            "body": "SYNTHETIC_FORM_SCOPE_TEST " + operation}
    exact = {**form, **owner_scope}

    async def publish(params):
        return await call(port, token, "collaboration_extension_input_v1", params)

    def persisted():
        with closing(hub.db()) as conn:
            messages = conn.execute("SELECT COUNT(*) FROM messages WHERE room_id=? AND body=?",
                                    (room_id, form["body"])).fetchone()[0]
            forms = conn.execute("SELECT COUNT(*) FROM collaboration_extension_inputs WHERE room_id=? AND operation_id=?",
                                 (room_id, operation)).fetchone()[0]
            runs = conn.execute("SELECT COUNT(*) FROM collaboration_runs WHERE room_id=?", (room_id,)).fetchone()[0]
            return messages, forms, runs

    start = persisted()
    assert start[:2] == (0, 0)
    assert "error" in await call(port, token, "collaboration_extension_input", form)
    for stale in [form, {**exact, "expected_instance_id": uuid.uuid4().hex},
                  {**exact, "expected_owner_id": scope["owner_id"] + 1}]:
        assert "error" in await publish(stale)
        assert persisted() == start

    legacy = FastMCP("legacy-form-fixture")
    calls = []

    @legacy.tool
    def collaboration_extension_input(room_id: int, workflow_ref: str, operation_id: str, body: str) -> dict:
        calls.append(operation_id)
        return {"message_id": 99}

    async with Client(legacy) as older:
        names = {tool.name for tool in await older.list_tools()}
        assert "collaboration_extension_input" in names and "collaboration_extension_input_v1" not in names
        try:
            reply = await older.call_tool("collaboration_extension_input_v1", exact)
        except Exception:
            rejected = True
        else:
            rejected = getattr(reply, "isError", False)
        assert rejected and not calls

    # Ignore the first response, then reconcile as if the device stopped
    # after committing. Same scoped operation returns the same message.
    await publish(exact)
    assert persisted() == (1, 1, start[2])
    readback = await call(port, token, "collaboration_extension_submissions",
                          {"room_id": room_id, "lookup_operation_id": operation})
    assert readback["submission_scope"] == scope
    previous = readback["submission"]
    assert previous["operation_id"] == operation and previous["workflow_ref"] == version
    repeated = await publish(exact)
    assert repeated["submission_scope"] == scope and repeated["operation_id"] == operation
    assert repeated["workflow_ref"] == version and repeated["message_id"] == previous["message_id"]
    assert "error" in await publish({**exact, "body": form["body"] + " changed"})

    disable_review = await extension_review(port, token, room_id, family, "")
    disabled = await call(port, token, "collaboration_extension_set_v2", disable_review)
    assert disabled["active_ref"] is None
    assert "error" in await publish({**exact, "operation_id": uuid.uuid4().hex})
    assert await publish(exact) == repeated  # reconciliation, not a second send
    assert persisted() == (1, 1, start[2])
    print("PASS scoped form: legacy registration absent, invalid scope refused, lost ACK reconciled once, inactive pin not posted")


def verify_switch_migration():
    """A ledger written before the explicit switch migrates to disabled."""
    legacy = collaboration_store.SCHEMA.replace(
        "    execution_enabled INTEGER NOT NULL DEFAULT 0 "
        "CHECK(execution_enabled IN (0,1)),\n", "")
    assert "execution_enabled" not in legacy, "legacy schema fixture is stale"
    with closing(sqlite3.connect(":memory:")) as conn:
        conn.execute("PRAGMA foreign_keys=ON")
        conn.executescript(legacy)
        conn.execute("PRAGMA foreign_keys=OFF")
        conn.execute(
            "INSERT INTO collaboration_runs(id,room_id,source_message_id,owner_id,mode,"
            "plan_json,max_calls,calls_used,deadline,status,created_at,updated_at) "
            "VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
            ("a" * 32, 1, 1, 1, "focus", "{}", 1, 0, 1.0, "active", 1.0, 1.0))
        conn.commit()
        conn.execute("PRAGMA foreign_keys=ON")
        collaboration_store.initialize(conn)
        columns = {row[1] for row in conn.execute("PRAGMA table_info(collaboration_runs)")}
        assert "execution_enabled" in columns, columns
        assert conn.execute(
            "SELECT execution_enabled FROM collaboration_runs").fetchall() == [(0,)]
        # Re-opening an already migrated ledger must be a no-op.
        collaboration_store.initialize(conn)
        assert conn.execute(
            "SELECT execution_enabled FROM collaboration_runs").fetchall() == [(0,)]


def main():
    verify_switch_migration()
    with tempfile.TemporaryDirectory(prefix="pack-collaboration-tools-") as temp:
        hub.BASE = temp
        hub.DB_PATH = os.path.join(temp, "pack.db")
        hub.ATTACH_DIR = os.path.join(temp, "attachments")
        # With only the pre-port schema installed, use the same Hub tools
        # already available to existing customers to create the upgrade data.
        with patch.object(collaboration_task_adapter, "EXECUTION_SCHEMA", ""):
            hub.init()
        with open(os.path.join(temp, ".dispatcher_token"), encoding="utf-8") as file:
            dispatcher_token = file.read().strip()
        port = start_hub(enabled=False)

        async def scenario():
            owner = await call(port, dispatcher_token, "member_register", {"name": "owner"})
            agent = await call(port, dispatcher_token, "member_register", {"name": "collab-agent"})
            peer = await call(port, dispatcher_token, "member_register", {"name": "collab-peer"})
            assert owner.get("token") and agent.get("token") and peer.get("token"), (
                owner, agent, peer)
            source = "private request: never copy this into generated task content"
            posted = await call(port, owner["token"], "room_post", {
                "room": "pack-main", "body": source})
            assert posted.get("message_id"), posted
            args = {
                "room": "pack-main", "source_message_id": posted["message_id"],
                "mode": "focus", "leader_name": "collab-agent",
                "worker_names": [], "reviewer_name": "",
                "max_calls": 1, "deadline_seconds": 300,
            }

            owner_as_agent = await call(
                port, owner["token"], "collaboration_run_create",
                {**args, "leader_name": "owner"})
            assert "error" in owner_as_agent, owner_as_agent

            denied_dispatcher = await call(
                port, dispatcher_token, "collaboration_run_create", args)
            denied_member = await call(
                port, agent["token"], "collaboration_run_create", args)
            assert "error" in denied_dispatcher, denied_dispatcher
            assert "error" in denied_member, denied_member

            created = await call(
                port, owner["token"], "collaboration_run_create", args)
            assert "error" not in created, created
            run = created["run"]
            assert created["execution_enabled"] is False
            assert run["status"] == "active"
            assert len(run["steps"]) == 1
            task_id = run["steps"][0]["task_id"]

            replay = await call(
                port, owner["token"], "collaboration_run_create", args)
            assert replay["run"]["id"] == run["id"], replay
            assert replay["task_ids"] == created["task_ids"], replay

            # A room member can inspect metadata but cannot reserve or cancel.
            visible = await call(
                port, agent["token"], "collaboration_run_get", {"run_id": run["id"]})
            assert visible["run"]["id"] == run["id"], visible
            denied_cancel = await call(
                port, agent["token"], "collaboration_run_cancel", {"run_id": run["id"]})
            assert "error" in denied_cancel, denied_cancel

            with sqlite3.connect(hub.DB_PATH) as conn:
                task = conn.execute(
                    "SELECT status,fail_class,body FROM tasks WHERE id=?", (task_id,)
                ).fetchone()
                assert task[0:2] == ("blocked", "collaboration_hold"), task
                assert source not in task[2], task
                assert "Execution is disabled" in task[2], task

            cancelled = await call(
                port, owner["token"], "collaboration_run_cancel", {"run_id": run["id"]})
            assert cancelled.get("changed") is True, cancelled
            assert cancelled["run"]["status"] == "cancelled", cancelled
            with sqlite3.connect(hub.DB_PATH) as conn:
                task = conn.execute(
                    "SELECT status,fail_class FROM tasks WHERE id=?", (task_id,)
                ).fetchone()
                assert task == ("cancelled", "collaboration_cancelled"), task

            # Explicit step control stays inert until the owner enables the run.
            explicit_source = await call(port, owner["token"], "room_post", {
                "room": "pack-main", "body": "explicit step control fixture"})
            explicit = await call(port, owner["token"], "collaboration_run_create", {
                **args, "source_message_id": explicit_source["message_id"]})
            assert "error" not in explicit, explicit
            explicit_id = explicit["run"]["id"]
            explicit_task = explicit["task_ids"]["answer"]
            claim_key = uuid.uuid4().hex

            inert = await call(port, agent["token"], "collaboration_step_claim", {
                "run_id": explicit_id, "step_key": "answer",
                "claim_request_id": claim_key})
            assert inert == {"claimed": False, "reason": "execution_disabled"}, inert
            assert "error" in await call(port, agent["token"], "collaboration_run_enable",
                                         {"run_id": explicit_id})
            assert "error" in await call(port, dispatcher_token, "collaboration_run_enable",
                                         {"run_id": explicit_id})

            enabled = await call(port, owner["token"], "collaboration_run_enable",
                                 {"run_id": explicit_id})
            assert enabled.get("changed") is True, enabled
            assert enabled["execution_enabled"] is True, enabled
            assert enabled["run"]["execution_enabled"] is True, enabled
            repeated = await call(port, owner["token"], "collaboration_run_enable",
                                  {"run_id": explicit_id})
            assert repeated.get("changed") is False, repeated
            assert repeated["execution_enabled"] is True, repeated

            unassigned = await call(port, peer["token"], "collaboration_step_claim", {
                "run_id": explicit_id, "step_key": "answer",
                "claim_request_id": uuid.uuid4().hex})
            assert unassigned.get("claimed") is False, unassigned
            assert "error" in await call(port, agent["token"], "collaboration_step_claim", {
                "run_id": explicit_id, "step_key": "answer",
                "claim_request_id": "not-a-hex-id"})

            claimed = await call(port, agent["token"], "collaboration_step_claim", {
                "run_id": explicit_id, "step_key": "answer",
                "claim_request_id": claim_key})
            assert claimed.get("claimed") is True, claimed
            assert claimed["fence"] == claim_key, claimed
            assert claimed["task_id"] == explicit_task, claimed
            assert claimed["step"]["status"] == "running", claimed
            with sqlite3.connect(hub.DB_PATH) as conn:
                budget_after_claim = conn.execute(
                    "SELECT calls_used FROM collaboration_runs WHERE id=?",
                    (explicit_id,)).fetchone()[0]
            assert budget_after_claim == 1, budget_after_claim
            replayed = await call(port, agent["token"], "collaboration_step_claim", {
                "run_id": explicit_id, "step_key": "answer",
                "claim_request_id": claim_key})
            assert replayed.get("claimed") is True, replayed
            assert replayed["fence"] == claim_key, replayed
            with sqlite3.connect(hub.DB_PATH) as conn:
                assert conn.execute(
                    "SELECT calls_used FROM collaboration_runs WHERE id=?",
                    (explicit_id,)).fetchone()[0] == budget_after_claim
            other_key = await call(port, agent["token"], "collaboration_step_claim", {
                "run_id": explicit_id, "step_key": "answer",
                "claim_request_id": uuid.uuid4().hex})
            assert other_key.get("claimed") is False, other_key
            with sqlite3.connect(hub.DB_PATH) as conn:
                claim_audits = conn.execute(
                    "SELECT COUNT(*) FROM audit WHERE action='collaboration_step_claim'"
                ).fetchone()[0]
            assert claim_audits == 1, claim_audits

            wrong_fence = await call(port, agent["token"], "collaboration_step_finish", {
                "run_id": explicit_id, "step_key": "answer",
                "fence": uuid.uuid4().hex, "succeeded": True})
            assert wrong_fence.get("accepted") is False, wrong_fence
            wrong_member = await call(port, peer["token"], "collaboration_step_finish", {
                "run_id": explicit_id, "step_key": "answer",
                "fence": claim_key, "succeeded": True})
            assert wrong_member.get("accepted") is False, wrong_member
            finished = await call(port, agent["token"], "collaboration_step_finish", {
                "run_id": explicit_id, "step_key": "answer",
                "fence": claim_key, "succeeded": True})
            assert finished.get("accepted") is True, finished
            assert finished["run"]["status"] == "succeeded", finished
            assert finished["execution_enabled"] is False, finished
            with sqlite3.connect(hub.DB_PATH) as conn:
                task = conn.execute(
                    "SELECT status,fail_class,result FROM tasks WHERE id=?",
                    (explicit_task,),
                ).fetchone()
            assert task == ("cancelled", "collaboration_cancelled", None), task

            failing_source = await call(port, owner["token"], "room_post", {
                "room": "pack-main", "body": "explicit failure fixture"})
            failing = await call(port, owner["token"], "collaboration_run_create", {
                **args, "source_message_id": failing_source["message_id"]})
            assert "error" not in failing, failing
            failing_id = failing["run"]["id"]
            assert (await call(port, owner["token"], "collaboration_run_enable", {
                "run_id": failing_id}))["execution_enabled"] is True
            failing_key = uuid.uuid4().hex
            assert (await call(port, agent["token"], "collaboration_step_claim", {
                "run_id": failing_id, "step_key": "answer",
                "claim_request_id": failing_key}))["claimed"] is True
            failed = await call(port, agent["token"], "collaboration_step_finish", {
                "run_id": failing_id, "step_key": "answer",
                "fence": failing_key, "succeeded": False})
            assert failed.get("accepted") is True, failed
            assert failed["run"]["status"] == "failed", failed
            assert failed["execution_enabled"] is False, failed
            with sqlite3.connect(hub.DB_PATH) as conn:
                assert conn.execute(
                    "SELECT status,fail_class FROM tasks WHERE id=?",
                    (failing["task_ids"]["answer"],),
                ).fetchone() == ("cancelled", "collaboration_cancelled")

            # Cancelling an enabled run closes the switch with it.
            closing_source = await call(port, owner["token"], "room_post", {
                "room": "pack-main", "body": "explicit cancel fixture"})
            closing_run = await call(port, owner["token"], "collaboration_run_create", {
                **args, "source_message_id": closing_source["message_id"]})
            closing_id = closing_run["run"]["id"]
            assert (await call(port, owner["token"], "collaboration_run_enable", {
                "run_id": closing_id}))["execution_enabled"] is True
            closed_run = await call(port, owner["token"], "collaboration_run_cancel",
                                    {"run_id": closing_id})
            assert closed_run.get("changed") is True, closed_run
            assert closed_run["execution_enabled"] is False, closed_run
            assert (await call(port, agent["token"], "collaboration_step_claim", {
                "run_id": closing_id, "step_key": "answer",
                "claim_request_id": uuid.uuid4().hex})).get("claimed") is False

            # The periodic Hub sweeper expires collaboration reservations
            # and cancels their blocked native task placeholders automatically.
            expiring_source = await call(port, owner["token"], "room_post", {
                "room": "pack-main", "body": "short-lived reservation"})
            expiring = await call(port, owner["token"], "collaboration_run_create", {
                **args, "source_message_id": expiring_source["message_id"],
                "deadline_seconds": 60})
            with sqlite3.connect(hub.DB_PATH) as conn:
                conn.execute(
                    "UPDATE collaboration_runs SET deadline=? WHERE id=?",
                    (time.time() - 1, expiring["run"]["id"]))
                conn.commit()
            hub.sweep_once()
            with sqlite3.connect(hub.DB_PATH) as conn:
                expired_status = conn.execute(
                    "SELECT status FROM collaboration_runs WHERE id=?",
                    (expiring["run"]["id"],)).fetchone()[0]
                expired_task_status = conn.execute(
                    "SELECT status FROM tasks WHERE id=?",
                    (expiring["task_ids"]["answer"],)).fetchone()[0]
            assert expired_status == "expired", expired_status
            assert expired_task_status == "cancelled", expired_task_status

            # A member-authored message cannot be used as an owner's source.
            other_source = await call(port, agent["token"], "room_post", {
                "room": "pack-main", "body": "not owner-authored"})
            invalid = await call(port, owner["token"], "collaboration_run_create", {
                **args, "source_message_id": other_source["message_id"]})
            assert "error" in invalid, invalid

            # Invalid budgets and too-short deadlines fail before persistence.
            invalid_budget = await call(port, owner["token"], "collaboration_run_create", {
                **args, "source_message_id": posted["message_id"] + 1000,
                "max_calls": 0})
            assert "error" in invalid_budget, invalid_budget

            previous_source = await call(port, owner["token"], "room_post", {
                "room": "pack-main", "body": "pre-upgrade collaboration fixture"})
            before_upgrade = await call(port, owner["token"], "collaboration_run_create", {
                **args, "source_message_id": previous_source["message_id"]})
            assert "error" not in before_upgrade, before_upgrade
            upgrade_id = before_upgrade["run"]["id"]
            upgrade_task = before_upgrade["task_ids"]["answer"]
            backup = os.path.join(temp, "pack-before-upgrade.db")
            copy_database(hub.DB_PATH, backup)
            with closing(sqlite3.connect(backup)) as conn:
                assert conn.execute(
                    "SELECT status FROM collaboration_runs WHERE id=?", (upgrade_id,)
                ).fetchone() == ("active",)
                assert not conn.execute(
                    "SELECT name FROM sqlite_master WHERE name='collaboration_executor_keys'"
                ).fetchone()

            hub.init()
            hub.init()
            execution_port = start_hub(enabled=True)
            async with Client(StreamableHttpTransport(
                    f"http://127.0.0.1:{port}/mcp",
                    headers={"Authorization": f"Bearer {owner['token']}"})) as default_client:
                names = {tool.name for tool in await default_client.list_tools()}
                assert "collaboration_run_create" in names
                assert not {name for name in names if name.startswith("collaboration_executor_")}
                assert "collaboration_run_publish" not in names

            lookup = {"task_id": upgrade_task, "room_id": before_upgrade["run"]["room_id"]}
            snapshot = await call(execution_port, owner["token"], "collaboration_run_get", lookup)
            assert snapshot["run"]["id"] == upgrade_id, snapshot
            assert "error" in await call(execution_port, owner["token"], "collaboration_run_get",
                                         {**lookup, "room_id": lookup["room_id"] + 1})
            assert "error" in await call(execution_port, agent["token"], "collaboration_run_get", lookup)

            # Capability is owner-only; does not reveal device metadata.
            capability = await call(execution_port, owner["token"], "collaboration_executor_status", {})
            assert capability.get("available") is True, capability
            assert capability["owner_id"] == run["owner_id"], capability
            await verify_scoped_releases(execution_port, owner["token"], lookup["room_id"])
            await verify_scoped_form_publish(execution_port, owner["token"], lookup["room_id"])
            assert "error" in await call(execution_port, agent["token"], "collaboration_executor_status", {})
            assert "error" in await call(execution_port, dispatcher_token, "collaboration_executor_status", {})

            # Continue the already reserved run on the upgraded database.
            signed_run = before_upgrade
            rid = signed_run["run"]["id"]
            owner_id = signed_run["run"]["owner_id"]
            device = uuid.uuid4().hex
            execution = uuid.uuid4().hex
            private = Ed25519PrivateKey.generate()
            public = private.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw).hex()
            pairing = {"executor_id": device, "public_key": public}
            for token in (agent["token"], dispatcher_token):
                denied = await call(execution_port, token, "collaboration_executor_pair", pairing)
                assert "error" in denied, denied
            paired = await call(execution_port, owner["token"], "collaboration_executor_pair", pairing)
            assert paired.get("paired") is True, paired

            def signed(obj, *, key=private, issued_at=None):
                payload = json.dumps(obj, sort_keys=True, separators=(",", ":"))
                issued = int(time.time()) if issued_at is None else issued_at
                nonce = uuid.uuid4().hex
                signature = key.sign(
                    collaboration_task_adapter._command_bytes(owner_id, device, issued, nonce, payload)).hex()
                return dict(executor_id=device, issued_at=issued, nonce=nonce,
                            payload=payload, signature=signature)

            async def command(obj, **kwargs):
                return await call(execution_port, owner["token"], "collaboration_executor_command",
                                  signed(obj, **kwargs))

            bind = {"action": "bind", "run_id": rid, "execution_ids": {"answer": execution}}
            forged = await command(bind, key=Ed25519PrivateKey.generate())
            assert "error" in forged, forged
            expired = await command(bind, issued_at=int(time.time()) - 120)
            assert "error" in expired, expired
            nonowner = await call(execution_port, agent["token"], "collaboration_executor_command",
                                  signed(bind))
            assert "error" in nonowner, nonowner
            tampered = signed(bind)
            tampered["payload"] = json.dumps({**bind, "execution_ids": {"answer": uuid.uuid4().hex}})
            denied = await call(execution_port, owner["token"], "collaboration_executor_command", tampered)
            assert "error" in denied, denied
            accepted = await command(bind)
            assert accepted.get("accepted") is True, accepted
            # A run bound to a paired executor stays on the signed protocol
            # even after the owner turns the explicit switch on.
            assert (await call(execution_port, owner["token"], "collaboration_run_enable",
                               {"run_id": rid}))["execution_enabled"] is True
            refused = await call(execution_port, agent["token"], "collaboration_step_claim", {
                "run_id": rid, "step_key": "answer",
                "claim_request_id": uuid.uuid4().hex})
            assert refused.get("claimed") is False, refused
            claim = {"action": "claim", "run_id": rid, "step_key": "answer",
                     "execution_id": execution}
            envelope = signed(claim)
            claimed = await call(execution_port, owner["token"], "collaboration_executor_command", envelope)
            fence = claimed.get("fence")
            assert claimed.get("accepted") is True and fence, claimed
            replayed = await call(execution_port, owner["token"], "collaboration_executor_command", envelope)
            assert "error" in replayed, replayed
            second = await command(claim)
            assert second.get("accepted") is False and second.get("fence") is None, second
            recover = {**claim, "action": "recover_claim"}
            recovered = await command(recover)
            assert recovered == {"accepted": True, "fence": fence}, recovered
            check = {**claim, "action": "revalidate", "fence": fence}
            finish = {**check, "action": "finish", "succeeded": True}
            assert (await command(finish)).get("accepted") is False
            assert (await command(check)).get("accepted") is True
            assert (await command(recover)).get("accepted") is False
            assert (await command({**check, "fence": uuid.uuid4().hex})).get("accepted") is False
            assert (await command(finish)).get("accepted") is True
            # Rebuild the MCP server against the same database before replaying
            # the completion. No request or reply is held in server memory.
            hub.init()
            execution_port = start_hub(enabled=True)
            assert (await command(finish)).get("accepted") is True
            assert (await command({**finish, "succeeded": False})).get("accepted") is False
            assert (await command(check)).get("accepted") is False
            result = await call(execution_port, owner["token"], "collaboration_run_get", {"run_id": rid})
            assert result["run"]["status"] == "succeeded", result
            assert result["run"]["calls_used"] == 1, result
            assert fence not in json.dumps(result), result
            with sqlite3.connect(hub.DB_PATH) as conn:
                task = conn.execute("SELECT result,status FROM tasks WHERE id=?",
                                    (signed_run["task_ids"]["answer"],)).fetchone()
                assert task == (None, "cancelled"), task

            publication = {
                "run_id": rid, "execution_id": execution, "room": "pack-main",
                "room_id": lookup["room_id"], "body": "Reviewed result from the upgrade fixture",
            }
            assert "error" in await call(execution_port, agent["token"], "collaboration_run_publish", publication)
            assert "error" in await call(execution_port, owner["token"], "collaboration_run_publish",
                                         {**publication, "room_id": publication["room_id"] + 1})
            assert "error" in await call(execution_port, owner["token"], "collaboration_run_publish",
                                         {**publication, "execution_id": uuid.uuid4().hex})
            # Fail between the message insert and the receipt insert. The
            # surrounding transaction must roll both back before a retry.
            with closing(sqlite3.connect(hub.DB_PATH)) as conn:
                conn.execute("""CREATE TRIGGER fixture_fail_publication_receipt
                    BEFORE INSERT ON collaboration_run_publications
                    BEGIN SELECT RAISE(ABORT, 'fixture receipt write failed'); END""")
                conn.commit()
            try:
                failed = await call(execution_port, owner["token"], "collaboration_run_publish", publication)
                assert "error" in failed, failed
                with closing(sqlite3.connect(hub.DB_PATH)) as conn:
                    assert not conn.execute(
                        "SELECT 1 FROM messages WHERE room_id=? AND body=?",
                        (publication["room_id"], publication["body"]),
                    ).fetchone()
            finally:
                with closing(sqlite3.connect(hub.DB_PATH)) as conn:
                    conn.execute("DROP TRIGGER fixture_fail_publication_receipt")
                    conn.commit()

            receipt, concurrent = await asyncio.gather(*(
                call(execution_port, owner["token"], "collaboration_run_publish", publication)
                for _ in range(2)
            ))
            assert receipt.get("message_id") and concurrent == receipt, (receipt, concurrent)
            assert "error" in await call(execution_port, owner["token"], "collaboration_run_publish",
                                         {**publication, "body": "different result"})
            message_id = receipt["message_id"]
            visible = await call(port, owner["token"], "collaboration_run_get", {"run_id": rid})
            assert visible["run"]["publication_message_id"] == message_id, visible
            with closing(sqlite3.connect(hub.DB_PATH)) as conn:
                assert conn.execute(
                    "SELECT id,author_id FROM messages WHERE room_id=? AND body=?",
                    (publication["room_id"], publication["body"]),
                ).fetchall() == [(message_id, owner_id)]
                assert not conn.execute("PRAGMA foreign_key_check").fetchall()

            another_source = await call(execution_port, owner["token"], "room_post", {
                "room": "pack-main", "body": "revocation fixture"})
            another = await call(execution_port, owner["token"], "collaboration_run_create", {
                **args, "source_message_id": another_source["message_id"]})
            another_id = another["run"]["id"]
            another_execution = uuid.uuid4().hex
            assert (await command({"action": "bind", "run_id": another_id,
                                   "execution_ids": {"answer": another_execution}}))["accepted"]
            another_claim = {"action": "claim", "run_id": another_id, "step_key": "answer",
                             "execution_id": another_execution}
            another_fence = (await command(another_claim))["fence"]
            assert another_fence
            revoked = await call(execution_port, owner["token"], "collaboration_executor_revoke",
                                 {"executor_id": device})
            assert revoked.get("revoked") is True, revoked
            cancelled = await call(port, owner["token"], "collaboration_run_get", {"run_id": another_id})
            assert cancelled["run"]["status"] == "cancelled", cancelled
            assert "error" in await command({**another_claim, "action": "finish",
                                            "fence": another_fence, "succeeded": True})

            restored_db = os.path.join(temp, "pack-restored.db")
            copy_database(backup, restored_db)
            with closing(sqlite3.connect(restored_db)) as conn:
                assert conn.execute("PRAGMA integrity_check").fetchone() == ("ok",)
                assert conn.execute(
                    "SELECT status FROM tasks WHERE id=?", (upgrade_task,)
                ).fetchone() == ("blocked",)
                assert not conn.execute(
                    "SELECT 1 FROM messages WHERE body=?", (publication["body"],)
                ).fetchone()
            with patch.object(hub, "DB_PATH", restored_db):
                hub.init()
                restored_port = start_hub(enabled=False)
                restored = await call(restored_port, owner["token"], "collaboration_run_get", {"run_id": rid})
                assert restored["run"]["status"] == "active", restored
                assert restored["run"]["calls_used"] == 0, restored
                assert restored["run"]["steps"][0]["task_id"] == upgrade_task, restored

            return {"run_id": run["id"], "task_id": task_id}

        result = asyncio.run(scenario())
        print("PASS collaboration MCP reservation, upgraded execution, publication and backup restoration", result)


if __name__ == "__main__":
    main()
