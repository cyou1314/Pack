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
        dispatcher_token = open(
            os.path.join(temp, ".dispatcher_token"), encoding="utf-8"
        ).read().strip()
        port = free_port()
        server = hub.build_server()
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

            # The owner-authorized local execution adapter may reserve and finish
            # a linked DAG step, while the legacy task card remains blocked.
            execution_source = await call(port, owner["token"], "room_post", {
                "room": "pack-main", "body": "local-only execution payload"}) 
            execution = await call(port, owner["token"], "collaboration_run_create", {
                **args, "source_message_id": execution_source["message_id"]})
            execution_run = execution["run"]
            execution_step = execution_run["steps"][0]
            execution_step_key = execution_step["key"]
            execution_task_id = execution_step["task_id"]

            denied_claim = await call(
                port, agent["token"], "collaboration_step_claim",
                {"run_id": execution_run["id"], "step_key": execution_step_key})
            assert "error" in denied_claim, denied_claim

            claim = await call(
                port, owner["token"], "collaboration_step_claim",
                {"run_id": execution_run["id"], "step_key": execution_step_key})
            assert claim.get("claimed") is True, claim
            assert claim.get("execution_enabled") is False, claim
            assert len(claim.get("fence", "")) == 32, claim
            assert claim["member_id"] == agent["member_id"], claim
            legacy_claim = await call(
                port, agent["token"], "task_claim", {"task_id": execution_task_id})
            assert "error" in legacy_claim, legacy_claim
            with sqlite3.connect(hub.DB_PATH) as conn:
                held = conn.execute(
                    "SELECT status,fail_class,body FROM tasks WHERE id=?",
                    (execution_task_id,)).fetchone()
                assert held[0:2] == ("blocked", "collaboration_hold"), held
                assert "local-only execution payload" not in held[2], held

            denied_finish = await call(
                port, agent["token"], "collaboration_step_finish", {
                    "run_id": execution_run["id"], "step_key": execution_step_key,
                    "fence": claim["fence"], "succeeded": True})
            assert "error" in denied_finish, denied_finish

            finished = await call(
                port, owner["token"], "collaboration_step_finish", {
                    "run_id": execution_run["id"], "step_key": execution_step_key,
                    "fence": claim["fence"], "succeeded": True})
            assert finished.get("changed") is True, finished
            assert finished.get("execution_enabled") is False, finished
            assert finished["run"]["status"] == "succeeded", finished
            assert finished["run"]["steps"][0]["status"] == "succeeded", finished
            stale_finish = await call(
                port, owner["token"], "collaboration_step_finish", {
                    "run_id": execution_run["id"], "step_key": execution_step_key,
                    "fence": claim["fence"], "succeeded": True})
            assert stale_finish.get("changed") is False, stale_finish
            with sqlite3.connect(hub.DB_PATH) as conn:
                terminal_task = conn.execute(
                    "SELECT status,fail_class,body FROM tasks WHERE id=?",
                    (execution_task_id,)).fetchone()
                assert terminal_task[0:2] == ("cancelled", "collaboration_cancelled"), terminal_task
                assert "local-only execution payload" not in terminal_task[2], terminal_task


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
            return {"run_id": run["id"], "task_id": task_id}

        result = asyncio.run(scenario())
        print("PASS owner-scoped collaboration reservation MCP tools", result)


if __name__ == "__main__":
    main()
