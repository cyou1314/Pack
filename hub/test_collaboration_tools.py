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
            external = await call(port, dispatcher_token, "member_register", {"name": "external-agent"})
            assert owner.get("token") and agent.get("token") and peer.get("token") and external.get("token"), (
                owner, agent, peer)

            # The owner is stored as a member role, so its immutable identity
            # must be checked by name rather than by role.
            for mode in ("readonly", "workspace"):
                owner_mode = await call(port, dispatcher_token,
                                        "member_access_mode_set",
                                        {"name": "owner", "mode": mode})
                assert "error" in owner_mode, owner_mode
            with sqlite3.connect(hub.DB_PATH) as conn:
                owner_mode_value = conn.execute(
                    "SELECT access_mode FROM members WHERE name='owner'").fetchone()[0]
            assert owner_mode_value in (None, "full"), owner_mode_value

            malformed_avatar = await call(
                port, dispatcher_token, "member_register", {
                    "name": "avatar-unknown-field",
                    "avatar_combo": '{"unknown":"ignored"}'})
            assert "error" in malformed_avatar, malformed_avatar
            with sqlite3.connect(hub.DB_PATH) as conn:
                unknown_avatar_member = conn.execute(
                    "SELECT COUNT(*) FROM members WHERE name='avatar-unknown-field'"
                ).fetchone()[0]
            assert unknown_avatar_member == 0, unknown_avatar_member

            # Message reads are join-watermarked, and attached metadata must
            # also hide files uploaded before the external member was created.
            with sqlite3.connect(hub.DB_PATH) as conn:
                room_id = conn.execute(
                    "SELECT id FROM rooms WHERE name='pack-main'").fetchone()[0]
                owner_id = conn.execute(
                    "SELECT id FROM members WHERE name='owner'").fetchone()[0]
                prejoin_question_id = conn.execute(
                    "INSERT INTO messages(room_id,author_id,kind,body,task_id,created_at)"
                    " VALUES(?,?,'question','pre-join hidden question',NULL,?)",
                    (room_id, owner_id, time.time())).lastrowid
                floor = conn.execute(
                    "SELECT COALESCE(MAX(id),0) FROM messages WHERE room_id=?",
                    (room_id,)).fetchone()[0]
                external_id = conn.execute(
                    "SELECT id FROM members WHERE name='external-agent'").fetchone()[0]
                member_created_at = time.time()
                conn.execute(
                    "UPDATE members SET kind='external', display_name='external-agent',"
                    " bound_room_id=?, joined_msg_id=?, created_at=? WHERE id=?",
                    (room_id, floor, member_created_at, external_id))
                hidden_answer_id = conn.execute(
                    "INSERT INTO messages(room_id,author_id,kind,body,task_id,created_at,"
                    "reply_to_id) VALUES(?,?,'question_answer',?,NULL,?,?)",
                    (room_id, owner_id, "answer to hidden question", time.time(),
                     prejoin_question_id)).lastrowid
                conn.commit()
            post_join = await call(port, owner["token"], "room_post", {
                "room": "pack-main", "body": "post-join message with attachments"})
            assert post_join.get("message_id"), post_join
            with sqlite3.connect(hub.DB_PATH) as conn:
                old_attachment = conn.execute(
                    "INSERT INTO attachments"
                    "(sha256,mime,size,original_name,uploader_id,room_id,message_id,created_at)"
                    " VALUES(?,?,?,?,?,?,?,?)",
                    ("c" * 64, "image/png", 1, "pre-join.png", external_id,
                     room_id, post_join["message_id"], member_created_at - 1)).lastrowid
                new_attachment = conn.execute(
                    "INSERT INTO attachments"
                    "(sha256,mime,size,original_name,uploader_id,room_id,message_id,created_at)"
                    " VALUES(?,?,?,?,?,?,?,?)",
                    ("d" * 64, "image/png", 1, "post-join.png", external_id,
                     room_id, post_join["message_id"], member_created_at + 1)).lastrowid
                conn.commit()
            external_read = await call(port, external["token"], "room_read_new", {
                "room": "pack-main", "since_id": 0, "limit": 50})
            external_message = next(
                (m for m in external_read.get("messages", [])
                 if m["id"] == post_join["message_id"]), None)
            assert external_message is not None, external_read
            assert [a["id"] for a in external_message["attachments"]] == [new_attachment], (
                old_attachment, external_message)
            hidden_answer = next(
                (m for m in external_read["messages"] if m["id"] == hidden_answer_id), None)
            assert hidden_answer is not None, external_read
            assert hidden_answer["reply_to_id"] is None, hidden_answer
            external_inbox = await call(port, external["token"], "inbox_pull", {
                "since_id": 0})
            inbox_hidden_answer = next(
                (m for m in external_inbox["messages"] if m["id"] == hidden_answer_id), None)
            assert inbox_hidden_answer is not None, external_inbox
            assert inbox_hidden_answer["reply_to_id"] is None, inbox_hidden_answer
            owner_read = await call(port, owner["token"], "room_read_new", {
                "room": "pack-main", "since_id": hidden_answer_id - 1, "limit": 10})
            owner_hidden_answer = next(
                (m for m in owner_read["messages"] if m["id"] == hidden_answer_id), None)
            assert owner_hidden_answer["reply_to_id"] == prejoin_question_id, owner_hidden_answer

            # The idempotency key and message must commit together. Inject a
            # key insert failure, then verify the failed send left no message
            # or attachment binding.
            idem_body = "inbox_send atomicity regression"
            with sqlite3.connect(hub.DB_PATH) as conn:
                owner_id = conn.execute(
                    "SELECT id FROM members WHERE name='owner'").fetchone()[0]
                room_id = conn.execute(
                    "SELECT id FROM rooms WHERE name='pack-main'").fetchone()[0]
                attachment_id = conn.execute(
                    "INSERT INTO attachments"
                    "(sha256,mime,size,original_name,uploader_id,room_id,message_id,created_at)"
                    " VALUES(?,?,?,?,?,?,NULL,?)",
                    ("a" * 64, "image/png", 1, "atomic.png", owner_id,
                     room_id, time.time())).lastrowid
                conn.commit()
            idem_args = {"room": "pack-main", "body": idem_body,
                         "op_key": "atomic-op-key", "ignore_new": True,
                         "attachment_ids": json.dumps([attachment_id])}
            with sqlite3.connect(hub.DB_PATH) as conn:
                conn.execute("""CREATE TRIGGER fail_message_op_key
                    BEFORE INSERT ON message_op_keys
                    BEGIN SELECT RAISE(ABORT, 'injected op_key failure'); END""")
                conn.commit()
            failed = await call(port, owner["token"], "inbox_send", idem_args)
            assert "error" in failed, failed
            with sqlite3.connect(hub.DB_PATH) as conn:
                conn.execute("DROP TRIGGER fail_message_op_key")
                conn.commit()
                leaked = conn.execute(
                    "SELECT COUNT(*) FROM messages WHERE author_id="
                    "(SELECT id FROM members WHERE name='owner') AND body=?",
                    (idem_body,)).fetchone()[0]
                keys = conn.execute(
                    "SELECT COUNT(*) FROM message_op_keys WHERE member_id="
                    "(SELECT id FROM members WHERE name='owner') AND op_key=?",
                    (idem_args["op_key"],)).fetchone()[0]
                attachment_message_id = conn.execute(
                    "SELECT message_id FROM attachments WHERE id=?",
                    (attachment_id,)).fetchone()[0]
            assert leaked == 0, f"failed inbox_send leaked {leaked} message(s)"
            assert keys == 0, f"failed inbox_send left {keys} idempotency key(s)"
            assert attachment_message_id is None, attachment_message_id

            sent = await call(port, owner["token"], "inbox_send", idem_args)
            assert sent.get("sent") is True and sent.get("message_id"), sent
            replay = await call(port, owner["token"], "inbox_send", idem_args)
            assert replay.get("message_id") == sent["message_id"], replay
            assert replay.get("deduplicated") is True, replay
            with sqlite3.connect(hub.DB_PATH) as conn:
                copies = conn.execute(
                    "SELECT COUNT(*) FROM messages WHERE author_id="
                    "(SELECT id FROM members WHERE name='owner') AND body=?",
                    (idem_body,)).fetchone()[0]
                key_message_id = conn.execute(
                    "SELECT message_id FROM message_op_keys WHERE member_id="
                    "(SELECT id FROM members WHERE name='owner') AND op_key=?",
                    (idem_args["op_key"],)).fetchone()[0]
                attachment_message_id = conn.execute(
                    "SELECT message_id FROM attachments WHERE id=?",
                    (attachment_id,)).fetchone()[0]
            assert copies == 1, f"idempotent sends persisted {copies} messages"
            assert key_message_id == sent["message_id"], (key_message_id, sent)
            assert attachment_message_id == sent["message_id"], attachment_message_id

            # Approval requests and questions must stay in the task's room,
            # including when old cross-room rows are present in the database.
            other_room = await call(port, dispatcher_token, "room_create", {
                "name": "pack-other"})
            isolation_task = await call(port, dispatcher_token, "task_create", {
                "room": "pack-main", "title": "[ROOM] room-bound approval",
                "body": "isolation regression", "assignee_name": "collab-agent"})
            isolation_task_id = isolation_task["task_id"]
            claimed = await call(port, agent["token"], "task_claim", {
                "task_id": isolation_task_id})
            assert claimed.get("claim_token"), claimed
            rule = await call(port, dispatcher_token, "rule_upsert", {
                "action": "[ROOM]", "target": "collab-agent", "effect": "allow",
                "source": "room isolation regression"})
            assert rule.get("rule_id"), rule

            cross_room_approval = await call(port, agent["token"], "room_post", {
                "room": "pack-other", "kind": "approval_request",
                "body": f"任务#{isolation_task_id} approve this request"})
            assert "error" in cross_room_approval, cross_room_approval
            question_payload = json.dumps(
                {"options": ["A", "B"], "allow_input": False})
            oversized_question = await call(port, agent["token"], "room_post", {
                "room": "pack-main", "kind": "question",
                "body": f"任务#{2**63} oversized reference",
                "payload": question_payload})
            assert "error" in oversized_question and "question must reference" in oversized_question["error"], (
                oversized_question)
            cross_room_question = await call(port, agent["token"], "room_post", {
                "room": "pack-other", "kind": "question",
                "body": f"任务#{isolation_task_id} ask a question",
                "payload": question_payload})
            assert "error" in cross_room_question, cross_room_question

            with sqlite3.connect(hub.DB_PATH) as conn:
                other_room_id = other_room["room_id"]
                task_room_id = conn.execute(
                    "SELECT room_id FROM tasks WHERE id=?",
                    (isolation_task_id,)).fetchone()[0]
                leaked_cross_room = conn.execute(
                    "SELECT COUNT(*) FROM messages WHERE room_id=? AND task_id=?"
                    " AND kind IN ('approval_request','question','decision')",
                    (other_room_id, isolation_task_id)).fetchone()[0]
                assert leaked_cross_room == 0, leaked_cross_room
                agent_id = conn.execute(
                    "SELECT id FROM members WHERE name='collab-agent'").fetchone()[0]
                # Model rows written by older Hub versions. State lookup must
                # ignore them rather than treating another room as task context.
                conn.execute(
                    "INSERT INTO messages(room_id,author_id,kind,body,task_id,created_at)"
                    " VALUES(?,?, 'approval_request', ?, NULL, ?)",
                    (other_room_id, agent_id,
                     f"legacy request for 任务#{isolation_task_id}", time.time()))
                conn.execute(
                    "INSERT INTO messages(room_id,author_id,kind,body,task_id,created_at,payload)"
                    " VALUES(?,?, 'question', ?, NULL, ?, ?)",
                    (other_room_id, agent_id,
                     f"legacy question for 任务#{isolation_task_id}", time.time(),
                     question_payload))
                conn.commit()
            conn = hub.db()
            try:
                approval_state = hub._approval_state(conn, isolation_task_id)
                question_state = hub._question_state(conn, isolation_task_id)
            finally:
                conn.close()
            assert approval_state == (None, None), approval_state
            assert question_state == (None, None), question_state

            same_room_approval = await call(port, agent["token"], "room_post", {
                "room": "pack-main", "kind": "approval_request",
                "body": f"任务#{isolation_task_id} approve this request"})
            assert same_room_approval.get("auto_decision") == "allow", same_room_approval
            same_room_question = await call(port, agent["token"], "room_post", {
                "room": "pack-main", "kind": "question",
                "body": f"任务#{isolation_task_id} ask a question",
                "payload": question_payload})
            assert same_room_question.get("message_id"), same_room_question
            with sqlite3.connect(hub.DB_PATH) as conn:
                decision_rooms = conn.execute(
                    "SELECT DISTINCT room_id FROM messages WHERE task_id=? AND kind='decision'",
                    (isolation_task_id,)).fetchall()
                question_room = conn.execute(
                    "SELECT room_id FROM messages WHERE id=?",
                    (same_room_question["message_id"],)).fetchone()[0]
            assert {row[0] for row in decision_rooms} == {task_room_id}, decision_rooms
            assert question_room == task_room_id, question_room

            # Task/card/audit writes from template_fire share one transaction.
            template_name = "atomic-fire-regression"
            template_title = "Atomic template fire regression"
            saved_template = await call(port, dispatcher_token, "template_upsert", {
                "name": template_name, "title_tpl": template_title,
                "body_tpl": "transaction regression"})
            assert saved_template.get("template_id"), saved_template
            with sqlite3.connect(hub.DB_PATH) as conn:
                conn.execute("""CREATE TRIGGER fail_template_fire_audit
                    BEFORE INSERT ON audit WHEN NEW.action='template_fire'
                    BEGIN SELECT RAISE(ABORT, 'injected template_fire audit failure'); END""")
                conn.commit()
            failed_fire = await call(port, dispatcher_token, "template_fire", {
                "name": template_name, "room": "pack-main"})
            assert "error" in failed_fire, failed_fire
            with sqlite3.connect(hub.DB_PATH) as conn:
                conn.execute("DROP TRIGGER fail_template_fire_audit")
                conn.commit()
                leaked_tasks = conn.execute(
                    "SELECT COUNT(*) FROM tasks WHERE title=?", (template_title,)).fetchone()[0]
                leaked_cards = conn.execute(
                    "SELECT COUNT(*) FROM messages WHERE kind='task_card' AND body LIKE ?",
                    (f"%{template_title}%",)).fetchone()[0]
                leaked_create_audits = conn.execute(
                    "SELECT COUNT(*) FROM audit WHERE action='task_create' AND detail LIKE ?",
                    (f"%{template_title}%",)).fetchone()[0]
            assert (leaked_tasks, leaked_cards, leaked_create_audits) == (0, 0, 0), (
                leaked_tasks, leaked_cards, leaked_create_audits)
            fired = await call(port, dispatcher_token, "template_fire", {
                "name": template_name, "room": "pack-main"})
            assert fired.get("task_id") and fired.get("template") == template_name, fired
            with sqlite3.connect(hub.DB_PATH) as conn:
                committed_task = conn.execute(
                    "SELECT COUNT(*) FROM tasks WHERE id=? AND title=?",
                    (fired["task_id"], template_title)).fetchone()[0]
                committed_card = conn.execute(
                    "SELECT COUNT(*) FROM messages WHERE task_id=? AND kind='task_card'",
                    (fired["task_id"],)).fetchone()[0]
                committed_audits = conn.execute(
                    "SELECT COUNT(*) FROM audit WHERE action IN ('task_create','template_fire')"
                    " AND detail LIKE ?", (f"%{fired['task_id']}%",)).fetchone()[0]
                duplicate_tasks = conn.execute(
                    "SELECT COUNT(*) FROM tasks WHERE title=?", (template_title,)).fetchone()[0]
            assert (committed_task, committed_card, committed_audits, duplicate_tasks) == (
                1, 1, 2, 1), (committed_task, committed_card, committed_audits,
                               duplicate_tasks)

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

            # Budget and deadline validation use valid, unused owner-authored
            # sources so source validation cannot mask either boundary check.
            invalid_budget_source = await call(port, owner["token"], "room_post", {
                "room": "pack-main", "body": "valid source for invalid budget"})
            with sqlite3.connect(hub.DB_PATH) as conn:
                runs_before = conn.execute(
                    "SELECT COUNT(*) FROM collaboration_runs").fetchone()[0]
            invalid_budget = await call(port, owner["token"], "collaboration_run_create", {
                **args, "source_message_id": invalid_budget_source["message_id"],
                "max_calls": 0})
            assert "error" in invalid_budget, invalid_budget
            with sqlite3.connect(hub.DB_PATH) as conn:
                runs_after_budget = conn.execute(
                    "SELECT COUNT(*) FROM collaboration_runs").fetchone()[0]
            assert runs_after_budget == runs_before, (runs_before, runs_after_budget)

            invalid_deadline_source = await call(port, owner["token"], "room_post", {
                "room": "pack-main", "body": "valid source for short deadline"})
            invalid_deadline = await call(port, owner["token"], "collaboration_run_create", {
                **args, "source_message_id": invalid_deadline_source["message_id"],
                "deadline_seconds": 59})
            assert "error" in invalid_deadline, invalid_deadline
            with sqlite3.connect(hub.DB_PATH) as conn:
                runs_after_deadline = conn.execute(
                    "SELECT COUNT(*) FROM collaboration_runs").fetchone()[0]
            assert runs_after_deadline == runs_before, (runs_before, runs_after_deadline)
            return {"run_id": run["id"], "task_id": task_id}

        result = asyncio.run(scenario())
        print("PASS owner-scoped collaboration reservation MCP tools", result)


if __name__ == "__main__":
    main()
