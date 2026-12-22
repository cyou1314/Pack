#!/usr/bin/env python3
"""Desktop lock semantics against the real in-process Hub: legacy unfenced
clients, fenced generations, verified snapshots, every auto-release exit and
the legacy-table migration. No real desktop, no real accounts."""
import asyncio
import json
import os
from pathlib import Path
import re
import sqlite3
import tempfile
import threading
import time

import hub
from hub import sweep_once as real_sweep
from test_collaboration_tools import call, free_port, wait_port

PASSED, FAILED = [], []


def check(name, cond, extra=""):
    (PASSED if cond else FAILED).append(name)
    print(("PASS " if cond else "FAIL ") + name + (f" | {extra}" if extra else ""))


def raw_row():
    with closing_row() as conn:
        return conn.execute(
            "SELECT holder, task_id, generation, fenced FROM desktop_lock WHERE id=1"
        ).fetchone()


class closing_row:
    def __enter__(self):
        conn = sqlite3.connect(hub.DB_PATH)
        conn.row_factory = sqlite3.Row
        return conn

    def __exit__(self, *exc):
        return False


def member_row(name):
    with closing_row() as conn:
        return conn.execute("SELECT * FROM members WHERE name=?", (name,)).fetchone()


def me_of(name):
    row = member_row(name)
    return {"role": "member", "name": row["name"], "id": row["id"],
            "token_hash": row["token_hash"], "kind": row["kind"]}


def verified(me, task_id, claim_token, generation):
    conn = hub.db()
    try:
        return hub._desktop_verified_snapshot(conn, me, task_id, claim_token, generation)
    finally:
        conn.close()


def expect_error(name, result, needle):
    text = json.dumps(result, ensure_ascii=False)
    check(name, "error" in result and needle in text, text[:120])


async def new_claimed_task(port, dispatcher, member, token, title):
    task = await call(port, dispatcher, "task_create", {
        "room": "pack-main", "title": title, "body": "desktop lock drill",
        "assignee_name": member})
    tid = task["task_id"]
    claim = await call(port, token, "task_claim", {"task_id": tid})
    return tid, claim["claim_token"]


async def scenario(port, dispatcher):
    alice = (await call(port, dispatcher, "member_register", {"name": "alice"}))["token"]
    bob = (await call(port, dispatcher, "member_register", {"name": "bob"}))["token"]

    status = await call(port, alice, "desktop_status", {})
    check("status free at start", status.get("held") is False, str(status))

    # --- legacy unfenced client -------------------------------------------
    t1, tok1 = await new_claimed_task(port, dispatcher, "alice", alice, "legacy")
    acq = await call(port, alice, "desktop_acquire", {"task_id": t1, "claim_token": tok1})
    gen1 = acq.get("generation", "")
    check("legacy acquire holds", acq.get("held") is True and acq.get("fenced") is False
          and re.fullmatch(r"[a-f0-9]{32}", gen1 or ""), str(acq))
    again = await call(port, alice, "desktop_acquire", {"task_id": t1, "claim_token": tok1})
    check("legacy re-acquire idempotent", again.get("idempotent") is True
          and again.get("acquired_at") == acq.get("acquired_at")
          and again.get("generation") == gen1, str(again))
    status = await call(port, bob, "desktop_status", {})
    check("status shows holder", status.get("holder") == "alice" and status.get("task_id") == t1,
          str(status))

    t2, tok2 = await new_claimed_task(port, dispatcher, "bob", bob, "contender")
    busy = await call(port, bob, "desktop_acquire", {"task_id": t2, "claim_token": tok2})
    expect_error("second member gets desktop_busy", busy, "desktop_busy")
    expect_error("acquire wrong token refused",
                 await call(port, alice, "desktop_acquire", {"task_id": t1, "claim_token": "bogus"}),
                 "claim_token")
    expect_error("acquire other member's task refused",
                 await call(port, bob, "desktop_acquire", {"task_id": t1, "claim_token": tok1}),
                 "not the current holder")
    expect_error("dispatcher acquire refused",
                 await call(port, dispatcher, "desktop_acquire", {"task_id": t1, "claim_token": tok1}),
                 "members holding a task")
    expect_error("mode switch to fenced refused",
                 await call(port, alice, "desktop_acquire",
                            {"task_id": t1, "claim_token": tok1, "fenced": True}),
                 "desktop lock mode mismatch")

    released = await call(port, alice, "desktop_release", {"task_id": t1, "claim_token": tok1})
    check("legacy release", released.get("released") is True and released.get("was_task_id") == t1,
          str(released))
    row = raw_row()
    check("release clears generation and fence",
          row["holder"] is None and row["generation"] is None and row["fenced"] == 0, str(dict(row)))
    idle = await call(port, alice, "desktop_release", {"task_id": t1, "claim_token": tok1})
    check("release on free lock is a no-op",
          idle.get("held") is False and idle.get("released") is False, str(idle))

    # --- fenced client ----------------------------------------------------
    fenced = await call(port, alice, "desktop_acquire",
                        {"task_id": t1, "claim_token": tok1, "fenced": True})
    gen = fenced.get("generation", "")
    check("fenced acquire holds", fenced.get("held") is True and fenced.get("fenced") is True
          and re.fullmatch(r"[a-f0-9]{32}", gen or ""), str(fenced))
    repeat = await call(port, alice, "desktop_acquire",
                        {"task_id": t1, "claim_token": tok1, "fenced": True})
    check("fenced re-acquire keeps generation",
          repeat.get("idempotent") is True and repeat.get("generation") == gen, str(repeat))
    expect_error("mode switch to unfenced refused",
                 await call(port, alice, "desktop_acquire", {"task_id": t1, "claim_token": tok1}),
                 "desktop lock mode mismatch")

    snap = await call(port, alice, "desktop_status",
                      {"task_id": t1, "claim_token": tok1, "generation": gen})
    check("verified snapshot", snap.get("verified") is True and snap.get("held") is True
          and snap.get("fenced") is True and snap.get("generation") == gen
          and snap.get("holder") == "alice" and snap.get("task_id") == t1, str(snap))
    expect_error("verified wrong generation",
                 await call(port, alice, "desktop_status",
                            {"task_id": t1, "claim_token": tok1, "generation": "0" * 32}),
                 "desktop authorization invalid")
    expect_error("verified without generation",
                 await call(port, alice, "desktop_status", {"task_id": t1, "claim_token": tok1}),
                 "desktop authorization invalid")
    expect_error("verified wrong claim token",
                 await call(port, alice, "desktop_status",
                            {"task_id": t1, "claim_token": "bogus", "generation": gen}),
                 "desktop authorization invalid")
    expect_error("verified by another member",
                 await call(port, bob, "desktop_status",
                            {"task_id": t1, "claim_token": tok1, "generation": gen}),
                 "desktop authorization invalid")
    expect_error("verified by dispatcher",
                 await call(port, dispatcher, "desktop_status",
                            {"task_id": t1, "claim_token": tok1, "generation": gen}),
                 "desktop authorization invalid")
    check("public status still masks nothing for members",
          (await call(port, bob, "desktop_status", {})).get("holder") == "alice")

    expect_error("fenced release without generation",
                 await call(port, alice, "desktop_release", {"task_id": t1, "claim_token": tok1}),
                 "desktop lock generation required")
    expect_error("fenced release wrong generation",
                 await call(port, alice, "desktop_release",
                            {"task_id": t1, "claim_token": tok1, "generation": "0" * 32}),
                 "desktop lock generation mismatch")
    expect_error("fenced release other task",
                 await call(port, bob, "desktop_release",
                            {"task_id": t2, "claim_token": tok2, "generation": gen}),
                 "held by another task")
    released = await call(port, alice, "desktop_release",
                          {"task_id": t1, "claim_token": tok1, "generation": gen})
    check("fenced release with generation", released.get("released") is True, str(released))
    expect_error("old generation cannot verify after release",
                 await call(port, alice, "desktop_status",
                            {"task_id": t1, "claim_token": tok1, "generation": gen}),
                 "desktop authorization invalid")

    # --- read-only helper never mutates and rejects outsiders -------------
    fenced = await call(port, alice, "desktop_acquire",
                        {"task_id": t1, "claim_token": tok1, "fenced": True})
    gen = fenced["generation"]
    before = dict(raw_row())
    direct = verified(me_of("alice"), t1, tok1, gen)
    after = dict(raw_row())
    check("helper is read-only", before == after and direct.get("verified") is True, str(direct))
    outsider = dict(me_of("alice"), token_hash="0" * 64)
    for label, me in [("stale token hash", outsider),
                      ("external member", dict(me_of("alice"), kind="external")),
                      ("dispatcher", dict(me_of("alice"), role="dispatcher")),
                      ("wrong member", me_of("bob"))]:
        try:
            verified(me, t1, tok1, gen)
            check(f"helper rejects {label}", False, "no error")
        except ValueError as exc:
            check(f"helper rejects {label}", "desktop authorization invalid" in str(exc), str(exc))

    # --- lease gate -------------------------------------------------------
    with closing_row() as conn:
        conn.execute("UPDATE tasks SET lease_expires=? WHERE id=?", (time.time() - 5, t1))
        conn.commit()
    expect_error("expired lease cannot verify",
                 await call(port, alice, "desktop_status",
                            {"task_id": t1, "claim_token": tok1, "generation": gen}),
                 "desktop authorization invalid")
    expect_error("expired lease cannot re-acquire",
                 await call(port, alice, "desktop_acquire",
                            {"task_id": t1, "claim_token": tok1, "fenced": True}),
                 "desktop authorization invalid")
    with closing_row() as conn:
        conn.execute("UPDATE tasks SET lease_expires=? WHERE id=?", (time.time() + 600, t1))
        conn.commit()
    still = await call(port, alice, "desktop_status",
                       {"task_id": t1, "claim_token": tok1, "generation": gen})
    check("live lease verifies again", still.get("verified") is True, str(still))

    # --- every auto-release exit clears the fence -------------------------
    async def hold_then(exit_name, exit_call):
        held = await call(port, alice, "desktop_acquire",
                          {"task_id": t1, "claim_token": tok1, "fenced": True})
        assert held.get("held") is True, held
        result = await exit_call()
        assert "error" not in result, (exit_name, result)
        status = await call(port, dispatcher, "desktop_status", {})
        row = raw_row()
        check(f"auto release on {exit_name}",
              status.get("held") is False and row["holder"] is None
              and row["generation"] is None and row["fenced"] == 0,
              f"{status} {dict(row)}")

    await hold_then("complete", lambda: call(port, alice, "task_complete", {
        "task_id": t1, "claim_token": tok1, "result": "done"}))
    tid, tok = await new_claimed_task(port, dispatcher, "alice", alice, "block exit")
    t1, tok1 = tid, tok
    await hold_then("block", lambda: call(port, alice, "task_block", {
        "task_id": t1, "claim_token": tok1, "reason": "drill"}))
    t1, tok1 = await new_claimed_task(port, dispatcher, "alice", alice, "cancel exit")
    await hold_then("cancel", lambda: call(port, dispatcher, "task_cancel", {"task_id": t1}))
    t1, tok1 = await new_claimed_task(port, dispatcher, "alice", alice, "transfer exit")
    await hold_then("transfer", lambda: call(port, alice, "task_transfer", {
        "task_id": t1, "claim_token": tok1, "to_member": "bob", "reason": "drill"}))
    t1, tok1 = await new_claimed_task(port, dispatcher, "bob", bob, "remove exit")
    held = await call(port, bob, "desktop_acquire",
                      {"task_id": t1, "claim_token": tok1, "fenced": True})
    check("bob holds before removal", held.get("held") is True, str(held))
    removed = await call(port, dispatcher, "member_remove", {"name": "bob"})
    assert "error" not in removed, removed
    row = raw_row()
    check("auto release on member removal",
          (await call(port, dispatcher, "desktop_status", {})).get("held") is False
          and row["generation"] is None and row["fenced"] == 0, str(dict(row)))

    t1, tok1 = await new_claimed_task(port, dispatcher, "alice", alice, "sweeper exit")
    hub.sweep_once = real_sweep
    held = await call(port, alice, "desktop_acquire",
                      {"task_id": t1, "claim_token": tok1, "fenced": True})
    check("alice holds before sweep", held.get("held") is True, str(held))
    with closing_row() as conn:
        conn.execute("UPDATE tasks SET lease_expires=? WHERE id=?", (time.time() - 5, t1))
        conn.commit()
    hub.sweep_once()
    row = raw_row()
    check("auto release on lease sweep",
          (await call(port, dispatcher, "desktop_status", {})).get("held") is False
          and row["generation"] is None and row["fenced"] == 0, str(dict(row)))

    # --- dispatcher force release on a fenced lock ------------------------
    t1, tok1 = await new_claimed_task(port, dispatcher, "alice", alice, "force release")
    held = await call(port, alice, "desktop_acquire",
                      {"task_id": t1, "claim_token": tok1, "fenced": True})
    forced = await call(port, dispatcher, "desktop_release", {})
    row = raw_row()
    check("dispatcher force release clears the fence",
          held.get("held") is True and forced.get("released") is True
          and row["holder"] is None and row["generation"] is None and row["fenced"] == 0,
          f"{forced} {dict(row)}")

    # --- the three remaining auto-release reasons share one helper ---------
    for reason in ("orphan_on_claim", "team_receipt_unknown", "max_attempts"):
        t1, tok1 = await new_claimed_task(port, dispatcher, "alice", alice, f"{reason} exit")
        held = await call(port, alice, "desktop_acquire",
                          {"task_id": t1, "claim_token": tok1, "fenced": True})
        check(f"alice holds before {reason}", held.get("held") is True, str(held))
        conn = hub.db()
        try:
            released = hub._desktop_release_for_task(conn, t1, "sweeper", reason)
            conn.commit()
        finally:
            conn.close()
        row = raw_row()
        check(f"auto release on {reason}",
              released is True
              and (await call(port, dispatcher, "desktop_status", {})).get("held") is False
              and row["generation"] is None and row["fenced"] == 0,
              f"{released} {dict(row)}")

    # --- concurrent acquire: exactly one winner ---------------------------
    ta, toka = await new_claimed_task(port, dispatcher, "alice", alice, "race a")
    tb, tokb = await new_claimed_task(port, dispatcher, "alice", alice, "race b")
    results = await asyncio.gather(
        call(port, alice, "desktop_acquire", {"task_id": ta, "claim_token": toka, "fenced": True}),
        call(port, alice, "desktop_acquire", {"task_id": tb, "claim_token": tokb, "fenced": True}))
    winners = [r for r in results if r.get("held") is True]
    losers = [r for r in results if "desktop_busy" in json.dumps(r, ensure_ascii=False)]
    check("concurrent acquire has one winner", len(winners) == 1 and len(losers) == 1, str(results))
    await call(port, dispatcher, "desktop_release", {})


def legacy_migration():
    """An old database without generation/fenced must migrate in place and its
    already-held lock must stay usable by legacy clients until released."""
    with tempfile.TemporaryDirectory(prefix="pack-desktop-legacy-") as temp:
        hub.BASE = temp
        hub.DB_PATH = os.path.join(temp, "pack.db")
        hub.ATTACH_DIR = os.path.join(temp, "attachments")
        hub.init()
        with closing_row() as conn:
            conn.execute("DROP TABLE desktop_lock")
            conn.execute("CREATE TABLE desktop_lock(id INTEGER PRIMARY KEY CHECK(id=1), "
                         "holder TEXT, task_id INTEGER, acquired_at REAL)")
            conn.execute("INSERT INTO desktop_lock(id, holder, task_id, acquired_at) "
                         "VALUES(1,'legacy-member',1,?)", (time.time(),))
            conn.commit()
        hub.init()
        with closing_row() as conn:
            cols = {r["name"] for r in conn.execute("PRAGMA table_info(desktop_lock)")}
            row = conn.execute("SELECT * FROM desktop_lock WHERE id=1").fetchone()
        check("legacy table migrated", {"generation", "fenced"} <= cols, str(sorted(cols)))
        check("legacy held row preserved",
              row["holder"] == "legacy-member" and row["task_id"] == 1
              and row["generation"] is None and row["fenced"] == 0, str(dict(row)))
        with closing_row() as conn:
            conn.execute("UPDATE desktop_lock SET holder=NULL, task_id=NULL, acquired_at=NULL "
                         "WHERE id=1")
            conn.commit()
        row = raw_row()
        check("legacy row releasable", row["holder"] is None and row["fenced"] == 0, str(dict(row)))


def main():
    port = free_port()
    with tempfile.TemporaryDirectory(prefix="pack-desktop-lock-") as temp:
        hub.BASE = temp
        hub.DB_PATH = os.path.join(temp, "pack.db")
        hub.ATTACH_DIR = os.path.join(temp, "attachments")
        hub.init()
        dispatcher = Path(temp, ".dispatcher_token").read_text(encoding="utf-8").strip()
        # Keep the lease-gate assertions deterministic: the background sweeper
        # must not reclaim the task while those checks run.
        hub.sweep_once = lambda: None
        server = hub.build_server()
        thread = threading.Thread(target=server.run, kwargs={
            "transport": "http", "host": "127.0.0.1", "port": port, "path": "/mcp"}, daemon=True)
        thread.start()
        if not wait_port(port):
            raise AssertionError("desktop lock test Hub did not start")
        asyncio.run(scenario(port, dispatcher))
    legacy_migration()
    print(f"\n{len(PASSED)} passed, {len(FAILED)} failed")
    if FAILED:
        raise SystemExit("FAILED: " + ", ".join(FAILED))
    print("PASS desktop lock semantics (legacy, fenced, verified, auto-release, migration)")


if __name__ == "__main__":
    main()
