"""Persistent metadata ledger for bounded Agent collaboration runs.

This is an internal storage primitive, not an MCP tool or Provider executor.
Only run/step metadata and dependency edges are stored. Request bodies, prompts,
Provider output, private memories, credentials and context packages are not stored.

The trusted Hub adapter must authenticate the owner, verify source-message
provenance, resolve current room members and Provider readiness, and bind any
legacy task creation in the same SQLite transaction before live dispatch.
"""
from contextlib import contextmanager
import json
import math
import uuid

from collaboration_policy import plan_collaboration


SCHEMA = """
CREATE TABLE IF NOT EXISTS collaboration_runs (
    id TEXT PRIMARY KEY CHECK(length(id)=32 AND id NOT GLOB '*[^0-9a-f]*'),
    room_id INTEGER NOT NULL REFERENCES rooms(id) ON DELETE RESTRICT,
    source_message_id INTEGER NOT NULL REFERENCES messages(id) ON DELETE RESTRICT,
    source_message_edited_at REAL,
    owner_id INTEGER NOT NULL REFERENCES members(id) ON DELETE RESTRICT,
    mode TEXT NOT NULL CHECK(mode IN ('focus','compare','team')),
    plan_json TEXT NOT NULL,
    max_calls INTEGER NOT NULL CHECK(max_calls BETWEEN 1 AND 8),
    calls_used INTEGER NOT NULL DEFAULT 0 CHECK(calls_used BETWEEN 0 AND max_calls),
    deadline REAL NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('active','succeeded','failed','cancelled','expired')),
    execution_enabled INTEGER NOT NULL DEFAULT 0 CHECK(execution_enabled IN (0,1)),
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL,
    UNIQUE(room_id, source_message_id),
    UNIQUE(source_message_id)
);
CREATE TABLE IF NOT EXISTS collaboration_steps (
    run_id TEXT NOT NULL REFERENCES collaboration_runs(id) ON DELETE CASCADE,
    step_key TEXT NOT NULL,
    member_id INTEGER NOT NULL REFERENCES members(id) ON DELETE RESTRICT,
    role TEXT NOT NULL CHECK(role IN ('answer','independent-analysis','worker','review','synthesis')),
    status TEXT NOT NULL CHECK(status IN ('pending','running','succeeded','failed','cancelled')),
    fence TEXT,
    started_at REAL,
    ended_at REAL,
    PRIMARY KEY(run_id, step_key),
    CHECK((status='running' AND fence IS NOT NULL AND started_at IS NOT NULL)
       OR (status!='running' AND fence IS NULL))
);
CREATE TABLE IF NOT EXISTS collaboration_dependencies (
    run_id TEXT NOT NULL,
    step_key TEXT NOT NULL,
    prerequisite TEXT NOT NULL,
    PRIMARY KEY(run_id, step_key, prerequisite),
    CHECK(step_key != prerequisite),
    FOREIGN KEY(run_id, step_key)
        REFERENCES collaboration_steps(run_id, step_key) ON DELETE CASCADE,
    FOREIGN KEY(run_id, prerequisite)
        REFERENCES collaboration_steps(run_id, step_key) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS collaboration_workflow_references (
    run_id TEXT PRIMARY KEY REFERENCES collaboration_runs(id) ON DELETE RESTRICT,
    workflow_ref TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS collaboration_delivery_returns (
    run_id TEXT PRIMARY KEY REFERENCES collaboration_runs(id) ON DELETE RESTRICT,
    returned_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS collaboration_revisions (
    run_id TEXT PRIMARY KEY REFERENCES collaboration_runs(id) ON DELETE RESTRICT,
    previous_run_id TEXT NOT NULL REFERENCES collaboration_delivery_returns(run_id) ON DELETE RESTRICT,
    CHECK(run_id <> previous_run_id)
);
CREATE TABLE IF NOT EXISTS collaboration_room_extensions (
    room_id INTEGER NOT NULL REFERENCES rooms(id) ON DELETE RESTRICT,
    family_id TEXT NOT NULL,
    active_ref TEXT,
    previous_ref TEXT,
    PRIMARY KEY(room_id,family_id)
);
-- Stamp all actual version-pair writes, not only those coming from the new
-- MCP handler. A migration must not reset the stamp on a second open.
CREATE TABLE IF NOT EXISTS collaboration_extension_release_revisions (
    room_id INTEGER NOT NULL,
    family_id TEXT NOT NULL,
    revision INTEGER NOT NULL CHECK(typeof(revision)='integer' AND revision>0),
    PRIMARY KEY(room_id,family_id),
    FOREIGN KEY(room_id,family_id)
        REFERENCES collaboration_room_extensions(room_id,family_id) ON DELETE RESTRICT
);
INSERT OR IGNORE INTO collaboration_extension_release_revisions(room_id,family_id,revision)
    SELECT room_id,family_id,1 FROM collaboration_room_extensions;
CREATE TRIGGER IF NOT EXISTS collaboration_extension_release_insert
    AFTER INSERT ON collaboration_room_extensions
BEGIN
    INSERT INTO collaboration_extension_release_revisions(room_id,family_id,revision)
        VALUES(NEW.room_id,NEW.family_id,1);
END;
CREATE TRIGGER IF NOT EXISTS collaboration_extension_release_update
    AFTER UPDATE OF active_ref,previous_ref ON collaboration_room_extensions
    WHEN NEW.active_ref IS NOT OLD.active_ref OR NEW.previous_ref IS NOT OLD.previous_ref
BEGIN
    UPDATE collaboration_extension_release_revisions SET revision=revision+1
        WHERE room_id=NEW.room_id AND family_id=NEW.family_id;
END;
-- Recovery is scoped to this canonical Hub database, not to a legacy executor identity.
CREATE TABLE IF NOT EXISTS collaboration_extension_identity (
    singleton INTEGER PRIMARY KEY CHECK(singleton=1),
    instance_id TEXT NOT NULL CHECK(length(instance_id)=32 AND instance_id NOT GLOB '*[^0-9a-f]*')
);
INSERT OR IGNORE INTO collaboration_extension_identity(singleton,instance_id)
    VALUES(1,lower(hex(randomblob(16))));
CREATE TABLE IF NOT EXISTS collaboration_extension_inputs (
    room_id INTEGER NOT NULL REFERENCES rooms(id) ON DELETE RESTRICT,
    operation_id TEXT NOT NULL,
    owner_id INTEGER NOT NULL REFERENCES members(id) ON DELETE RESTRICT,
    workflow_ref TEXT NOT NULL,
    message_id INTEGER NOT NULL UNIQUE REFERENCES messages(id) ON DELETE RESTRICT,
    body_sha256 TEXT NOT NULL,
    PRIMARY KEY(room_id,operation_id)
);
CREATE INDEX IF NOT EXISTS idx_collaboration_active_deadline
    ON collaboration_runs(deadline) WHERE status='active';
CREATE INDEX IF NOT EXISTS idx_collaboration_pending_steps
    ON collaboration_steps(run_id, status, step_key);
"""


def initialize(conn):
    """Create the ledger after the base Hub schema; never commit caller writes."""
    if conn.in_transaction:
        raise RuntimeError("initialize requires an idle connection")
    enabled = conn.execute("PRAGMA foreign_keys").fetchone()
    if not enabled or enabled[0] != 1:
        raise RuntimeError("SQLite foreign-key enforcement must be enabled")
    try:
        conn.executescript("BEGIN IMMEDIATE;\n" + SCHEMA)
        # Existing ledgers predate the explicit execution opt-in. The column
        # defaults to disabled, so a migration never unlocks a live run.
        columns = {
            row[1] for row in conn.execute("PRAGMA table_info(collaboration_runs)")
        }
        if "execution_enabled" not in columns:
            conn.execute(
                "ALTER TABLE collaboration_runs ADD COLUMN "
                "execution_enabled INTEGER NOT NULL DEFAULT 0 "
                "CHECK(execution_enabled IN (0,1))"
            )
        conn.commit()
    except BaseException:
        conn.rollback()
        raise


@contextmanager
def write_transaction(conn):
    """Serialize a ledger transition; callers may include Hub task writes."""
    if conn.in_transaction:
        raise RuntimeError("nested collaboration transaction")
    conn.execute("BEGIN IMMEDIATE")
    try:
        yield
        conn.commit()
    except BaseException:
        conn.rollback()
        raise


def _require_write(conn):
    if not conn.in_transaction:
        raise RuntimeError("use write_transaction")


def _positive_id(value, label):
    if type(value) is not int or value <= 0:
        raise ValueError(f"invalid {label}")
    return value


def _timestamp(value):
    if type(value) not in (int, float) or not math.isfinite(value):
        raise ValueError("invalid timestamp")
    return float(value)


def _id_set(values, label):
    if not isinstance(values, (set, frozenset)):
        raise ValueError(f"{label} must be a set")
    if any(type(value) is not int or value <= 0 for value in values):
        raise ValueError(f"invalid {label}")
    return set(values)


def _is_owner_member(conn, member_id):
    row = conn.execute(
        "SELECT name,role,removed_at,COALESCE(kind,'') FROM members WHERE id=?",
        (member_id,),
    ).fetchone()
    return bool(
        row and row[0] == "owner" and row[1] == "member"
        and row[2] is None and row[3] != "external"
    )


def _member_is_eligible(conn, member_id, room_id):
    row = conn.execute(
        "SELECT name,role,removed_at,COALESCE(kind,''),bound_room_id,"
        "COALESCE(access_mode,'full') FROM members WHERE id=?", (member_id,)
    ).fetchone()
    # The installer-provisioned owner is the human authority, not an Agent
    # execution identity, even though its Hub role is also 'member'.
    if (not row or row[0] == "owner" or row[1] != "member"
            or row[2] is not None or row[5] == "readonly"):
        return False
    if row[3] == "external":
        if row[4] != room_id:
            return False
        setting = conn.execute(
            "SELECT value FROM hub_settings WHERE key='external_enabled'"
        ).fetchone()
        if not setting or setting[0] != "1":
            return False
    return True


def _has_task_link(conn, run_id, step_key):
    table = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' "
        "AND name='collaboration_task_links'"
    ).fetchone()
    if not table:
        return False
    return conn.execute(
        "SELECT 1 FROM collaboration_task_links WHERE run_id=? AND step_key=?",
        (run_id, step_key),
    ).fetchone() is not None


def _has_execution_binding(conn, run_id, step_key):
    """True when a paired executor already owns this step's protocol."""
    table = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' "
        "AND name='collaboration_execution_bindings'"
    ).fetchone()
    if not table:
        return False
    return conn.execute(
        "SELECT 1 FROM collaboration_execution_bindings WHERE run_id=? AND step_key=?",
        (run_id, step_key),
    ).fetchone() is not None


def _sync_linked_task_cancellation(conn, run_id, now):
    table = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' "
        "AND name='collaboration_task_links'"
    ).fetchone()
    if not table:
        return 0
    from collaboration_task_adapter import sync_terminal_tasks
    return sync_terminal_tasks(conn, run_id, now=now)


def _selected_ids(leader_id, worker_ids, reviewer_id):
    _positive_id(leader_id, "leader member ID")
    if not isinstance(worker_ids, tuple) or len(worker_ids) > 3:
        raise ValueError("worker_ids must be a tuple of at most three members")
    for member_id in worker_ids:
        _positive_id(member_id, "worker member ID")
    if reviewer_id is not None:
        _positive_id(reviewer_id, "reviewer member ID")
    selected = (leader_id,) + worker_ids + (() if reviewer_id is None else (reviewer_id,))
    if len(set(selected)) != len(selected):
        raise ValueError("collaboration roles must use distinct members")
    return selected


def create_run(conn, *, room_id, source_message_id, owner_id, now, deadline,
               actor_role, mode, eligible_member_ids, leader_id, worker_ids=(),
               reviewer_id=None, max_calls=5):
    """Persist a bounded DAG; source message must be an owner-authored chat.

    Idempotency is keyed by (room_id, source_message_id). Replays must carry
    the same owner, plan, budget and fixed deadline. The plan contains only
    opaque member IDs, role names and dependency keys, never user content.
    """
    _require_write(conn)
    room_id = _positive_id(room_id, "room ID")
    source_message_id = _positive_id(source_message_id, "source message ID")
    owner_id = _positive_id(owner_id, "owner ID")
    now = _timestamp(now)
    deadline = _timestamp(deadline)
    if actor_role != "owner":
        raise ValueError("owner authorization required")

    eligible = _id_set(eligible_member_ids, "eligible_member_ids")
    selected = _selected_ids(leader_id, worker_ids, reviewer_id)
    if not set(selected) <= eligible:
        raise ValueError("selected member is not eligible")
    steps = plan_collaboration(
        actor_role=actor_role,
        mode=mode,
        eligible={str(member_id) for member_id in eligible},
        leader=str(leader_id),
        workers=tuple(str(member_id) for member_id in worker_ids),
        reviewer=str(reviewer_id) if reviewer_id is not None else None,
        max_calls=max_calls,
    )
    plan_json = json.dumps(
        {
            "mode": mode,
            "steps": [
                {
                    "key": step.key,
                    "member_id": int(step.member),
                    "role": step.role,
                    "after": list(step.after),
                }
                for step in steps
            ],
        },
        sort_keys=True,
        separators=(",", ":"),
    )

    if not _is_owner_member(conn, owner_id):
        raise ValueError("active owner member required")

    room = conn.execute(
        "SELECT archived_at FROM rooms WHERE id=?", (room_id,)
    ).fetchone()
    if not room or room[0] is not None:
        raise ValueError("active room required")
    source = conn.execute(
        "SELECT room_id,author_id,kind,deleted_at,edited_at FROM messages WHERE id=?",
        (source_message_id,),
    ).fetchone()
    if (not source or source[0] != room_id or source[1] != owner_id
            or source[2] != "chat" or source[3] is not None):
        raise ValueError("source must be an active owner-authored room chat")
    source_edited_at = (
        _timestamp(source[4]) if source[4] is not None else None
    )

    existing = conn.execute(
        "SELECT id,owner_id,mode,plan_json,max_calls,deadline,source_message_edited_at "
        "FROM collaboration_runs WHERE room_id=? AND source_message_id=?",
        (room_id, source_message_id),
    ).fetchone()
    if existing:
        if tuple(existing[1:]) != (
            owner_id, mode, plan_json, max_calls, deadline, source_edited_at
        ):
            raise ValueError("source request conflicts with existing plan")
        return existing[0]

    if deadline <= now:
        raise ValueError("deadline must be in the future")

    for member_id in selected:
        if not _member_is_eligible(conn, member_id, room_id):
            raise ValueError(f"member {member_id} is not eligible in this room")

    run_id = uuid.uuid4().hex
    conn.execute(
        "INSERT INTO collaboration_runs"
        "(id,room_id,source_message_id,source_message_edited_at,owner_id,"
        "mode,plan_json,max_calls,calls_used,deadline,status,created_at,updated_at) "
        "VALUES(?,?,?,?,?,?,?,?,0,?,'active',?,?)",
        (run_id, room_id, source_message_id, source_edited_at, owner_id,
         mode, plan_json, max_calls, deadline, now, now),
    )
    conn.executemany(
        "INSERT INTO collaboration_steps"
        "(run_id,step_key,member_id,role,status) VALUES(?,?,?,?,'pending')",
        [(run_id, step.key, int(step.member), step.role) for step in steps],
    )
    conn.executemany(
        "INSERT INTO collaboration_dependencies(run_id,step_key,prerequisite) "
        "VALUES(?,?,?)",
        [(run_id, step.key, prerequisite)
         for step in steps for prerequisite in step.after],
    )
    return run_id


def _stop(conn, run_id, status, now):
    changed = conn.execute(
        "UPDATE collaboration_runs SET status=?,execution_enabled=0,updated_at=? "
        "WHERE id=? AND status='active'",
        (status, now, run_id),
    ).rowcount
    if changed:
        conn.execute(
            "UPDATE collaboration_steps SET status='cancelled',fence=NULL,ended_at=? "
            "WHERE run_id=? AND status IN ('pending','running')",
            (now, run_id),
        )
    return bool(changed)


def _active(conn, run_id, now):
    row = conn.execute(
        "SELECT status,deadline,room_id,source_message_id,owner_id,"
        "source_message_edited_at FROM collaboration_runs WHERE id=?", (run_id,)
    ).fetchone()
    if not row or row[0] != "active":
        return False
    if row[1] <= now:
        _stop(conn, run_id, "expired", now)
        return False
    room = conn.execute(
        "SELECT archived_at FROM rooms WHERE id=?", (row[2],)
    ).fetchone()
    if not room or room[0] is not None:
        _stop(conn, run_id, "cancelled", now)
        return False
    source = conn.execute(
        "SELECT room_id,author_id,kind,deleted_at,edited_at FROM messages WHERE id=?",
        (row[3],),
    ).fetchone()
    if (not source or source[0] != row[2] or source[1] != row[4]
            or source[2] != "chat" or source[3] is not None
            or source[4] != row[5]):
        _stop(conn, run_id, "cancelled", now)
        return False
    return True


def expire_due(conn, *, now):
    """Expire overdue runs and cancel archived-room runs; external work may continue."""
    _require_write(conn)
    now = _timestamp(now)
    due = conn.execute(
        "SELECT r.id,r.deadline,rm.archived_at,m.id AS message_id,m.deleted_at,"
        "m.edited_at,r.source_message_edited_at "
        "FROM collaboration_runs r "
        "JOIN rooms rm ON rm.id=r.room_id "
        "LEFT JOIN messages m ON m.id=r.source_message_id "
        "WHERE r.status='active' AND (r.deadline<=? OR rm.archived_at IS NOT NULL "
        "OR m.id IS NULL OR m.deleted_at IS NOT NULL "
        "OR m.edited_at IS NOT r.source_message_edited_at)",
        (now,),
    ).fetchall()
    for row in due:
        status = "expired" if row[1] <= now else "cancelled"
        _stop(conn, row[0], status, now)
        _sync_linked_task_cancellation(conn, row[0], now)
    return len(due)


def enable_run(conn, run_id, *, actor_id, actor_role, now):
    """Explicit owner opt-in; reservations stay inert until this transition.

    This switch only unlocks the explicit step tools. Runs bound to a paired
    executor keep their own signed-command protocol and never read this flag.
    """
    _require_write(conn)
    actor_id = _positive_id(actor_id, "actor ID")
    now = _timestamp(now)
    if actor_role != "owner":
        raise ValueError("owner authorization required")
    if not _is_owner_member(conn, actor_id):
        raise PermissionError("active owner member required")
    row = conn.execute(
        "SELECT owner_id,execution_enabled FROM collaboration_runs WHERE id=?",
        (run_id,),
    ).fetchone()
    if not row:
        return False
    if row[0] != actor_id:
        raise PermissionError("only the run owner may enable it")
    if not _active(conn, run_id, now):
        _sync_linked_task_cancellation(conn, run_id, now)
        return False
    if row[1]:
        return False
    changed = conn.execute(
        "UPDATE collaboration_runs SET execution_enabled=1,updated_at=? "
        "WHERE id=? AND status='active' AND execution_enabled=0",
        (now, run_id),
    ).rowcount
    return changed == 1


def claim_step(conn, run_id, step_key, *, member_id, eligible_member_ids, now):
    """Reserve one bounded attempt and return an internal fencing token.

    This is a database reservation only. The caller must still revalidate
    Provider readiness, credentials, permissions and context before execution.
    """
    return _claim_step(conn, run_id, step_key, member_id=member_id,
                       eligible_member_ids=eligible_member_ids, now=now,
                       linked=False)


def claim_explicit_step(conn, run_id, step_key, *, member_id,
                        eligible_member_ids, now, claim_id):
    """Owner-enabled reservation whose fence is the caller's idempotency key.

    Repeating the same claim_id for the same assigned member returns the
    original fence after a lost response. Every other caller loses.
    """
    _require_write(conn)
    member_id = _positive_id(member_id, "member ID")
    if (not isinstance(claim_id, str) or len(claim_id) != 32
            or any(char not in "0123456789abcdef" for char in claim_id)):
        raise ValueError("invalid claim ID")
    if not isinstance(run_id, str) or not run_id or not isinstance(step_key, str) or not step_key:
        raise ValueError("invalid run or step key")
    now = _timestamp(now)
    eligible = _id_set(eligible_member_ids, "eligible_member_ids")
    if member_id not in eligible:
        return None
    if not _active(conn, run_id, now):
        _sync_linked_task_cancellation(conn, run_id, now)
        return None
    run = conn.execute(
        "SELECT room_id,execution_enabled FROM collaboration_runs WHERE id=?",
        (run_id,),
    ).fetchone()
    if not run or not run[1] or not _member_is_eligible(conn, member_id, run[0]):
        return None
    step = conn.execute(
        "SELECT status,member_id,fence FROM collaboration_steps "
        "WHERE run_id=? AND step_key=?",
        (run_id, step_key),
    ).fetchone()
    if not step or step[1] != member_id:
        return None
    if step[0] == "running":
        return claim_id if step[2] == claim_id else None
    if step[0] != "pending":
        return None
    if _has_execution_binding(conn, run_id, step_key):
        return None
    fence = _claim_step(conn, run_id, step_key, member_id=member_id,
                        eligible_member_ids=eligible, now=now, linked=True,
                        fence=claim_id)
    return claim_id if fence is not None else None


def _claim_step(conn, run_id, step_key, *, member_id, eligible_member_ids, now,
                linked, fence=None):
    """Private transition shared with the explicitly bound execution adapter."""
    _require_write(conn)
    member_id = _positive_id(member_id, "member ID")
    if not isinstance(run_id, str) or not run_id or not isinstance(step_key, str) or not step_key:
        raise ValueError("invalid run or step key")
    now = _timestamp(now)
    eligible = _id_set(eligible_member_ids, "eligible_member_ids")
    if member_id not in eligible:
        return None
    if not _active(conn, run_id, now):
        _sync_linked_task_cancellation(conn, run_id, now)
        return None
    # A linked native Hub task is held by the adapter. The ledger-only claim
    # primitive must never bypass the task lifecycle or make that placeholder runnable.
    if _has_task_link(conn, run_id, step_key) != linked:
        return None
    run = conn.execute(
        "SELECT room_id FROM collaboration_runs WHERE id=?", (run_id,)
    ).fetchone()
    if not run or not _member_is_eligible(conn, member_id, run[0]):
        return None

    fence = fence or uuid.uuid4().hex
    changed = conn.execute(
        """
        UPDATE collaboration_steps SET status='running',fence=?,started_at=?,ended_at=NULL
        WHERE run_id=? AND step_key=? AND member_id=? AND status='pending'
          AND EXISTS (
              SELECT 1 FROM collaboration_runs r
              WHERE r.id=? AND r.status='active' AND r.calls_used<r.max_calls
          )
          AND NOT EXISTS (
              SELECT 1 FROM collaboration_dependencies d
              LEFT JOIN collaboration_steps p
                ON p.run_id=d.run_id AND p.step_key=d.prerequisite
              WHERE d.run_id=? AND d.step_key=?
                AND (p.status IS NULL OR p.status!='succeeded')
          )
        """,
        (fence, now, run_id, step_key, member_id, run_id, run_id, step_key),
    ).rowcount
    if not changed:
        return None
    budget = conn.execute(
        "UPDATE collaboration_runs SET calls_used=calls_used+1,updated_at=? "
        "WHERE id=? AND status='active' AND calls_used<max_calls",
        (now, run_id),
    )
    if budget.rowcount != 1:
        raise RuntimeError("collaboration call budget changed during reservation")
    return fence


def finish_step(conn, run_id, step_key, *, fence, succeeded, now):
    """Accept one matching completion; stale, duplicate and late results lose."""
    return _finish_step(conn, run_id, step_key, fence=fence,
                        succeeded=succeeded, now=now, linked=False)


def finish_explicit_step(conn, run_id, step_key, *, member_id, fence,
                         succeeded, now):
    """Accept one matching member/fence completion on an owner-enabled run."""
    _require_write(conn)
    member_id = _positive_id(member_id, "member ID")
    if (type(succeeded) is not bool or not isinstance(fence, str)
            or len(fence) != 32
            or any(char not in "0123456789abcdef" for char in fence)):
        raise ValueError("invalid completion")
    now = _timestamp(now)
    if not _active(conn, run_id, now):
        _sync_linked_task_cancellation(conn, run_id, now)
        return False
    row = conn.execute(
        "SELECT r.room_id,s.member_id,r.execution_enabled "
        "FROM collaboration_runs r "
        "JOIN collaboration_steps s ON s.run_id=r.id "
        "WHERE r.id=? AND s.step_key=?",
        (run_id, step_key),
    ).fetchone()
    if not row or not row[2] or row[1] != member_id:
        return False
    if _has_execution_binding(conn, run_id, step_key):
        return False
    return _finish_step(conn, run_id, step_key, fence=fence,
                        succeeded=succeeded, now=now, linked=True)


def _finish_step(conn, run_id, step_key, *, fence, succeeded, now, linked):
    """Private transition; the bound adapter must authenticate its receipt."""
    _require_write(conn)
    if type(succeeded) is not bool or not isinstance(fence, str) or not fence:
        raise ValueError("invalid completion")
    now = _timestamp(now)
    if not _active(conn, run_id, now):
        _sync_linked_task_cancellation(conn, run_id, now)
        return False
    if _has_task_link(conn, run_id, step_key) != linked:
        return False
    row = conn.execute(
        "SELECT r.room_id,s.member_id FROM collaboration_runs r "
        "JOIN collaboration_steps s ON s.run_id=r.id "
        "WHERE r.id=? AND s.step_key=?",
        (run_id, step_key),
    ).fetchone()
    if not row:
        return False
    member_still_eligible = _member_is_eligible(conn, row[1], row[0])
    accepted = succeeded and member_still_eligible
    changed = conn.execute(
        "UPDATE collaboration_steps SET status=?,fence=NULL,ended_at=? "
        "WHERE run_id=? AND step_key=? AND status='running' AND fence=?",
        ("succeeded" if accepted else "failed", now, run_id, step_key, fence),
    ).rowcount
    if not changed:
        return False
    if not accepted:
        _stop(conn, run_id, "failed", now)
        return True
    remaining = conn.execute(
        "SELECT 1 FROM collaboration_steps WHERE run_id=? AND status!='succeeded' LIMIT 1",
        (run_id,),
    ).fetchone()
    if not remaining:
        conn.execute(
            "UPDATE collaboration_runs SET status='succeeded',execution_enabled=0,updated_at=? "
            "WHERE id=? AND status='active'",
            (now, run_id),
        )
    else:
        conn.execute(
            "UPDATE collaboration_runs SET updated_at=? WHERE id=? AND status='active'",
            (now, run_id),
        )
    return True


def cancel_run(conn, run_id, *, actor_id, actor_role, now):
    """Owner-only logical cancellation; caller handles any linked task cleanup."""
    _require_write(conn)
    actor_id = _positive_id(actor_id, "actor ID")
    now = _timestamp(now)
    if actor_role != "owner":
        raise ValueError("owner authorization required")
    if not _is_owner_member(conn, actor_id):
        raise PermissionError("active owner member required")
    row = conn.execute(
        "SELECT owner_id FROM collaboration_runs WHERE id=?", (run_id,)
    ).fetchone()
    if not row:
        return False
    if row[0] != actor_id:
        raise PermissionError("only the run owner may cancel it")
    changed = _active(conn, run_id, now) and _stop(conn, run_id, "cancelled", now)
    _sync_linked_task_cancellation(conn, run_id, now)
    return changed


def snapshot(conn, run_id):
    """Return room-scoped metadata only; the caller must authorize room reads."""
    row = conn.execute(
        "SELECT id,room_id,source_message_id,owner_id,mode,status,"
        "max_calls,calls_used,deadline,execution_enabled "
        "FROM collaboration_runs WHERE id=?",
        (run_id,),
    ).fetchone()
    if row is None:
        return None
    dependencies = {}
    for step_key, prerequisite in conn.execute(
        "SELECT step_key,prerequisite FROM collaboration_dependencies "
        "WHERE run_id=? ORDER BY step_key,prerequisite",
        (run_id,),
    ):
        dependencies.setdefault(step_key, []).append(prerequisite)
    steps = conn.execute(
        "SELECT step_key,member_id,role,status FROM collaboration_steps "
        "WHERE run_id=? ORDER BY step_key",
        (run_id,),
    ).fetchall()
    return {
        "id": row[0],
        "room_id": row[1],
        "source_message_id": row[2],
        "owner_id": row[3],
        "mode": row[4],
        "status": row[5],
        "max_calls": row[6],
        "calls_used": row[7],
        "deadline": row[8],
        "execution_enabled": bool(row[9]),
        "steps": [
            {
                "key": step[0],
                "member_id": step[1],
                "role": step[2],
                "status": step[3],
                "after": dependencies.get(step[0], []),
            }
            for step in steps
        ],
    }
