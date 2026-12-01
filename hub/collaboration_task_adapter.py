"""Fail-closed binding between collaboration DAG steps and native Hub tasks.

This adapter creates metadata-only, blocked task placeholders. It deliberately
does not dispatch Providers, expose task claims, or copy source-message content.
Every linked task is immutable through legacy Hub task APIs until a future
collaboration-aware execution adapter authorizes a specific transition.
"""
import hashlib
import hmac
import re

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
-- Internal execution binding. Only opaque identifiers; no prompts, outputs,
-- API credentials or local profile names are accepted by this schema.
CREATE TABLE IF NOT EXISTS collaboration_execution_bindings (
    run_id TEXT NOT NULL,
    step_key TEXT NOT NULL,
    executor_id TEXT NOT NULL CHECK(length(executor_id)=32 AND executor_id NOT GLOB '*[^0-9a-f]*'),
    execution_id TEXT NOT NULL UNIQUE CHECK(length(execution_id)=32 AND execution_id NOT GLOB '*[^0-9a-f]*'),
    created_at REAL NOT NULL,
    fence_digest TEXT CHECK(fence_digest IS NULL OR
        (length(fence_digest)=64 AND fence_digest NOT GLOB '*[^0-9a-f]*')),
    completion_succeeded INTEGER CHECK(completion_succeeded IN (0,1)),
    PRIMARY KEY(run_id, step_key),
    FOREIGN KEY(run_id, step_key)
        REFERENCES collaboration_task_links(run_id, step_key) ON DELETE RESTRICT,
    CHECK(completion_succeeded IS NULL OR fence_digest IS NOT NULL)
);
CREATE INDEX IF NOT EXISTS idx_collaboration_execution_executor
    ON collaboration_execution_bindings(executor_id);
CREATE TRIGGER IF NOT EXISTS collaboration_execution_identity_immutable
BEFORE UPDATE ON collaboration_execution_bindings
WHEN NEW.run_id != OLD.run_id OR NEW.step_key != OLD.step_key
  OR NEW.executor_id != OLD.executor_id OR NEW.execution_id != OLD.execution_id
  OR NEW.created_at != OLD.created_at
  OR (OLD.fence_digest IS NOT NULL AND NEW.fence_digest IS NOT OLD.fence_digest)
  OR (OLD.completion_succeeded IS NOT NULL AND NEW.completion_succeeded IS NOT OLD.completion_succeeded)
BEGIN
    SELECT RAISE(ABORT, 'collaboration execution binding is immutable');
END;
CREATE TRIGGER IF NOT EXISTS collaboration_execution_no_delete
BEFORE DELETE ON collaboration_execution_bindings
BEGIN
    SELECT RAISE(ABORT, 'collaboration execution binding cannot be deleted');
END;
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


def _cancel_terminal_tasks(conn, run_id, now):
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


# Internal only. Do not register these functions as general MCP tools.
# The trusted entry point must authenticate the owner AND the paired executor,
# validate local provider readiness and grants, and supply server time.
_MAX_EXECUTOR_PARALLEL = 3


def _opaque_id(value, label):
    if not isinstance(value, str) or re.fullmatch(r"[0-9a-f]{32}", value) is None:
        raise ValueError(f"invalid {label}")
    return value


def _require_execution_owner(conn, run_id, actor_id, actor_role):
    _opaque_id(run_id, "run ID")
    collaboration_store._positive_id(actor_id, "actor ID")
    if actor_role != "owner" or not collaboration_store._is_owner_member(conn, actor_id):
        raise PermissionError("active owner authorization required")
    row = conn.execute(
        "SELECT owner_id FROM collaboration_runs WHERE id=?", (run_id,)
    ).fetchone()
    if row is None or row[0] != actor_id:
        raise PermissionError("run owner authorization required")


def bind_local_execution(conn, run_id, *, actor_id, actor_role, executor_id,
                         execution_ids, now):
    """Bind an entire explicitly approved run to stable local IDs atomically.

    The caller persists the local plan and verifies executor identity before
    invoking this function. An executor ID is a binding, NOT a credential.
    Replay permits only the identical mapping; it cannot change the executor,
    reassign a step, or turn a held task into a legacy claimable task.
    """
    _require_write(conn)
    _require_execution_owner(conn, run_id, actor_id, actor_role)
    _opaque_id(executor_id, "executor ID")
    now = collaboration_store._timestamp(now)
    if not isinstance(execution_ids, dict) or not 1 <= len(execution_ids) <= 8:
        raise ValueError("invalid execution mapping")
    links = _task_ids(conn, run_id)
    if set(execution_ids) != set(links):
        raise ValueError("execution mapping must cover all held steps")
    for execution_id in execution_ids.values():
        _opaque_id(execution_id, "execution ID")
    if len(set(execution_ids.values())) != len(execution_ids):
        raise ValueError("duplicate execution ID")
    existing = conn.execute(
        "SELECT step_key,executor_id,execution_id FROM collaboration_execution_bindings "
        "WHERE run_id=?", (run_id,)
    ).fetchall()
    if existing:
        if len(existing) != len(links) or any(
            row[1] != executor_id or execution_ids.get(row[0]) != row[2]
            for row in existing
        ):
            raise ValueError("execution mapping conflicts with existing binding")
        return True
    if not collaboration_store._active(conn, run_id, now):
        sync_terminal_tasks(conn, run_id, now=now)
        return False
    run = collaboration_store.snapshot(conn, run_id)
    if not run or set(links) != {step["key"] for step in run["steps"]} or any(
        step["status"] != "pending" for step in run["steps"]
    ):
        raise ValueError("run is not a complete pending held plan")
    # Preflight conflicts before the first write, even if a trusted caller
    # handles a validation error inside its encompassing transaction.
    if any(conn.execute(
        "SELECT 1 FROM collaboration_execution_bindings WHERE execution_id=?",
        (execution_id,),
    ).fetchone() for execution_id in execution_ids.values()):
        raise ValueError("execution ID already bound to another step")
    conn.executemany(
        "INSERT INTO collaboration_execution_bindings"
        "(run_id,step_key,executor_id,execution_id,created_at) VALUES(?,?,?,?,?)",
        [(run_id, key, executor_id, execution_id, now)
         for key, execution_id in sorted(execution_ids.items())],
    )
    return True


def _bound_row(conn, run_id, step_key, executor_id, execution_id):
    _opaque_id(executor_id, "executor ID")
    _opaque_id(execution_id, "execution ID")
    return conn.execute(
        "SELECT b.fence_digest,b.completion_succeeded,s.member_id,s.status "
        "FROM collaboration_execution_bindings b JOIN collaboration_steps s "
        "ON s.run_id=b.run_id AND s.step_key=b.step_key "
        "WHERE b.run_id=? AND b.step_key=? AND b.executor_id=? AND b.execution_id=?",
        (run_id, step_key, executor_id, execution_id),
    ).fetchone()


def claim_bound_step(conn, run_id, step_key, *, actor_id, actor_role,
                     executor_id, execution_id, eligible_member_ids, now):
    """Return a fresh fence exactly once; lost claim replies are not reissued.

    Holds the native task blocked. The actual Provider call belongs to the
    local execution journal; this metadata transition does not dispatch it.
    """
    _require_write(conn)
    _require_execution_owner(conn, run_id, actor_id, actor_role)
    now = collaboration_store._timestamp(now)
    row = _bound_row(conn, run_id, step_key, executor_id, execution_id)
    if row is None:
        return None
    collaboration_store.expire_due(conn, now=now)
    if row[0] is not None:
        return None
    if not collaboration_store._active(conn, run_id, now):
        sync_terminal_tasks(conn, run_id, now=now)
        return None
    # Serialize across all bound runs on one executor. Also exclude simultaneous
    # use of the same member across runs, including ledger-only running steps.
    count = conn.execute(
        "SELECT COUNT(*) FROM collaboration_execution_bindings b "
        "JOIN collaboration_steps s ON s.run_id=b.run_id AND s.step_key=b.step_key "
        "JOIN collaboration_runs r ON r.id=s.run_id "
        "WHERE b.executor_id=? AND s.status='running' AND r.status='active'",
        (executor_id,),
    ).fetchone()[0]
    if count >= _MAX_EXECUTOR_PARALLEL:
        return None
    if conn.execute(
        "SELECT 1 FROM collaboration_steps s JOIN collaboration_runs r ON r.id=s.run_id "
        "WHERE s.member_id=? AND s.status='running' AND r.status='active' LIMIT 1",
        (row[2],),
    ).fetchone():
        return None
    fence = collaboration_store._claim_step(
        conn, run_id, step_key, member_id=row[2],
        eligible_member_ids=eligible_member_ids, now=now, linked=True,
    )
    if fence is None:
        return None
    changed = conn.execute(
        "UPDATE collaboration_execution_bindings SET fence_digest=? "
        "WHERE run_id=? AND step_key=? AND fence_digest IS NULL",
        (hashlib.sha256(fence.encode("ascii")).hexdigest(), run_id, step_key),
    ).rowcount
    if changed != 1:
        raise RuntimeError("execution binding changed during claim")
    return fence


def finish_bound_step(conn, run_id, step_key, *, actor_id, actor_role,
                      executor_id, execution_id, fence, succeeded, now):
    """Accept a matching completion once; duplicate receipts are idempotent.

    Never takes result content. The same original fence can acknowledge a
    committed completion if a reply was lost, but cannot change its outcome.
    """
    _require_write(conn)
    _require_execution_owner(conn, run_id, actor_id, actor_role)
    _opaque_id(fence, "fence")
    if type(succeeded) is not bool:
        raise ValueError("invalid completion")
    now = collaboration_store._timestamp(now)
    row = _bound_row(conn, run_id, step_key, executor_id, execution_id)
    digest = hashlib.sha256(fence.encode("ascii")).hexdigest()
    if row is None or row[0] is None or not hmac.compare_digest(row[0], digest):
        return False
    if row[1] is not None:
        return row[1] == int(succeeded)
    accepted = collaboration_store._finish_step(
        conn, run_id, step_key, fence=fence, succeeded=succeeded, now=now, linked=True,
    )
    if accepted:
        changed = conn.execute(
            "UPDATE collaboration_execution_bindings SET completion_succeeded=? "
            "WHERE run_id=? AND step_key=? AND completion_succeeded IS NULL",
            (int(succeeded), run_id, step_key),
        ).rowcount
        if changed != 1:
            raise RuntimeError("execution receipt changed during completion")
        sync_terminal_tasks(conn, run_id, now=now)
    return accepted
