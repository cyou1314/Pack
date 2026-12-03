#!/usr/bin/env python3
"""Owner-scoped collaboration reservation MCP tool regressions."""
import asyncio
import json
import os
import socket
import sqlite3
import tempfile
import threading
import time
import uuid
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat
from collaboration_task_adapter import _command_bytes

from fastmcp import Client
from fastmcp.client.transports import StreamableHttpTransport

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


def main():
    with tempfile.TemporaryDirectory(prefix="pack-collaboration-tools-") as temp:
        hub.BASE = temp
        hub.DB_PATH = os.path.join(temp, "pack.db")
        hub.ATTACH_DIR = os.path.join(temp, "attachments")
        hub.init()
        hub.init()
        dispatcher_token = open(
            os.path.join(temp, ".dispatcher_token"), encoding="utf-8"
        ).read().strip()
        port = free_port()
        previous_flag = os.environ.pop("PACK_COLLABORATION_EXECUTOR_TRANSPORT", None)
        try:
            default_server = hub.build_server()
            os.environ["PACK_COLLABORATION_EXECUTOR_TRANSPORT"] = "1"
            server = hub.build_server()
        finally:
            if previous_flag is None:
                os.environ.pop("PACK_COLLABORATION_EXECUTOR_TRANSPORT", None)
            else:
                os.environ["PACK_COLLABORATION_EXECUTOR_TRANSPORT"] = previous_flag
        default_port = free_port()
        assert default_port != port
        default_thread = threading.Thread(
            target=default_server.run,
            kwargs={"transport": "http", "host": "127.0.0.1",
                    "port": default_port, "path": "/mcp"},
            daemon=True)
        default_thread.start()
        assert wait_port(default_port), "default server did not start"
        thread = threading.Thread(
            target=server.run,
            kwargs={"transport": "http", "host": "127.0.0.1",
                    "port": port, "path": "/mcp"},
            daemon=True)
        thread.start()
        if not wait_port(port):
            raise AssertionError(f"MCP test server did not start on {port}")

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

            # Canonical metadata-only reservations do not privatize ordinary
            # room uploads. Actual linked content remains protected.
            png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
            uploaded = await call(port, agent["token"], "attachment_put", {
                "room": "pack-main", "filename": "fixture.png", "mime": "image/png", "data_base64": png})
            assert uploaded.get("attachment_id"), uploaded
            aid = uploaded["attachment_id"]
            fetched = await call(port, peer["token"], "attachment_get", {"attachment_id": aid})
            assert fetched.get("data_base64") == png, fetched
            listed = await call(port, peer["token"], "attachment_list", {"room": "pack-main"})
            assert aid in {a["id"] for a in listed["attachments"]}, listed
            # Synthetic historical linked attachment; no live execution path.
            with sqlite3.connect(hub.DB_PATH) as conn:
                card = conn.execute(
                    "SELECT id FROM messages WHERE task_id=? AND kind='task_card'", (task_id,)
                ).fetchone()
                assert card
                conn.execute("UPDATE attachments SET message_id=? WHERE id=?", (card[0], aid))
            denied = await call(port, peer["token"], "attachment_get", {"attachment_id": aid})
            assert "error" in denied, denied
            hidden = await call(port, peer["token"], "attachment_list", {"room": "pack-main"})
            assert aid not in {a["id"] for a in hidden["attachments"]}, hidden
            owner_read = await call(port, owner["token"], "attachment_get", {"attachment_id": aid})
            assert owner_read.get("data_base64") == png, owner_read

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
            # Default live server must not expose either historical or signed
            # experimental execution commands even against this same database.
            async with Client(StreamableHttpTransport(
                    f"http://127.0.0.1:{default_port}/mcp",
                    headers={"Authorization": f"Bearer {owner['token']}"})) as default_client:
                names = {tool.name for tool in await default_client.list_tools()}
                assert "collaboration_run_create" in names
                assert not {"collaboration_executor_status", "collaboration_executor_pair",
                            "collaboration_executor_revoke", "collaboration_executor_command",
                            "collaboration_executor_provision", "collaboration_context_get"} & names
            # Capability is owner-only; does not reveal device metadata.
            capability = await call(port, owner["token"], "collaboration_executor_status", {})
            assert capability.get("available") is True, capability
            assert capability["owner_id"] == run["owner_id"], capability
            assert "error" in await call(port, agent["token"], "collaboration_executor_status", {})
            assert "error" in await call(port, dispatcher_token, "collaboration_executor_status", {})

            # Paired device + owner authentication through the actual MCP path.
            signed_source = await call(port, owner["token"], "room_post", {
                "room": "pack-main", "body": "signed execution fixture"})
            signed_run = await call(port, owner["token"], "collaboration_run_create", {
                **args, "source_message_id": signed_source["message_id"]})
            rid = signed_run["run"]["id"]
            owner_id = signed_run["run"]["owner_id"]
            device = uuid.uuid4().hex
            execution = uuid.uuid4().hex
            private = Ed25519PrivateKey.generate()
            public = private.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw).hex()
            pairing = {"executor_id": device, "public_key": public}
            for token in (agent["token"], dispatcher_token):
                denied = await call(port, token, "collaboration_executor_pair", pairing)
                assert "error" in denied, denied
            paired = await call(port, owner["token"], "collaboration_executor_pair", pairing)
            assert paired.get("paired") is True, paired

            def signed(obj, *, key=private, issued_at=None):
                payload = json.dumps(obj, sort_keys=True, separators=(",", ":"))
                issued = int(time.time()) if issued_at is None else issued_at
                nonce = uuid.uuid4().hex
                signature = key.sign(
                    _command_bytes(owner_id, device, issued, nonce, payload)).hex()
                return dict(executor_id=device, issued_at=issued, nonce=nonce,
                            payload=payload, signature=signature)

            async def command(obj, **kwargs):
                return await call(port, owner["token"], "collaboration_executor_command",
                                  signed(obj, **kwargs))

            bind = {"action": "bind", "run_id": rid, "execution_ids": {"answer": execution}}
            forged = await command(bind, key=Ed25519PrivateKey.generate())
            assert "error" in forged, forged
            expired = await command(bind, issued_at=int(time.time()) - 120)
            assert "error" in expired, expired
            nonowner = await call(port, agent["token"], "collaboration_executor_command",
                                  signed(bind))
            assert "error" in nonowner, nonowner
            tampered = signed(bind)
            tampered["payload"] = json.dumps({**bind, "execution_ids": {"answer": uuid.uuid4().hex}})
            denied = await call(port, owner["token"], "collaboration_executor_command", tampered)
            assert "error" in denied, denied
            accepted = await command(bind)
            assert accepted.get("accepted") is True, accepted
            claim = {"action": "claim", "run_id": rid, "step_key": "answer",
                     "execution_id": execution}
            envelope = signed(claim)
            claimed = await call(port, owner["token"], "collaboration_executor_command", envelope)
            fence = claimed.get("fence")
            assert claimed.get("accepted") is True and fence, claimed
            replayed = await call(port, owner["token"], "collaboration_executor_command", envelope)
            assert "error" in replayed, replayed
            second = await command(claim)
            assert second.get("accepted") is False and second.get("fence") is None, second
            check = {**claim, "action": "revalidate", "fence": fence}
            assert (await command(check)).get("accepted") is True
            assert (await command({**check, "fence": uuid.uuid4().hex})).get("accepted") is False
            finish = {**check, "action": "finish", "succeeded": True}
            assert (await command(finish)).get("accepted") is True
            assert (await command(finish)).get("accepted") is True
            assert (await command({**finish, "succeeded": False})).get("accepted") is False
            assert (await command(check)).get("accepted") is False
            result = await call(port, owner["token"], "collaboration_run_get", {"run_id": rid})
            assert result["run"]["status"] == "succeeded", result
            assert result["run"]["calls_used"] == 1, result
            assert fence not in json.dumps(result), result
            with sqlite3.connect(hub.DB_PATH) as conn:
                task = conn.execute("SELECT result,status FROM tasks WHERE id=?",
                                    (signed_run["task_ids"]["answer"],)).fetchone()
                assert task == (None, "cancelled"), task
            # Revocation stops active plans, not just future authentication.
            another_source = await call(port, owner["token"], "room_post", {
                "room": "pack-main", "body": "revocation fixture"})
            another_run = await call(port, owner["token"], "collaboration_run_create", {
                **args, "source_message_id": another_source["message_id"]})
            another_id = another_run["run"]["id"]
            another_execution = uuid.uuid4().hex
            assert (await command({"action": "bind", "run_id": another_id,
                                   "execution_ids": {"answer": another_execution}})).get("accepted") is True
            another_claim = {"action": "claim", "run_id": another_id, "step_key": "answer",
                             "execution_id": another_execution}
            another_fence = (await command(another_claim)).get("fence")
            assert another_fence
            revoked = await call(port, owner["token"], "collaboration_executor_revoke",
                                 {"executor_id": device})
            assert revoked.get("revoked") is True, revoked
            cancelled_by_revocation = await call(port, owner["token"], "collaboration_run_get",
                                                 {"run_id": another_id})
            assert cancelled_by_revocation["run"]["status"] == "cancelled", cancelled_by_revocation
            assert "error" in await command({**another_claim, "action": "finish",
                                            "fence": another_fence, "succeeded": True})
            assert "error" in await command(finish)
            assert "error" in await call(port, owner["token"], "collaboration_executor_pair", pairing)

            return {"run_id": run["id"], "task_id": task_id}

        result = asyncio.run(scenario())
        print("PASS owner-scoped collaboration reservation MCP tools", result)


if __name__ == "__main__":
    main()
