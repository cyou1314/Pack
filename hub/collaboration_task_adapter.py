"""Fail-closed binding between collaboration DAG steps and native Hub tasks.

This adapter creates metadata-only, blocked task placeholders. It deliberately
does not dispatch Providers, expose task claims, or copy source-message content.
Every linked task is immutable through legacy Hub task APIs until a future
collaboration-aware execution adapter authorizes a specific transition.
"""
import uuid

import collaboration_store


SCHEMA = """
CREATE TABLE IF NOT EXISTS collaboration_task_links (
    run_id TEXT NOT NULL,
    step_key TEXT NOT NULL,
    task_id INTEGER NOT NULL UNIQUE REFERENCES tasks(id) ON DELETE RESTRICT,
    created_at REAL NOT NULL,
    PRIMARY KEY(run_id, step_key),
    FOREIGN KEY(run_id, step_key)
        REFERENCES collaboration_steps(run_id, step_key) ON DELETE RESTRICT
);
CREATE TABLE IF NOT EXISTS collaboration_task_mutations (
    task_id INTEGER PRIMARY KEY REFERENCES tasks(id) ON DELETE RESTRICT,
    run_id TEXT NOT NULL,
    step_key TEXT NOT NULL,
    action TEXT NOT NULL CHECK(action IN ('activate','claim','working','cancel')),
    actor_id INTEGER REFERENCES members(id) ON DELETE RESTRICT,
    fence TEXT,
    created_at REAL NOT NULL,
    FOREIGN KEY(run_id, step_key)
        REFERENCES collaboration_task_links(run_id, step_key) ON DELETE RESTRICT
);
CREATE TRIGGER IF NOT EXISTS collaboration_task_link_validate
BEFORE INSERT ON collaboration_task_links
BEGIN
    SELECT CASE WHEN NOT EXISTS (
        SELECT 1
        FROM collaboration_runs r
        JOIN collaboration_steps s
          ON s.run_id=r.id AND s.step_key=NEW.step_key
        JOIN tasks t ON t.id=NEW.task_id
        WHERE r.id=NEW.run_id AND r.status='active'
          AND s.status='pending'
          AND NOT EXISTS (
              SELECT 1 FROM collaboration_task_links l
              WHERE l.run_id=NEW.run_id AND l.step_key=NEW.step_key
          )
          AND NOT EXISTS (
              SELECT 1 FROM collaboration_task_links l WHERE l.task_id=NEW.task_id
          )
          AND t.room_id=r.room_id AND t.created_by=r.owner_id
          AND t.assignee=s.member_id
          AND t.status='blocked'
          AND t.fail_class='collaboration_hold'
          AND t.claim_token IS NULL AND t.lease_expires IS NULL
          AND t.attempts=0 AND t.result IS NULL
          AND t.envelope IS NULL AND t.review_note IS NULL
          AND t.next_claim_at IS NULL AND t.sched_at IS NULL
          AND t.urgent=0
          AND t.title=('[Collaboration reservation] ' || s.role || ' / ' || s.step_key)
          AND t.body=('Metadata-only placeholder for a Pack collaboration run. '
              || 'Execution is disabled; do not claim or execute this task. '
              || 'Run ID: ' || r.id || '; Step: ' || s.step_key || '; Role: ' || s.role || '.')
    ) THEN RAISE(ABORT, 'invalid collaboration task link') END;
END;
CREATE TRIGGER IF NOT EXISTS collaboration_task_link_immutable_update
BEFORE UPDATE ON collaboration_task_links
BEGIN
    SELECT RAISE(ABORT, 'collaboration task links are immutable');
END;
CREATE TRIGGER IF NOT EXISTS collaboration_task_link_immutable_delete
BEFORE DELETE ON collaboration_task_links
BEGIN
    SELECT RAISE(ABORT, 'collaboration task links are immutable');
END;
CREATE TRIGGER IF NOT EXISTS collaboration_task_mutation_validate
BEFORE INSERT ON collaboration_task_mutations
BEGIN
    SELECT CASE WHEN NOT EXISTS (
        SELECT 1
        FROM collaboration_task_links l
        JOIN collaboration_runs r ON r.id=l.run_id
        JOIN collaboration_steps s
          ON s.run_id=l.run_id AND s.step_key=l.step_key
        JOIN tasks t ON t.id=l.task_id
        WHERE l.run_id=NEW.run_id AND l.step_key=NEW.step_key
          AND l.task_id=NEW.task_id
          AND (
              (NEW.action='cancel'
               AND r.status IN ('succeeded','failed','cancelled','expired')
               AND t.status IN ('blocked','open','claimed','working','review'))
              OR
              (NEW.action='activate'
               AND r.status='active' AND r.task_claims_enabled=1
               AND s.status='pending'
               AND t.status='blocked' AND t.fail_class='collaboration_hold'
               AND NEW.actor_id=r.owner_id AND NEW.fence IS NULL)
              OR
              (NEW.action='claim'
               AND r.status='active' AND r.task_claims_enabled=1
               AND s.status='running' AND s.fence=NEW.fence
               AND s.member_id=NEW.actor_id AND t.status='open')
              OR
              (NEW.action='working'
               AND r.status='active' AND r.task_claims_enabled=1
               AND s.status='running' AND s.fence=NEW.fence
               AND s.member_id=NEW.actor_id AND t.status IN ('claimed','working'))
          )
    ) THEN RAISE(ABORT, 'invalid collaboration task mutation') END;
END;
CREATE TRIGGER IF NOT EXISTS collaboration_task_mutation_immutable_update
BEFORE UPDATE ON collaboration_task_mutations
BEGIN
    SELECT RAISE(ABORT, 'collaboration task mutation authorizations are immutable');
END;
CREATE TRIGGER IF NOT EXISTS collaboration_task_guard_update
BEFORE UPDATE ON tasks
WHEN EXISTS (
    SELECT 1 FROM collaboration_task_links WHERE task_id=OLD.id
)
BEGIN
    SELECT CASE WHEN NOT EXISTS (
        SELECT 1
        FROM collaboration_task_mutations m
        JOIN collaboration_task_links l
          ON l.run_id=m.run_id AND l.step_key=m.step_key AND l.task_id=m.task_id
        WHERE m.task_id=OLD.id
          AND NEW.id=OLD.id
          AND NEW.room_id=OLD.room_id
          AND NEW.created_at=OLD.created_at
          AND NEW.title=OLD.title
          AND NEW.body=OLD.body
          AND NEW.created_by=OLD.created_by
          AND NEW.result IS OLD.result
          AND NEW.envelope IS OLD.envelope
          AND NEW.review_note IS OLD.review_note
          AND NEW.urgent IS OLD.urgent
          AND (
              (m.action='activate'
               AND OLD.status='blocked' AND OLD.fail_class='collaboration_hold'
               AND NEW.status='open' AND NEW.fail_class IS NULL
               AND NEW.assignee IS OLD.assignee
               AND NEW.claim_token IS NULL AND NEW.lease_expires IS NULL
               AND NEW.attempts=OLD.attempts
               AND NEW.next_claim_at IS OLD.next_claim_at
               AND NEW.sched_at IS OLD.sched_at)
              OR
              (m.action='claim'
               AND OLD.status='open' AND NEW.status='claimed'
               AND NEW.assignee=m.actor_id
               AND NEW.claim_token IS NOT NULL AND NEW.lease_expires IS NOT NULL
               AND NEW.attempts=OLD.attempts+1
               AND NEW.next_claim_at IS NULL AND NEW.sched_at IS NULL
               AND NEW.fail_class IS OLD.fail_class)
              OR
              (m.action='working'
               AND OLD.status IN ('claimed','working') AND NEW.status='working'
               AND NEW.assignee IS OLD.assignee
               AND NEW.claim_token IS OLD.claim_token
               AND NEW.lease_expires IS NOT NULL
               AND NEW.attempts=OLD.attempts
               AND NEW.next_claim_at IS OLD.next_claim_at
               AND NEW.sched_at IS OLD.sched_at
               AND NEW.fail_class IS OLD.fail_class)
              OR
              (m.action='cancel'
               AND OLD.status IN ('blocked','open','claimed','working','review')
               AND NEW.status='cancelled'
               AND NEW.fail_class='collaboration_cancelled'
               AND NEW.claim_token IS NULL AND NEW.lease_expires IS NULL
               AND NEW.assignee IS OLD.assignee
               AND NEW.attempts=OLD.attempts
               AND NEW.next_claim_at IS NULL
               AND NEW.sched_at IS OLD.sched_at)
          )
    ) THEN RAISE(ABORT, 'collaboration-managed task; legacy mutation is disabled') END;
END;
CREATE TRIGGER IF NOT EXISTS collaboration_task_guard_delete
BEFORE DELETE ON tasks
WHEN EXISTS (
    SELECT 1 FROM collaboration_task_links WHERE task_id=OLD.id
)
BEGIN
    SELECT RAISE(ABORT, 'collaboration-managed task; deletion is disabled');
END;
"""


def initialize(conn):
    """Install task-link tables and fail-closed guards after Hub migrations."""
    if conn.in_transaction:
        raise RuntimeError("initialize requires an idle connection")
    enabled = conn.execute("PRAGMA foreign_keys").fetchone()
    if not enabled or enabled[0] != 1:
        raise RuntimeError("SQLite foreign-key enforcement must be enabled")
    required = {"tasks", "collaboration_runs", "collaboration_steps"}
    present = {
        row[0] for row in conn.execute(
            "SELECT name FROM sqlite_master WHERE type='table'"
        )
    }
    if not required <= present:
        raise RuntimeError("base Hub and collaboration schemas must be initialized first")
    columns = {
        row[1] for row in conn.execute("PRAGMA table_info(collaboration_runs)")
    }
    if "task_claims_enabled" not in columns:
        conn.execute("BEGIN IMMEDIATE")
        conn.execute(
            "ALTER TABLE collaboration_runs ADD COLUMN task_claims_enabled "
            "INTEGER NOT NULL DEFAULT 0 CHECK(task_claims_enabled IN (0,1))"
        )
        conn.commit()
    mutation_table = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' "
        "AND name='collaboration_task_mutations'"
    ).fetchone()
    if mutation_table and conn.execute(
        "SELECT COUNT(*) FROM collaboration_task_mutations"
    ).fetchone()[0]:
        raise RuntimeError("cannot migrate while a task mutation authorization is present")
    try:
        conn.executescript(
            "BEGIN IMMEDIATE;\n"
            "DROP TRIGGER IF EXISTS collaboration_task_mutation_validate;\n"
            "DROP TRIGGER IF EXISTS collaboration_task_mutation_immutable_update;\n"
            "DROP TRIGGER IF EXISTS collaboration_task_guard_update;\n"
            "DROP TABLE IF EXISTS collaboration_task_mutations;\n"
            + SCHEMA + "\nCOMMIT;"
        )
    except BaseException:
        conn.rollback()
        raise


def _require_write(conn):
    if not conn.in_transaction:
        raise RuntimeError("use the caller's write_transaction")


def _task_ids(conn, run_id):
    return {
        row["step_key"]: row["task_id"]
        for row in conn.execute(
            "SELECT step_key,task_id FROM collaboration_task_links "
            "WHERE run_id=? ORDER BY step_key",
            (run_id,),
        )
    }


def create_run_with_tasks(conn, *, now, **run_args):
    """Create a ledger run and one blocked native Hub task per DAG step atomically.

    The task title/body contain only generated role metadata and an explicit
    execution-disabled notice. The source request, prompts, memory, credentials
    and Provider output are never copied into task content.
    """
    _require_write(conn)
    run_id = collaboration_store.create_run(conn, now=now, **run_args)
    run = collaboration_store.snapshot(conn, run_id)
    if run is None:
        raise RuntimeError("collaboration run disappeared during task binding")
    expected = {step["key"] for step in run["steps"]}
    existing = _task_ids(conn, run_id)
    if existing:
        if set(existing) != expected:
            raise RuntimeError("partial collaboration task binding detected")
        return run_id, existing
    if run["status"] != "active" or any(
        step["status"] != "pending" for step in run["steps"]
    ):
        raise RuntimeError("only a new pending collaboration run can be task-bound")

    owner = conn.execute(
        "SELECT name FROM members WHERE id=?", (run["owner_id"],)
    ).fetchone()
    if not owner:
        raise RuntimeError("collaboration owner is missing")
    task_ids = {}
    for step in run["steps"]:
        key = step["key"]
        role = step["role"]
        title = f"[Collaboration reservation] {role} / {key}"
        body = (
            "Metadata-only placeholder for a Pack collaboration run. "
            "Execution is disabled; do not claim or execute this task. "
            f"Run ID: {run_id}; Step: {key}; Role: {role}."
        )
        cur = conn.execute(
            "INSERT INTO tasks(room_id,title,body,created_by,assignee,status,"
            "fail_class,created_at,updated_at) "
            "VALUES(?,?,?,?,?,'blocked','collaboration_hold',?,?)",
            (
                run["room_id"], title, body, run["owner_id"],
                step["member_id"], float(now), float(now),
            ),
        )
        task_id = cur.lastrowid
        conn.execute(
            "INSERT INTO collaboration_task_links(run_id,step_key,task_id,created_at) "
            "VALUES(?,?,?,?)",
            (run_id, key, task_id, float(now)),
        )
        conn.execute(
            "INSERT INTO messages(room_id,author_id,kind,body,task_id,created_at) "
            "VALUES(?,?,'task_card',?,?,?)",
            (
                run["room_id"], run["owner_id"],
                f"任务#{task_id} {title}", task_id, float(now),
            ),
        )
        conn.execute(
            "INSERT INTO audit(ts,actor,action,detail,task_id) VALUES(?,?,?,?,?)",
            (
                float(now), owner["name"], "collaboration_task_reserve",
                f"task {task_id} run {run_id} step {key} role {role}", task_id,
            ),
        )
        task_ids[key] = task_id
    return run_id, task_ids


def is_linked_task(conn, task_id):
    return conn.execute(
        "SELECT 1 FROM collaboration_task_links WHERE task_id=?", (task_id,)
    ).fetchone() is not None


def enable_linked_task_claims(conn, run_id, *, actor_id, actor_role, now):
    """Internal-only gate for exercising the native task claim lifecycle.

    This does not invoke a Provider, create a context package or authorize
    execution. No public Hub tool calls this helper in this phase.
    """
    _require_write(conn)
    now = collaboration_store._timestamp(now)
    if actor_role != "owner":
        raise ValueError("owner authorization required")
    if not collaboration_store._is_owner_member(conn, actor_id):
        raise PermissionError("active owner member required")
    run = conn.execute(
        "SELECT owner_id,room_id,status,task_claims_enabled "
        "FROM collaboration_runs WHERE id=?", (run_id,)
    ).fetchone()
    if not run:
        return False
    if run["owner_id"] != actor_id:
        raise PermissionError("only the run owner may enable task claims")
    if not collaboration_store._active(conn, run_id, now):
        _cancel_terminal_tasks(conn, run_id, now)
        return False
    if run["task_claims_enabled"]:
        return False
    rows = conn.execute(
        "SELECT l.task_id,l.step_key,s.member_id,s.status AS step_status,"
        "t.status AS task_status,t.fail_class "
        "FROM collaboration_task_links l "
        "JOIN collaboration_steps s ON s.run_id=l.run_id AND s.step_key=l.step_key "
        "JOIN tasks t ON t.id=l.task_id WHERE l.run_id=? ORDER BY l.step_key",
        (run_id,),
    ).fetchall()
    expected = conn.execute(
        "SELECT COUNT(*) FROM collaboration_steps WHERE run_id=?", (run_id,)
    ).fetchone()[0]
    if not rows or len(rows) != expected:
        raise RuntimeError("complete native task binding required")
    for row in rows:
        if (row["step_status"] != "pending" or row["task_status"] != "blocked"
                or row["fail_class"] != "collaboration_hold"
                or not collaboration_store._member_is_eligible(
                    conn, row["member_id"], run["room_id"]
                )):
            raise ValueError("collaboration step is not eligible for task-claim activation")
    changed = conn.execute(
        "UPDATE collaboration_runs SET task_claims_enabled=1,updated_at=? "
        "WHERE id=? AND status='active' AND task_claims_enabled=0",
        (now, run_id),
    ).rowcount
    if changed != 1:
        return False
    for row in rows:
        conn.execute(
            "INSERT INTO collaboration_task_mutations"
            "(task_id,run_id,step_key,action,actor_id,fence,created_at) "
            "VALUES(?,?,?,'activate',?,NULL,?)",
            (row["task_id"], run_id, row["step_key"], actor_id, now),
        )
        cur = conn.execute(
            "UPDATE tasks SET status='open',fail_class=NULL,updated_at=? "
            "WHERE id=? AND status='blocked' AND fail_class='collaboration_hold'",
            (now, row["task_id"]),
        )
        if cur.rowcount != 1:
            raise RuntimeError("collaboration task activation lost its state guard")
        conn.execute(
            "DELETE FROM collaboration_task_mutations WHERE task_id=?",
            (row["task_id"],),
        )
    return True


def claim_linked_task(conn, task_id, *, member_id, claim_token, now, lease_expires):
    """Atomically reserve a DAG step and its linked Hub task."""
    _require_write(conn)
    now = collaboration_store._timestamp(now)
    lease_expires = collaboration_store._timestamp(lease_expires)
    if not isinstance(claim_token, str) or not claim_token or lease_expires <= now:
        raise ValueError("invalid linked task claim")
    row = conn.execute(
        "SELECT l.run_id,l.step_key,r.room_id,r.status,r.task_claims_enabled,"
        "r.calls_used,r.max_calls,s.member_id,s.status AS step_status,"
        "t.status AS task_status,t.assignee "
        "FROM collaboration_task_links l "
        "JOIN collaboration_runs r ON r.id=l.run_id "
        "JOIN collaboration_steps s ON s.run_id=l.run_id AND s.step_key=l.step_key "
        "JOIN tasks t ON t.id=l.task_id WHERE l.task_id=?",
        (task_id,),
    ).fetchone()
    if not row:
        return None
    run_id, step_key = row["run_id"], row["step_key"]
    if not collaboration_store._active(conn, run_id, now):
        _cancel_terminal_tasks(conn, run_id, now)
        return None
    if (not row["task_claims_enabled"] or row["status"] != "active"
            or row["step_status"] != "pending" or row["task_status"] != "open"
            or row["member_id"] != member_id or row["assignee"] != member_id
            or row["calls_used"] >= row["max_calls"]
            or not collaboration_store._member_is_eligible(
                conn, member_id, row["room_id"]
            )):
        return None
    blocked = conn.execute(
        "SELECT 1 FROM collaboration_dependencies d "
        "LEFT JOIN collaboration_steps p "
        "ON p.run_id=d.run_id AND p.step_key=d.prerequisite "
        "WHERE d.run_id=? AND d.step_key=? "
        "AND (p.status IS NULL OR p.status!='succeeded') LIMIT 1",
        (run_id, step_key),
    ).fetchone()
    if blocked:
        return None
    fence = uuid.uuid4().hex
    changed = conn.execute(
        "UPDATE collaboration_steps SET status='running',fence=?,started_at=?,ended_at=NULL "
        "WHERE run_id=? AND step_key=? AND member_id=? AND status='pending'",
        (fence, now, run_id, step_key, member_id),
    ).rowcount
    if changed != 1:
        return None
    budget = conn.execute(
        "UPDATE collaboration_runs SET calls_used=calls_used+1,updated_at=? "
        "WHERE id=? AND status='active' AND task_claims_enabled=1 AND calls_used<max_calls",
        (now, run_id),
    ).rowcount
    if budget != 1:
        raise RuntimeError("collaboration call budget changed during task claim")
    conn.execute(
        "INSERT INTO collaboration_task_mutations"
        "(task_id,run_id,step_key,action,actor_id,fence,created_at) "
        "VALUES(?,?,?,'claim',?,?,?)",
        (task_id, run_id, step_key, member_id, fence, now),
    )
    cur = conn.execute(
        "UPDATE tasks SET status='claimed',assignee=?,claim_token=?,lease_expires=?,"
        "attempts=attempts+1,next_claim_at=NULL,sched_at=NULL,updated_at=? "
        "WHERE id=? AND status='open' AND assignee=?",
        (member_id, claim_token, lease_expires, now, task_id, member_id),
    )
    conn.execute(
        "DELETE FROM collaboration_task_mutations WHERE task_id=?", (task_id,)
    )
    if cur.rowcount != 1:
        raise RuntimeError("collaboration task claim lost its state guard")
    return fence


def mark_linked_working(conn, task_id, *, member_id, claim_token, now, lease_expires):
    """Renew a linked task lease without changing its DAG fence."""
    _require_write(conn)
    now = collaboration_store._timestamp(now)
    lease_expires = collaboration_store._timestamp(lease_expires)
    if not isinstance(claim_token, str) or not claim_token or lease_expires <= now:
        raise ValueError("invalid linked task lease")
    row = conn.execute(
        "SELECT l.run_id,l.step_key,r.status,r.task_claims_enabled,"
        "s.member_id,s.status AS step_status,s.fence,"
        "t.status AS task_status,t.assignee,t.claim_token "
        "FROM collaboration_task_links l "
        "JOIN collaboration_runs r ON r.id=l.run_id "
        "JOIN collaboration_steps s ON s.run_id=l.run_id AND s.step_key=l.step_key "
        "JOIN tasks t ON t.id=l.task_id WHERE l.task_id=?",
        (task_id,),
    ).fetchone()
    if not row:
        return None
    run_id, step_key = row["run_id"], row["step_key"]
    if not collaboration_store._active(conn, run_id, now):
        _cancel_terminal_tasks(conn, run_id, now)
        return False
    if (not row["task_claims_enabled"] or row["status"] != "active"
            or row["step_status"] != "running" or row["member_id"] != member_id
            or row["task_status"] not in ("claimed", "working")
            or row["assignee"] != member_id
            or row["claim_token"] != claim_token
            or not collaboration_store._member_is_eligible(
                conn, member_id,
                conn.execute("SELECT room_id FROM collaboration_runs WHERE id=?",
                             (run_id,)).fetchone()[0]
            )):
        return False
    conn.execute(
        "INSERT INTO collaboration_task_mutations"
        "(task_id,run_id,step_key,action,actor_id,fence,created_at) "
        "VALUES(?,?,?,'working',?,?,?)",
        (task_id, run_id, step_key, member_id, row["fence"], now),
    )
    cur = conn.execute(
        "UPDATE tasks SET status='working',lease_expires=?,updated_at=? "
        "WHERE id=? AND assignee=? AND claim_token=? AND status IN ('claimed','working')",
        (lease_expires, now, task_id, member_id, claim_token),
    )
    conn.execute(
        "DELETE FROM collaboration_task_mutations WHERE task_id=?", (task_id,)
    )
    return cur.rowcount == 1


def _cancel_terminal_tasks(conn, run_id, now):
    run = conn.execute(
        "SELECT status FROM collaboration_runs WHERE id=?", (run_id,)
    ).fetchone()
    if not run or run["status"] not in ("succeeded", "failed", "cancelled", "expired"):
        return 0
    rows = conn.execute(
        "SELECT l.task_id,l.step_key FROM collaboration_task_links l "
        "JOIN tasks t ON t.id=l.task_id "
        "WHERE l.run_id=? AND t.status IN ('blocked','open','claimed','working','review') "
        "ORDER BY l.step_key",
        (run_id,),
    ).fetchall()
    changed = 0
    for row in rows:
        conn.execute(
            "INSERT INTO collaboration_task_mutations(task_id,run_id,step_key,action,created_at) "
            "VALUES(?,?,?,'cancel',?)",
            (row["task_id"], run_id, row["step_key"], float(now)),
        )
        cur = conn.execute(
            "UPDATE tasks SET status='cancelled',fail_class='collaboration_cancelled',"
            "claim_token=NULL,lease_expires=NULL,next_claim_at=NULL,updated_at=? "
            "WHERE id=? AND status IN ('blocked','open','claimed','working','review')",
            (float(now), row["task_id"]),
        )
        conn.execute(
            "DELETE FROM collaboration_task_mutations WHERE task_id=?",
            (row["task_id"],),
        )
        changed += cur.rowcount
    return changed


def sync_terminal_tasks(conn, run_id, *, now):
    """Synchronize held task placeholders after any terminal ledger transition."""
    _require_write(conn)
    return _cancel_terminal_tasks(conn, run_id, now)


def cancel_run_with_tasks(conn, run_id, *, actor_id, actor_role, now):
    """Owner-cancel a run and atomically cancel every still-held native task."""
    _require_write(conn)
    return collaboration_store.cancel_run(
        conn, run_id, actor_id=actor_id, actor_role=actor_role, now=now
    )


def expire_due_with_tasks(conn, *, now):
    """Expire stale runs and synchronize their held tasks in one transaction."""
    _require_write(conn)
    return collaboration_store.expire_due(conn, now=now)


def task_links_snapshot(conn, run_id):
    """Return the room-scoped metadata snapshot with native task IDs attached."""
    run = collaboration_store.snapshot(conn, run_id)
    if run is None:
        return None
    links = _task_ids(conn, run_id)
    if set(links) != {step["key"] for step in run["steps"]}:
        raise RuntimeError("collaboration run has no complete native task binding")
    for step in run["steps"]:
        step["task_id"] = links[step["key"]]
    return run
