#!/usr/bin/env python3
"""Generic task-artifact lifecycle regressions through the real MCP surface."""
import asyncio
import base64
import hashlib
import importlib.util
import json
import os
import socket
import sqlite3
import tempfile
import threading
import time

from fastmcp import Client
from fastmcp.client.transports import StreamableHttpTransport

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location(
    "pack_hub_task_artifact_test", os.path.join(HERE, "hub.py"))
hub = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(hub)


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


def artifact_ref(artifact):
    return {
        "kind": "file",
        "artifact_id": artifact["artifact_id"],
        "run_id": artifact["run_id"],
        "fence": artifact["fence"],
        "revision": artifact["revision"],
        "sha256": artifact["sha256"],
    }


def envelope(artifact, summary="artifact ready"):
    return {"verdict": "done", "summary": summary,
            "artifacts": [artifact_ref(artifact)]}


async def run_checks(port, dispatcher_token, a_token, b_token):
    dispatcher = lambda name, args: call(port, dispatcher_token, name, args)
    member_a = lambda name, args: call(port, a_token, name, args)
    member_b = lambda name, args: call(port, b_token, name, args)

    created = await dispatcher("task_create", {
        "room": "pack-main", "title": "generic artifact lifecycle",
        "body": "artifact regression", "assignee_name": "artifact-member-a"})
    task_id = created["task_id"]

    first_claim = await member_a("task_claim", {"task_id": task_id})
    first_token = first_claim["claim_token"]
    first_run = await member_a("run_start", {
        "task_id": task_id, "claim_token": first_token})
    payload = b"PACK artifact regression\x00\xff\r\n"
    encoded = base64.b64encode(payload).decode("ascii")
    first_put_args = {
        "task_id": task_id, "claim_token": first_token,
        "run_id": first_run["run_id"], "fence": first_run["fence"],
        "filename": "outputs/result.bin", "mime": "application/octet-stream",
        "data_base64": encoded, "idempotency_key": "attempt-1-result"}

    first = await member_a("task_artifact_put", first_put_args)
    assert first["revision"] == 1 and first["supersedes_id"] is None, first
    assert first["sha256"] == hashlib.sha256(payload).hexdigest(), first
    repeated = await member_a("task_artifact_put", first_put_args)
    assert repeated["artifact_id"] == first["artifact_id"]
    assert repeated["revision"] == 1 and repeated["deduplicated"] is True, repeated
    conflict = await member_a("task_artifact_put", {
        **first_put_args,
        "data_base64": base64.b64encode(payload + b"changed").decode("ascii")})
    assert "error" in conflict and "idempotency_key conflicts" in conflict["error"], conflict

    listed = await member_a("task_artifact_list", {"task_id": task_id})
    assert len(listed["artifacts"]) == 1, listed
    fetched = await member_a("task_artifact_get", {"artifact_id": first["artifact_id"]})
    assert base64.b64decode(fetched["data_base64"]) == payload, fetched
    assert hashlib.sha256(base64.b64decode(fetched["data_base64"])).hexdigest() == fetched["sha256"]

    # Integrity is checked against both stored size and content hash on read.
    blob = hub._task_artifact_path(first["sha256"])
    with open(blob, "wb") as stream:
        stream.write(b"corrupted")
    corrupted = await member_a("task_artifact_get", {"artifact_id": first["artifact_id"]})
    assert "error" in corrupted and "integrity" in corrupted["error"], corrupted

    completed1 = await member_a("task_complete", {
        "task_id": task_id, "claim_token": first_token,
        "result": "first artifact revision", "envelope": envelope(first)})
    assert completed1["status"] == "review", completed1
    rejected = await dispatcher("task_review", {
        "task_id": task_id, "approve": False, "note": "retry with a new revision"})
    assert rejected["status"] == "open", rejected

    # Keep the test deterministic without waiting through the production backoff.
    conn = hub.db()
    conn.execute("UPDATE tasks SET next_claim_at=0 WHERE id=?", (task_id,))
    conn.commit()
    conn.close()

    second_claim = await member_a("task_claim", {"task_id": task_id})
    second_token = second_claim["claim_token"]
    second_run = await member_a("run_start", {
        "task_id": task_id, "claim_token": second_token})
    stale_upload = await member_a("task_artifact_put", {
        **first_put_args, "claim_token": second_token,
        "run_id": first_run["run_id"], "fence": first_run["fence"],
        "idempotency_key": "stale-run-upload"})
    assert "error" in stale_upload and "stale or inactive run" in stale_upload["error"], stale_upload

    stale_reference = await member_a("task_complete", {
        "task_id": task_id, "claim_token": second_token,
        "result": "must reject stale artifact", "envelope": envelope(first, "stale")})
    assert "error" in stale_reference and "stale or mismatched run binding" in stale_reference["error"], stale_reference
    conn = hub.db()
    current = conn.execute("SELECT status FROM tasks WHERE id=?", (task_id,)).fetchone()
    assert current["status"] == "claimed", dict(current)
    conn.close()

    second = await member_a("task_artifact_put", {
        "task_id": task_id, "claim_token": second_token,
        "run_id": second_run["run_id"], "fence": second_run["fence"],
        "filename": "result.bin", "mime": "application/octet-stream",
        "data_base64": encoded, "idempotency_key": "attempt-2-result"})
    assert second["revision"] == 2 and second["supersedes_id"] == first["artifact_id"], second
    # Re-uploading the same bytes repairs the corrupted content-addressed blob.
    repaired = await member_a("task_artifact_get", {"artifact_id": first["artifact_id"]})
    assert base64.b64decode(repaired["data_base64"]) == payload, repaired

    transfer = await member_a("task_transfer", {
        "task_id": task_id, "claim_token": second_token,
        "to_member": "artifact-member-b", "reason": "transfer regression"})
    assert transfer["transfer_status"] == "pending", transfer
    accepted = await member_b("task_accept_transfer", {"task_id": task_id})
    assert accepted.get("claim_token"), accepted
    old_holder_upload = await member_a("task_artifact_put", {
        "task_id": task_id, "claim_token": second_token,
        "run_id": second_run["run_id"], "fence": second_run["fence"],
        "filename": "result.bin", "mime": "application/octet-stream",
        "data_base64": encoded, "idempotency_key": "old-holder-after-transfer"})
    assert "error" in old_holder_upload, old_holder_upload

    third_run = await member_b("run_start", {
        "task_id": task_id, "claim_token": accepted["claim_token"]})
    payload3 = b"transferred-holder result v3\n"
    third = await member_b("task_artifact_put", {
        "task_id": task_id, "claim_token": accepted["claim_token"],
        "run_id": third_run["run_id"], "fence": third_run["fence"],
        "filename": "result.bin", "mime": "application/octet-stream",
        "data_base64": base64.b64encode(payload3).decode("ascii"),
        "idempotency_key": "transfer-run-result"})
    assert third["revision"] == 3 and third["supersedes_id"] == second["artifact_id"], third
    fetched3 = await member_b("task_artifact_get", {"artifact_id": third["artifact_id"]})
    assert base64.b64decode(fetched3["data_base64"]) == payload3, fetched3

    final = await member_b("task_complete", {
        "task_id": task_id, "claim_token": accepted["claim_token"],
        "result": "transferred holder completed", "envelope": envelope(third, "v3 ready")})
    assert final["status"] == "review", final
    approved = await dispatcher("task_review", {
        "task_id": task_id, "approve": True, "note": "artifact revisions verified"})
    assert approved["status"] == "done", approved

    history = await member_b("task_artifact_list", {"task_id": task_id})
    versions = history["artifacts"]
    assert [row["revision"] for row in versions] == [1, 2, 3], versions
    assert [row["supersedes_id"] for row in versions] == [None, first["artifact_id"], second["artifact_id"]], versions
    assert [row["fence"] for row in versions] == [first_run["fence"], second_run["fence"], third_run["fence"]], versions

    # The database itself rejects mutation/removal of bound metadata.
    conn = hub.db()
    for statement in (
        ("UPDATE task_artifacts SET revision=99 WHERE id=?", (first["artifact_id"],)),
        ("DELETE FROM task_artifacts WHERE id=?", (first["artifact_id"],)),
    ):
        try:
            conn.execute(statement[0], statement[1])
        except sqlite3.IntegrityError as exc:
            assert "immutable" in str(exc), str(exc)
            conn.rollback()
        else:
            raise AssertionError(f"artifact metadata mutation was allowed: {statement[0]}")
    conn.close()

    return {"task_id": task_id, "versions": len(versions),
            "revision_fences": [row["fence"] for row in versions],
            "transfer_id": transfer["transfer_id"]}


def main():
    with tempfile.TemporaryDirectory(prefix="pack-hub-artifacts-") as temp:
        hub.BASE = temp
        hub.DB_PATH = os.path.join(temp, "pack.db")
        hub.ATTACH_DIR = os.path.join(temp, "attachments")
        hub.TASK_ARTIFACT_DIR = os.path.join(temp, "task-artifacts")
        hub.init()
        dispatcher_token = open(os.path.join(temp, ".dispatcher_token"), encoding="utf-8").read().strip()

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

        async def register(name):
            return await call(port, dispatcher_token, "member_register", {"name": name})
        a = asyncio.run(register("artifact-member-a"))
        b = asyncio.run(register("artifact-member-b"))
        result = asyncio.run(run_checks(port, dispatcher_token, a["token"], b["token"]))
        print("PASS generic task artifact storage, immutable revisions, fences, and transfer", result)


if __name__ == "__main__":
    main()
