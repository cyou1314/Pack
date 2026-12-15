"""Fail-closed binding between collaboration DAG steps and native Hub tasks.

This adapter creates metadata-only, blocked task placeholders. It deliberately
does not dispatch Providers, expose task claims, or copy source-message content.
Every linked task is immutable through legacy Hub task APIs. Dedicated
collaboration step methods may advance only the ledger; terminal transitions
close the placeholder through narrowly authorized SQLite triggers.
"""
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
    action TEXT NOT NULL CHECK(action='cancel'),
    created_at REAL NOT NULL,
    FOREIGN KEY(run_id, step_key)
        REFERENCES collaboration_task_links(run_id, step_key) ON DELETE RESTRICT
);
CREATE TABLE IF NOT EXISTS collaboration_task_completions (
    task_id INTEGER PRIMARY KEY REFERENCES tasks(id) ON DELETE RESTRICT,
    run_id TEXT NOT NULL,
    step_key TEXT NOT NULL,
    completed_at REAL NOT NULL,
    FOREIGN KEY(run_id, step_key)
        REFERENCES collaboration_task_links(run_id, step_key) ON DELETE RESTRICT
);
DROP TRIGGER IF EXISTS collaboration_task_link_validate;
CREATE TRIGGER collaboration_task_link_validate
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
              || 'Execution is controlled by the collaboration ledger; do not claim or execute through legacy task APIs. '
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
        JOIN tasks t ON t.id=l.task_id
        WHERE l.run_id=NEW.run_id AND l.step_key=NEW.step_key
          AND l.task_id=NEW.task_id
          AND r.status IN ('succeeded','failed','cancelled','expired')
          AND t.status='blocked'
          AND t.fail_class='collaboration_hold'
          AND NEW.action='cancel'
    ) THEN RAISE(ABORT, 'invalid collaboration task mutation') END;
END;
CREATE TRIGGER IF NOT EXISTS collaboration_task_mutation_immutable_update
BEFORE UPDATE ON collaboration_task_mutations
BEGIN
    SELECT RAISE(ABORT, 'collaboration task mutation authorizations are immutable');
END;
CREATE TRIGGER IF NOT EXISTS collaboration_task_completion_validate
BEFORE INSERT ON collaboration_task_completions
BEGIN
    SELECT CASE WHEN NOT EXISTS (
        SELECT 1
        FROM collaboration_task_links l
        JOIN collaboration_runs r ON r.id=l.run_id
        JOIN tasks t ON t.id=l.task_id
        WHERE l.run_id=NEW.run_id AND l.step_key=NEW.step_key
          AND l.task_id=NEW.task_id
          AND r.status='succeeded'
          AND t.status='blocked'
          AND t.fail_class='collaboration_hold'
    ) THEN RAISE(ABORT, 'invalid collaboration task completion') END;
END;
CREATE TRIGGER IF NOT EXISTS collaboration_task_completion_immutable_update
BEFORE UPDATE ON collaboration_task_completions
BEGIN
    SELECT RAISE(ABORT, 'collaboration task completion authorizations are immutable');
END;
DROP TRIGGER IF EXISTS collaboration_task_guard_update;
CREATE TRIGGER collaboration_task_guard_update
BEFORE UPDATE ON tasks
WHEN EXISTS (
    SELECT 1 FROM collaboration_task_links WHERE task_id=OLD.id
)
BEGIN
    SELECT CASE WHEN NOT (
        EXISTS (
            SELECT 1
            FROM collaboration_task_mutations m
            JOIN collaboration_task_links l
              ON l.run_id=m.run_id AND l.step_key=m.step_key AND l.task_id=m.task_id
            WHERE m.task_id=OLD.id AND m.action='cancel'
              AND OLD.status='blocked' AND OLD.fail_class='collaboration_hold'
              AND NEW.status='cancelled'
              AND NEW.fail_class='collaboration_cancelled'
              AND NEW.claim_token IS NULL AND NEW.lease_expires IS NULL
              AND NEW.id=OLD.id
              AND NEW.room_id=OLD.room_id
              AND NEW.created_at=OLD.created_at
              AND NEW.title=OLD.title
              AND NEW.body=OLD.body
              AND NEW.created_by=OLD.created_by
              AND NEW.assignee IS OLD.assignee
              AND NEW.attempts=OLD.attempts
              AND NEW.result IS OLD.result
              AND NEW.envelope IS OLD.envelope
              AND NEW.review_note IS OLD.review_note
              AND NEW.next_claim_at IS OLD.next_claim_at
              AND NEW.sched_at IS OLD.sched_at
              AND NEW.urgent IS OLD.urgent
        )
        OR EXISTS (
            SELECT 1
            FROM collaboration_task_completions c
            JOIN collaboration_task_links l
              ON l.run_id=c.run_id AND l.step_key=c.step_key AND l.task_id=c.task_id
            WHERE c.task_id=OLD.id
              AND OLD.status='blocked' AND OLD.fail_class='collaboration_hold'
              AND NEW.status='done'
              AND NEW.fail_class='collaboration_succeeded'
              AND NEW.claim_token IS NULL AND NEW.lease_expires IS NULL
              AND NEW.id=OLD.id
              AND NEW.room_id=OLD.room_id
              AND NEW.created_at=OLD.created_at
              AND NEW.title=OLD.title
              AND NEW.body=OLD.body
              AND NEW.created_by=OLD.created_by
              AND NEW.assignee IS OLD.assignee
              AND NEW.attempts=OLD.attempts
              AND NEW.result IS OLD.result
              AND NEW.envelope IS OLD.envelope
              AND NEW.review_note IS OLD.review_note
              AND NEW.next_claim_at IS OLD.next_claim_at
              AND NEW.sched_at IS OLD.sched_at
              AND NEW.urgent IS OLD.urgent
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
    try:
        conn.executescript("BEGIN IMMEDIATE;\n" + SCHEMA + "\nCOMMIT;")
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
            "Execution is controlled by the collaboration ledger; do not claim or execute through legacy task APIs. "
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


def _sync_terminal_tasks(conn, run_id, now):
    run = conn.execute(
        "SELECT status FROM collaboration_runs WHERE id=?", (run_id,)
    ).fetchone()
    if not run or run["status"] not in ("succeeded", "failed", "cancelled", "expired"):
        return 0
    rows = conn.execute(
        "SELECT l.task_id,l.step_key FROM collaboration_task_links l "
        "JOIN tasks t ON t.id=l.task_id "
        "WHERE l.run_id=? AND t.status='blocked' "
        "AND t.fail_class='collaboration_hold' ORDER BY l.step_key",
        (run_id,),
    ).fetchall()
    changed = 0
    for row in rows:
        if run["status"] == "succeeded":
            conn.execute(
                "INSERT INTO collaboration_task_completions(task_id,run_id,step_key,completed_at) "
                "VALUES(?,?,?,?)",
                (row["task_id"], run_id, row["step_key"], float(now)),
            )
            cur = conn.execute(
                "UPDATE tasks SET status='done',fail_class='collaboration_succeeded',"
                "claim_token=NULL,lease_expires=NULL,updated_at=? "
                "WHERE id=? AND status='blocked' AND fail_class='collaboration_hold'",
                (float(now), row["task_id"]),
            )
        else:
            conn.execute(
                "INSERT INTO collaboration_task_mutations(task_id,run_id,step_key,action,created_at) "
                "VALUES(?,?,?,'cancel',?)",
                (row["task_id"], run_id, row["step_key"], float(now)),
            )
            cur = conn.execute(
                "UPDATE tasks SET status='cancelled',fail_class='collaboration_cancelled',"
                "claim_token=NULL,lease_expires=NULL,updated_at=? "
                "WHERE id=? AND status='blocked' AND fail_class='collaboration_hold'",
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
    return _sync_terminal_tasks(conn, run_id, now)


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


def claim_linked_step(conn, run_id, step_key, *, member_id,
                      eligible_member_ids, now, claim_id=None):
    """Claim a linked step without making its native placeholder executable."""
    _require_write(conn)
    task_id = _task_ids(conn, run_id).get(step_key)
    if task_id is None:
        return None
    task = conn.execute(
        "SELECT status,fail_class FROM tasks WHERE id=?", (task_id,)
    ).fetchone()
    if not task or task["status"] != "blocked" or task["fail_class"] != "collaboration_hold":
        return None
    return collaboration_store.claim_step(
        conn, run_id, step_key, member_id=member_id,
        eligible_member_ids=eligible_member_ids, now=now,
        allow_linked_task=True, claim_id=claim_id,
    )


def finish_linked_step(conn, run_id, step_key, *, member_id, fence,
                       succeeded, now):
    """Finish only the assigned member's linked step using its current fence."""
    _require_write(conn)
    task_id = _task_ids(conn, run_id).get(step_key)
    if task_id is None:
        return False
    task = conn.execute(
        "SELECT status,fail_class FROM tasks WHERE id=?", (task_id,)
    ).fetchone()
    if not task or task["status"] != "blocked" or task["fail_class"] != "collaboration_hold":
        return False
    return collaboration_store.finish_step(
        conn, run_id, step_key, member_id=member_id, fence=fence,
        succeeded=succeeded, now=now, allow_linked_task=True,
    )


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
