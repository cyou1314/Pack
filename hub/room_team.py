"""Scoped execution groups and immutable task/room links.

Callers own the Hub transaction and authenticate the current task holder.
Room roster checks also apply to legacy tools that can carry room data.
"""
import hashlib
import json
import re


MAX_MEMBERS = 12
MAX_LANES = 6
MAX_BACKUPS = 3

SCHEMA = """
CREATE TABLE IF NOT EXISTS room_team_dispatch_identity (
    singleton INTEGER PRIMARY KEY CHECK(singleton=1),
    instance_id TEXT NOT NULL
);
INSERT OR IGNORE INTO room_team_dispatch_identity VALUES(1,lower(hex(randomblob(16))));
CREATE TABLE IF NOT EXISTS room_teams (
    room_id INTEGER PRIMARY KEY REFERENCES rooms(id),
    parent_task_id INTEGER UNIQUE REFERENCES tasks(id),
    return_message_id INTEGER REFERENCES messages(id)
);
CREATE TABLE IF NOT EXISTS room_team_members (
    room_id INTEGER NOT NULL REFERENCES room_teams(room_id),
    member_id INTEGER NOT NULL REFERENCES members(id),
    PRIMARY KEY(room_id, member_id)
);
CREATE INDEX IF NOT EXISTS room_team_member_rooms ON room_team_members(member_id, room_id);
CREATE TABLE IF NOT EXISTS room_team_operations (
    actor_id INTEGER NOT NULL REFERENCES members(id),
    operation_id TEXT NOT NULL,
    request_digest TEXT NOT NULL,
    room_id INTEGER NOT NULL REFERENCES rooms(id),
    task_ids TEXT NOT NULL,
    PRIMARY KEY(actor_id, operation_id)
);
CREATE TABLE IF NOT EXISTS room_team_moves (
    first_task INTEGER PRIMARY KEY REFERENCES tasks(id),
    recipient TEXT NOT NULL,
    digest TEXT NOT NULL,
    snapshot TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS room_team_lanes (
    task_id INTEGER PRIMARY KEY REFERENCES tasks(id),
    primary_id INTEGER NOT NULL REFERENCES members(id),
    backup_ids TEXT NOT NULL,
    may_delegate INTEGER NOT NULL CHECK(may_delegate IN (0,1))
);
CREATE TABLE IF NOT EXISTS room_team_origin (
    task_id INTEGER PRIMARY KEY REFERENCES room_team_lanes(task_id),
    memory TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS room_team_api_slots (
    task_id INTEGER NOT NULL REFERENCES room_team_lanes(task_id),
    member_id INTEGER NOT NULL REFERENCES members(id),
    operation_id TEXT NOT NULL,
    ready_until REAL NOT NULL,
    expires_at REAL NOT NULL,
    dispatched_at REAL,
    PRIMARY KEY(task_id, member_id)
);
CREATE TABLE IF NOT EXISTS room_team_review_inputs (
    reviewer_task_id INTEGER NOT NULL REFERENCES room_team_lanes(task_id),
    source_task_id INTEGER NOT NULL REFERENCES room_team_lanes(task_id),
    snapshot TEXT,
    PRIMARY KEY(reviewer_task_id, source_task_id)
);
CREATE INDEX IF NOT EXISTS room_team_review_source ON room_team_review_inputs(source_task_id);
CREATE TABLE IF NOT EXISTS room_task_checkpoints (
    task_id INTEGER PRIMARY KEY REFERENCES room_team_lanes(task_id),
    revision INTEGER NOT NULL CHECK(revision > 0),
    saved_by INTEGER NOT NULL REFERENCES members(id),
    body TEXT NOT NULL,
    saved_at REAL NOT NULL
);
"""


def initialize(conn):
    conn.executescript(SCHEMA)


def administrator(member):
    return member["role"] == "dispatcher" or (member["name"] == "owner" and member.get("kind") != "external")


def managed(conn, room_id):
    return conn.execute("SELECT 1 FROM room_teams WHERE room_id=?", (room_id,)).fetchone() is not None


def allowed(conn, member, room_id):
    if member.get("kind") == "external":
        return room_id == member.get("bound_room_id")
    if administrator(member) or not managed(conn, room_id):
        return True
    return conn.execute(
        "SELECT 1 FROM room_team_members WHERE room_id=? AND member_id=?",
        (room_id, member["id"]),
    ).fetchone() is not None


def require_room(conn, member, room_id):
    if not allowed(conn, member, room_id):
        raise ValueError("forbidden: room is outside this member's scope")


def visible_rooms(member, column):
    """Predicate for joined room IDs. Callers supply constant SQL identifiers."""
    if member.get("kind") == "external":
        return f"{column}=?", [member.get("bound_room_id")]
    if administrator(member):
        return "1=1", []
    return (
        f"(NOT EXISTS (SELECT 1 FROM room_teams x WHERE x.room_id={column}) "
        f"OR EXISTS (SELECT 1 FROM room_team_members x WHERE x.room_id={column} AND x.member_id=?))",
        [member["id"]],
    )


def members(conn, room_id):
    return conn.execute("""
        SELECT m.* FROM members m
        WHERE m.removed_at IS NULL AND m.role='member' AND m.name<>'owner'
          AND ((COALESCE(m.kind,'')<>'external' AND EXISTS (
              SELECT 1 FROM room_team_members g WHERE g.room_id=? AND g.member_id=m.id))
            OR (m.kind='external' AND m.bound_room_id=?))
        ORDER BY m.id""", (room_id, room_id)).fetchall()


def candidate(conn, name, room_id=None):
    if not isinstance(name, str) or not 1 <= len(name) <= 128:
        raise ValueError("invalid AI member name")
    row = conn.execute("SELECT * FROM members WHERE name=? AND removed_at IS NULL", (name,)).fetchone()
    if not row or row["role"] != "member" or row["name"] == "owner" or row["access_mode"] == "readonly":
        raise ValueError("AI member is unavailable")
    member = dict(row)
    if room_id is None:
        if member.get("kind") == "external":
            raise ValueError("external members require an invitation bound to this room")
    else:
        require_room(conn, member, room_id)
    return member


def dispatch_scope(conn, me, room_id, *, allow_archived=False):
    """Read account, installation and target in the same database snapshot."""
    actor = conn.execute("""
        SELECT id,name,role,kind,access_mode FROM members
        WHERE id=? AND token_hash=? AND removed_at IS NULL
    """, (me["id"], me["token_hash"])).fetchone()
    if (not actor or actor["kind"] == "external" or actor["access_mode"] == "readonly"
            or not administrator(dict(actor))):
        raise ValueError("forbidden: active room owner or dispatcher required")
    if not allow_archived:
        active(conn, room_id)
    team = conn.execute("SELECT parent_task_id FROM room_teams WHERE room_id=?", (room_id,)).fetchone()
    if not team or team["parent_task_id"] is not None:
        raise ValueError("select an active explicitly scoped team room")
    identity = conn.execute("SELECT instance_id FROM room_team_dispatch_identity WHERE singleton=1").fetchone()
    if not identity or not re.fullmatch(r"[0-9a-f]{32}", identity["instance_id"]):
        raise ValueError("room-team installation identity unavailable")
    return {"hub_id": identity["instance_id"], "actor_id": actor["id"], "room_id": room_id}


def guard_dispatch_scope(scope, expected_hub_id, expected_actor_id):
    if scope["hub_id"] != expected_hub_id or scope["actor_id"] != expected_actor_id:
        raise ValueError("room-team dispatch context changed")


def dispatch_status(conn, me, room_id, operation_id, expected_hub_id="", expected_actor_id=0):
    if not isinstance(operation_id, str) or not re.fullmatch(r"[0-9a-f]{32}", operation_id):
        raise ValueError("invalid room operation ID")
    scope = dispatch_scope(conn, me, room_id,
                           allow_archived=bool(expected_hub_id and expected_actor_id))
    if expected_hub_id or expected_actor_id:
        guard_dispatch_scope(scope, expected_hub_id, expected_actor_id)
    row = conn.execute("""
        SELECT room_id,task_ids FROM room_team_operations WHERE actor_id=? AND operation_id=?
    """, (me["id"], operation_id)).fetchone()
    ids = json.loads(row["task_ids"]) if row else []
    if row and (row["room_id"] != room_id or not isinstance(ids, list) or not 1 <= len(ids) <= MAX_LANES
                or any(type(x) is not int or x < 1 for x in ids) or len(set(ids)) != len(ids)):
        raise ValueError("original operation is not a launch in this room")
    return {"version": 1, **scope, "operation_id": operation_id,
            "observed": "recorded" if row else "not_found", "task_ids": ids}


def operation(conn, actor_id, operation_id, request):
    if not isinstance(operation_id, str) or not re.fullmatch(r"[0-9a-f]{32}", operation_id):
        raise ValueError("invalid room operation ID")
    digest = hashlib.sha256(json.dumps(request, sort_keys=True, ensure_ascii=False).encode()).hexdigest()
    row = conn.execute("SELECT * FROM room_team_operations WHERE actor_id=? AND operation_id=?",
                       (actor_id, operation_id)).fetchone()
    if not row:
        return digest, None
    if row["request_digest"] != digest:
        raise ValueError("room operation ID already used for a different request")
    return digest, {"room_id": row["room_id"], "task_ids": json.loads(row["task_ids"]), "replayed": True}


def record(conn, actor_id, operation_id, digest, room_id, task_ids):
    conn.execute("INSERT INTO room_team_operations VALUES(?,?,?,?,?)",
                 (actor_id, operation_id, digest, room_id, json.dumps(task_ids)))
    return {"room_id": room_id, "task_ids": task_ids, "replayed": False}


def room_name(name):
    if (not isinstance(name, str) or not 1 <= len(name) <= 40
            or any(c.isspace() or c in "/\\" or not c.isprintable() for c in name)):
        raise ValueError("room name must be 1–40 characters without whitespace or slashes")
    return name


def create(conn, name, selected, now, parent_task=None):
    room_name(name)
    if conn.execute("SELECT 1 FROM rooms WHERE name=?", (name,)).fetchone():
        raise ValueError("room name is already in use")
    room_id = conn.execute("INSERT INTO rooms(name, created_at) VALUES(?,?)", (name, now)).lastrowid
    conn.execute("INSERT INTO room_teams(room_id,parent_task_id) VALUES(?,?)", (room_id, parent_task))
    conn.executemany("INSERT INTO room_team_members(room_id,member_id) VALUES(?,?)",
                     [(room_id, member["id"]) for member in selected])
    return room_id


def active(conn, room_id):
    if not conn.execute("SELECT 1 FROM rooms WHERE id=? AND archived_at IS NULL", (room_id,)).fetchone():
        raise ValueError("active room required")


def text(value, cap, label):
    if not isinstance(value, str) or not value.strip() or len(value.encode()) > cap or "\0" in value:
        raise ValueError(f"invalid {label}")
    return value.strip()


def local_api(member):
    return member["name"].startswith("pack-agent-") and (member.get("profile") or "").startswith("Pack API Agent · ")


def api_provider(member):
    if local_api(member) and member.get("kind") != "external":
        provider = member["profile"].removeprefix("Pack API Agent · ")
        if provider in ("openai", "gemini-api"):
            return provider
    return None


def provider(member):
    return api_provider(member) if local_api(member) else member.get("provider")


def lane_plan(conn, room_id, lanes, *, child=False, api_members=None):
    if not isinstance(lanes, list) or not 1 <= len(lanes) <= MAX_LANES:
        raise ValueError("a team needs 1–6 independently assigned work items")
    approved = set(api_members or [])
    if len(approved) != len(api_members or []) or (child and approved):
        raise ValueError("invalid API selection")
    result = []
    used = set()
    for lane in lanes:
        if not isinstance(lane, dict) or set(lane) - {"member", "work", "backups"}:
            raise ValueError("invalid team work item")
        member = candidate(conn, lane.get("member"), room_id)
        work = text(lane.get("work"), 3000, "work item")
        backup_names = lane.get("backups", [])
        if not isinstance(backup_names, list) or len(backup_names) > MAX_BACKUPS:
            raise ValueError("a work item can have at most 3 standby accounts")
        backups = [candidate(conn, name, room_id) for name in backup_names]
        if backups and (not provider(member) or member.get("kind") == "external"
                        or any(alt.get("kind") == "external" or not provider(alt)
                               for alt in backups)):
            raise ValueError("standby AIs must be eligible task-queue members with a provider")
        if child and (backups or member.get("kind") == "external"):
            raise ValueError("subteam requires members who can join another room")
        for account in [member, *backups]:
            if local_api(account):
                if account["name"] not in approved or not api_provider(account):
                    raise ValueError("this API member needs explicit room approval")
                approved.remove(account["name"])
            if account["id"] in used:
                raise ValueError("assign each account to one work item or standby position")
            used.add(account["id"])
        result.append((member, work, backups))
    if approved:
        raise ValueError("unexpected API member")
    return result


def has_handoff_origin(conn, task_id):
    # Presence of the row, not the content of the transferred text, is the
    # durable boundary. Older Hub builds could leave live API slots on it.
    return conn.execute("SELECT 1 FROM room_team_origin WHERE task_id=?", (task_id,)).fetchone() is not None


def open_api_slots(conn, task_ids, plan, operation_id, now):
    # The submitting app has verified these member credentials. A short initial
    # window covers handoffs racing the first poll. Only that member can renew.
    for task_id, (primary, _, backups) in zip(task_ids, plan):
        for member in [primary, *backups]:
            if api_provider(member):
                if has_handoff_origin(conn, task_id):
                    raise ValueError("handoff tasks cannot acquire API positions")
                conn.execute("INSERT INTO room_team_api_slots VALUES(?,?,?,?,?,NULL)",
                             (task_id, member["id"], operation_id, now + 45, now + 7200))


def api_poll(conn, me, room_id, task_id, operation_id, now):
    active(conn, room_id)
    account = candidate(conn, me["name"], room_id)
    if account["id"] != me["id"] or not api_provider(account):
        raise ValueError("API identity required")
    row = conn.execute("""
        SELECT t.*, a.expires_at, a.dispatched_at FROM room_team_api_slots a
        JOIN tasks t ON t.id=a.task_id
        WHERE t.room_id=? AND t.id=? AND a.member_id=? AND a.operation_id=?
    """, (room_id, task_id, me["id"], operation_id)).fetchone()
    if not row:
        raise ValueError("no approved API position for this operation")
    action = "wait"
    if (has_handoff_origin(conn, task_id) or row["expires_at"] <= now or row["dispatched_at"] is not None
            or row["status"] in ("review", "done", "cancelled")
            or (row["status"] == "blocked" and row["fail_class"] != "team_dependencies")):
        action = "stop"
    else:
        conn.execute("UPDATE room_team_api_slots SET ready_until=? WHERE task_id=? AND member_id=?",
                     (min(now + 45, row["expires_at"]), task_id, me["id"]))
        if row["assignee"] == me["id"]:
            if row["status"] == "open" and (row["next_claim_at"] or 0) <= now:
                action = "claim"
            elif row["status"] == "claimed" and row["claim_token"] is None:
                action = "accept"
    return {"task_id": task_id, "room_id": room_id, "member_id": me["id"], "action": action}


def local_api_slot(conn, task_id, member_id, now):
    row = conn.execute("""
        SELECT task_id, member_id, operation_id FROM room_team_api_slots AS a
        WHERE task_id=? AND member_id=? AND dispatched_at IS NULL AND ready_until>? AND expires_at>?
          AND NOT EXISTS (SELECT 1 FROM room_team_origin WHERE task_id=a.task_id)
    """, (task_id, member_id, now, now)).fetchone()
    return dict(row) if row else None


def ready_api_slot(conn, task_id, member_id, now):
    return local_api_slot(conn, task_id, member_id, now) is not None


def expire_api_work(conn, now):
    # A reviewer still waiting for dependencies is released by its sources.
    # Once open, an expired slot must become visible for manual reconciliation.
    return conn.execute("""
        UPDATE tasks SET status='blocked', fail_class='unknown', updated_at=?,
                         result='本批 API 授权已到期，请核对任务进度后重新安排。'
        WHERE status='open' AND EXISTS (
            SELECT 1 FROM room_team_api_slots a
            WHERE a.task_id=tasks.id AND a.member_id=tasks.assignee AND a.expires_at<=?
        )
    """, (now, now)).rowcount


def consume_api_slot(conn, task, me, now):
    if not api_provider(me):
        raise ValueError("unsupported API member")
    changed = conn.execute("""
        UPDATE room_team_api_slots SET dispatched_at=?
        WHERE task_id=? AND member_id=? AND dispatched_at IS NULL AND expires_at>? AND ready_until>?
          AND NOT EXISTS (SELECT 1 FROM room_team_origin WHERE task_id=room_team_api_slots.task_id)
    """, (now, task["id"], me["id"], now, now))
    if changed.rowcount != 1:
        raise ValueError("API position expired or already dispatched")


def insert_lanes(conn, *, room_id, actor_id, title, brief, plan, now, delegate=False, review=False):
    task_ids = []
    for index, (member, work, backups) in enumerate(plan, 1):
        final_review = review and index == len(plan)
        lane_title = f"{title} · " + ("汇总复核" if final_review else f"{index}/{len(plan) - int(review)}")
        body = f"共同目标\n{brief}\n\n你的分工\n{work}"
        state = "blocked" if final_review else "open"
        failure = "team_dependencies" if final_review else None
        task_id = conn.execute(
            "INSERT INTO tasks(room_id,title,body,created_by,assignee,status,fail_class,created_at,updated_at)"
            " VALUES(?,?,?,?,?,?,?,?,?)", (room_id, lane_title, body, actor_id, member["id"], state, failure, now, now),
        ).lastrowid
        conn.execute("INSERT INTO room_team_lanes VALUES(?,?,?,?)",
                     (task_id, member["id"], json.dumps([a["id"] for a in backups]), int(delegate and index == 1)))
        conn.execute(
            "INSERT INTO messages(room_id,author_id,kind,body,task_id,created_at) VALUES(?,?,'task_card',?,?,?)",
            (room_id, actor_id, f"任务#{task_id} {lane_title}", task_id, now),
        )
        if final_review:
            conn.executemany(
                "INSERT INTO room_team_review_inputs(reviewer_task_id,source_task_id) VALUES(?,?)",
                [(task_id, source_id) for source_id in task_ids],
            )
        task_ids.append(task_id)
    return task_ids


def lane(conn, task_id):
    return conn.execute("SELECT * FROM room_team_lanes WHERE task_id=?", (task_id,)).fetchone()


def _reserved_actors(conn, task_id):
    """Stable Hub member IDs, including actors from already recorded handoffs."""
    row = conn.execute("""
        SELECT l.primary_id,l.backup_ids,t.assignee FROM room_team_lanes l
        JOIN tasks t ON t.id=l.task_id WHERE l.task_id=?
    """, (task_id,)).fetchone()
    if not row:
        return set()
    reserved = {row["primary_id"], *json.loads(row["backup_ids"])}
    if row["assignee"] is not None:
        reserved.add(row["assignee"])
    reserved.update(r["member_id"] for r in conn.execute("SELECT member_id FROM runs WHERE task_id=?", (task_id,)))
    reserved.update(r["id"] for r in conn.execute("""
        SELECT m.id FROM task_transfers x
        JOIN members m ON m.name=x.from_member OR m.name=x.to_member WHERE x.task_id=?
    """, (task_id,)))
    return reserved


def review_role_compatible(conn, task_id, member_id):
    """Keep work and review seats disjoint inside their explicit Hub dependency graph.

    This does not infer identity from names, provider configurations or model
    text, and never grants an assignment or permission on its own.
    """
    sources = conn.execute("""
        SELECT source_task_id FROM room_team_review_inputs WHERE reviewer_task_id=?
    """, (task_id,)).fetchall()
    if sources:
        for source in sources:
            source_id = source["source_task_id"]
            if member_id in _reserved_actors(conn, source_id):
                return False
            children = conn.execute("""
                SELECT t.id FROM room_teams x JOIN tasks t ON t.room_id=x.room_id
                JOIN room_team_lanes l ON t.id=l.task_id WHERE x.parent_task_id=?
            """, (source_id,)).fetchall()
            if any(member_id in _reserved_actors(conn, row["id"]) for row in children):
                return False
    parent = conn.execute("""
        SELECT x.parent_task_id FROM tasks t JOIN room_teams x ON x.room_id=t.room_id
        WHERE t.id=?
    """, (task_id,)).fetchone()
    source_id = (parent["parent_task_id"] if parent else None) or task_id
    reviewers = conn.execute("""
        SELECT reviewer_task_id FROM room_team_review_inputs WHERE source_task_id=?
    """, (source_id,)).fetchall()
    return not any(member_id in _reserved_actors(conn, row["reviewer_task_id"]) for row in reviewers)


def require_review_role(conn, task_id, member_id):
    if not review_role_compatible(conn, task_id, member_id):
        raise ValueError("this task's work and review assignments must remain separate")


def live_holder(conn, task, now):
    active(conn, task["room_id"])
    if task["lease_expires"] is None or task["lease_expires"] <= now:
        raise ValueError("task claim expired")
    row = lane(conn, task["id"])
    if not row:
        raise ValueError("task is not part of a managed team")
    return row


def quota_exhausted(member, now, freshness):
    used = member["quota_week_used_pct"]
    stamp = member["quota_updated_at"]
    reset = member["quota_week_reset_at"]
    return bool(used is not None and used >= 100 and stamp is not None and 0 <= now - stamp <= freshness
                and (reset is None or reset > now))


def prior_dispatch(conn, task):
    return conn.execute(
        "SELECT 1 FROM runs WHERE task_id=? AND claim_token=?",
        (task["id"], task["claim_token"]),
    ).fetchone() is not None


def standby(conn, task, now, heartbeat_fresh, quota_fresh, threshold):
    route = lane(conn, task["id"])
    if not route:
        return None
    used = {r["to_member"] for r in conn.execute("SELECT to_member FROM task_transfers WHERE task_id=?",
                                                 (task["id"],))}
    for member_id in json.loads(route["backup_ids"]):
        member = conn.execute("SELECT * FROM members WHERE id=? AND removed_at IS NULL", (member_id,)).fetchone()
        if (not member or member["id"] == task["assignee"] or member["name"] in used
                or member["role"] != "member" or member["kind"] == "external"
                or member["access_mode"] == "readonly" or not allowed(conn, dict(member), task["room_id"])
                or not review_role_compatible(conn, task["id"], member_id)):
            continue
        if local_api(dict(member)):
            # API providers need not expose account balance. Use explicit, task-scoped
            # readiness and a local cost reservation. Never fabricate a quota reading.
            if (api_provider(dict(member)) and not quota_exhausted(member, now, quota_fresh)
                    and ready_api_slot(conn, task["id"], member_id, now)):
                return member
            continue
        if (not member["provider"] or member["last_heartbeat"] is None or not 0 <= now - member["last_heartbeat"] <= heartbeat_fresh
                or member["quota_updated_at"] is None or not 0 <= now - member["quota_updated_at"] <= quota_fresh
                or (member["quota_week_reset_at"] is not None and member["quota_week_reset_at"] <= now)
                or member["quota_week_used_pct"] is None or member["quota_week_used_pct"] >= threshold):
            continue
        return member
    return None


def checkpoint(conn, task_id):
    row = conn.execute("SELECT revision,body,saved_at FROM room_task_checkpoints WHERE task_id=?",
                       (task_id,)).fetchone()
    return dict(row) if row else {"revision": 0, "body": "", "saved_at": None}


def save_checkpoint(conn, task_id, member_id, expected_revision, body, now):
    body = text(body, 4096, "task checkpoint")
    current = checkpoint(conn, task_id)
    if current["revision"] == expected_revision + 1 and current["body"] == body:
        return current
    if current["revision"] != expected_revision:
        raise ValueError("task checkpoint revision changed")
    conn.execute("""
        INSERT INTO room_task_checkpoints(task_id,revision,saved_by,body,saved_at) VALUES(?,?,?,?,?)
        ON CONFLICT(task_id) DO UPDATE SET revision=excluded.revision,saved_by=excluded.saved_by,
                                          body=excluded.body,saved_at=excluded.saved_at
    """, (task_id, expected_revision + 1, member_id, body, now))
    return checkpoint(conn, task_id)


def waiting_on_review_inputs(conn, task_id):
    return conn.execute(
        "SELECT 1 FROM room_team_review_inputs WHERE reviewer_task_id=? AND snapshot IS NULL",
        (task_id,),
    ).fetchone() is not None


def review_inputs(conn, task_id):
    return [json.loads(r["snapshot"]) for r in conn.execute(
        "SELECT snapshot FROM room_team_review_inputs WHERE reviewer_task_id=? AND snapshot IS NOT NULL"
        " ORDER BY source_task_id", (task_id,),
    )]


def release_ready_reviews(conn, source_task_id, now):
    """Freeze the agreed results and release the review in the same transaction."""
    reviewers = conn.execute("""
        SELECT r.id FROM room_team_review_inputs d
        JOIN tasks r ON r.id=d.reviewer_task_id
        JOIN rooms rm ON rm.id=r.room_id AND rm.archived_at IS NULL
        WHERE d.source_task_id=? AND r.status='blocked' AND r.fail_class='team_dependencies'
    """, (source_task_id,)).fetchall()
    for reviewer in reviewers:
        sources = conn.execute("""
            SELECT s.id,s.title,s.result,s.status FROM room_team_review_inputs d
            JOIN tasks s ON s.id=d.source_task_id WHERE d.reviewer_task_id=? ORDER BY s.id
        """, (reviewer["id"],)).fetchall()
        if any(s["status"] not in ("review", "done") for s in sources):
            continue
        for source in sources:
            text = source["result"] or ""
            snap = {"task_id": source["id"], "title": source["title"], "excerpt": text[:1000],
                    "truncated": len(text) > 1000}
            conn.execute("UPDATE room_team_review_inputs SET snapshot=? WHERE reviewer_task_id=? AND source_task_id=?",
                         (json.dumps(snap, ensure_ascii=False), reviewer["id"], source["id"]))
        conn.execute("UPDATE tasks SET status='open',fail_class=NULL,updated_at=? WHERE id=?",
                     (now, reviewer["id"]))


def progress(conn, room_id, task_id, now):
    """Snapshot metadata only; never include checkpoint text or dispatch authority."""
    row = conn.execute("""
        SELECT t.id,t.status,t.attempts,m.name AS assignee,l.task_id AS lane,
               c.revision,x.room_id AS child_id,x.return_message_id AS returned
        FROM tasks t
        LEFT JOIN room_team_lanes l ON l.task_id=t.id
        LEFT JOIN members m ON m.id=t.assignee AND m.removed_at IS NULL
        LEFT JOIN room_task_checkpoints c ON c.task_id=t.id
        LEFT JOIN room_teams x ON x.parent_task_id=t.id
        WHERE t.id=? AND t.room_id=?
    """, (task_id, room_id)).fetchone()
    if not row:
        raise ValueError("task is not in the selected room")
    output = {"version": 1, "room_id": room_id, "task_id": task_id, "progress": None}
    if row["lane"] is None:
        return output
    total, ready = conn.execute("""
        SELECT COUNT(*),COUNT(snapshot) FROM room_team_review_inputs
        WHERE reviewer_task_id=?
    """, (task_id,)).fetchone()
    pending = row["status"] == "claimed" and conn.execute("""
        SELECT 1 FROM task_transfers WHERE task_id=? AND to_member=? AND status='pending'
        AND (expires_at IS NULL OR expires_at>?)
    """, (task_id, row["assignee"], now)).fetchone()
    recorded = conn.execute("""
        SELECT 1 FROM runs WHERE task_id=?
        UNION ALL SELECT 1 FROM room_team_api_slots WHERE task_id=? AND dispatched_at IS NOT NULL
        LIMIT 1
    """, (task_id, task_id)).fetchone()
    # Old/non-API workers need not register runs. Only never-claimed work is
    # marked so; after any claim, missing receipts cannot imply no dispatch.
    if row["status"] in ("review", "done"):
        dispatch = "result_recorded"
    elif recorded:
        dispatch = "execution_recorded"
    elif row["status"] == "open" and row["attempts"] == 0 and not pending:
        dispatch = "not_claimed"
    else:
        dispatch = "uncertain"
    output["progress"] = {
        "status": row["status"], "assignee": row["assignee"], "handoff_awaiting": bool(pending),
        "checkpoint_revision": row["revision"], "dispatch": dispatch, "review_total": total, "review_ready": ready,
        "child": ("returned" if row["returned"] is not None else "waiting") if row["child_id"] else "none",
    }
    return output


def _frozen_text_state(conn, room_id, task_id, status, snapshot):
    """Compare only the frozen title and result text, never approval or attachments."""
    if status not in ("review", "done"):
        return "not_delivered"
    if not isinstance(snapshot, str) or len(snapshot) > 16384:
        return "unknown"
    try:
        snap = json.loads(snapshot)
        if (not isinstance(snap, dict) or set(snap) != {"task_id", "title", "excerpt", "truncated"}
                or type(snap["task_id"]) is not int or snap["task_id"] != task_id
                or not isinstance(snap["title"], str) or not isinstance(snap["excerpt"], str)
                or type(snap["truncated"]) is not bool or len(snap["excerpt"]) > 1000
                or (snap["truncated"] and len(snap["excerpt"]) != 1000)
                or json.dumps(snap, ensure_ascii=False) != snapshot):
            return "unknown"
        # Compare the exact prefix as bytes, including embedded NUL. Read at
        # most one extra byte beyond it, even for an arbitrarily large result.
        current = conn.execute("""
            SELECT title, substr(CAST(result AS BLOB), 1, length(CAST(:excerpt AS BLOB)) + 1) AS sample,
                   CAST(:excerpt AS BLOB) AS frozen
            FROM tasks WHERE id=:task_id AND room_id=:room_id AND typeof(result)='text'
        """, {"excerpt": snap["excerpt"], "task_id": task_id, "room_id": room_id}).fetchone()
    except (ValueError, RecursionError):
        return "unknown"
    if not current:
        return "unknown"
    sample, frozen = current["sample"] or b"", current["frozen"]
    if current["title"] != snap["title"] or not sample.startswith(frozen):
        return "changed"
    if snap["truncated"] != (len(sample) > len(frozen)):
        return "changed"
    return "excerpt_only" if snap["truncated"] else "same_text"


def batch_progress(conn, room_id, task_id, now, ids):
    """Report an already verified originating receipt in this read snapshot."""
    if (not isinstance(ids, list) or not 1 <= len(ids) <= MAX_LANES
            or any(type(i) is not int or i <= 0 for i in ids)
            or len(set(ids)) != len(ids) or task_id not in ids):
        raise ValueError("invalid room team delivery")
    output = []
    for other_id in ids:
        info = progress(conn, room_id, other_id, now)["progress"]
        if info is None:
            raise ValueError("delivery includes an unmanaged task")
        # Do not return any result, checkpoint text, routing notes or member
        # identities in the batch. The per-task card retains its normal view.
        state = dict(info)
        del state["assignee"]
        output.append({"task_id": other_id, "progress": state})
    reviewers = [r for r in output if r["progress"]["review_total"]]
    if (len(reviewers) > 1 or (reviewers and
            (reviewers[0]["task_id"] != ids[-1] or reviewers[0]["progress"]["review_total"] != len(ids) - 1))):
        raise ValueError("unverified room team review linkage")
    if reviewers:
        inputs = {row["source_task_id"]: row["snapshot"] for row in conn.execute("""
            SELECT source_task_id,snapshot FROM room_team_review_inputs WHERE reviewer_task_id=?
        """, (reviewers[0]["task_id"],))}
        if set(inputs) != set(ids[:-1]):
            raise ValueError("unverified room team review linkage")
        if all(snapshot is not None for snapshot in inputs.values()):
            for item in output[:-1]:
                source = item["task_id"]
                item["frozen_text"] = _frozen_text_state(
                    conn, room_id, source, item["progress"]["status"], inputs[source])
    return output


def child_result_pending(conn, task_id):
    """The same write transaction must guard the parent completion."""
    return conn.execute(
        "SELECT 1 FROM room_teams WHERE parent_task_id=? AND return_message_id IS NULL",
        (task_id,),
    ).fetchone() is not None


def return_child(conn, room_id, now):
    link = conn.execute("SELECT * FROM room_teams WHERE room_id=?", (room_id,)).fetchone()
    if not link or not link["parent_task_id"] or link["return_message_id"]:
        return None
    rows = conn.execute("""
        SELECT t.id,t.title,t.status,t.result FROM tasks t JOIN room_team_lanes w ON w.task_id=t.id
        WHERE t.room_id=? ORDER BY t.id""", (room_id,)).fetchall()
    if not rows or any(r["status"] not in ("review", "done") for r in rows):
        return None
    parent = conn.execute("""
        SELECT t.* FROM tasks t JOIN rooms r ON r.id=t.room_id WHERE t.id=? AND r.archived_at IS NULL
    """, (link["parent_task_id"],)).fetchone()
    if not parent or parent["status"] == "cancelled":
        return None
    child = conn.execute("SELECT name FROM rooms WHERE id=?", (room_id,)).fetchone()
    lines = [f"任务#{parent['id']} 的子群「{child['name']}」已提交结果，待验收"]
    for row in rows:
        result = (row["result"] or "").strip()[:800]
        lines.append(f"任务#{row['id']} {row['title']}\n{result}")
    dispatcher = conn.execute("SELECT id FROM members WHERE role='dispatcher'").fetchone()
    message_id = conn.execute(
        "INSERT INTO messages(room_id,author_id,kind,body,task_id,created_at) VALUES(?,?,'report',?,?,?)",
        (parent["room_id"], dispatcher["id"], "\n\n".join(lines), parent["id"], now),
    ).lastrowid
    conn.execute("UPDATE room_teams SET return_message_id=? WHERE room_id=?", (message_id, room_id))
    return message_id


def origin(conn, task_id):
    row = conn.execute("SELECT memory FROM room_team_origin WHERE task_id=?", (task_id,)).fetchone()
    return row["memory"] if row else ""


def restore_progress(conn, task_ids, resume, actor_id, now):
    if not isinstance(resume, dict) or set(resume) != {"memory", "checkpoints"}:
        raise ValueError("invalid handoff data")
    memory = text(resume["memory"], 65536, "transferred memory")
    progress = resume["checkpoints"]
    if not isinstance(progress, list) or len(progress) != len(task_ids):
        raise ValueError("progress must match each assigned task")
    for task_id, body in zip(task_ids, progress):
        if not isinstance(body, str):
            raise ValueError("invalid task checkpoint")
        conn.execute("INSERT INTO room_team_origin VALUES(?,?)", (task_id, memory))
        if body:
            save_checkpoint(conn, task_id, actor_id, 0, body, now)


def move_batch(conn, room_id, task_id, recipient, confirm, now, pinned):
    """Freeze a reviewed, idle batch and retain the receipt for the same receiver."""
    if not re.fullmatch("[a-f0-9]{64}", recipient):
        raise ValueError("目标设备标识有误")
    active(conn, room_id)
    team = conn.execute("SELECT * FROM room_teams WHERE room_id=?", (room_id,)).fetchone()
    if not team or team["parent_task_id"]:
        raise ValueError("请从主群选择分工任务")
    operation = conn.execute("""
        SELECT o.operation_id,o.task_ids FROM room_team_operations o
        JOIN json_each(o.task_ids) item ON item.value=?
        WHERE o.room_id=?
    """, (task_id, room_id)).fetchone()
    if not operation:
        raise ValueError("请选择通过「群内分工」派发的任务")
    ids = json.loads(operation["task_ids"])
    saved = conn.execute("SELECT * FROM room_team_moves WHERE first_task=?", (ids[0],)).fetchone()
    if saved:
        if saved["recipient"] != recipient or (confirm and confirm != saved["digest"]):
            raise ValueError("已移交的批次只能补发给原设备")
        return {"snapshot": json.loads(saved["snapshot"]), "digest": saved["digest"], "moved": True, "fresh_stop": False}

    summary = conn.execute("SELECT data FROM room_summaries WHERE room_id=?", (room_id,)).fetchone()
    prior_memory = origin(conn, ids[0])
    memory = [prior_memory] if prior_memory else []
    memory.append("原群摘要\n" + (summary["data"] if summary else "{}"))
    items = []
    title = brief = None
    for tid in ids:
        row = conn.execute("SELECT * FROM tasks WHERE id=? AND room_id=?", (tid, room_id)).fetchone()
        if (not row or not lane(conn, tid) or pinned(row["title"], row["body"])
                or conn.execute("SELECT 1 FROM room_teams WHERE parent_task_id=?", (tid,)).fetchone()):
            raise ValueError("此批次含子群或指定执行环境的分工，需在原群处理")
        if row["status"] == "review":
            raise ValueError("请先在原群验收已提交的结果")
        if row["status"] == "done":
            result = row["result"] or ""
            excerpt = result[:1000] + ("（已截取）" if len(result) > 1000 else "")
            memory.append(f"原任务 #{tid} {row['title']}（{row['status']}）\n{excerpt}")
            continue
        if (row["status"] not in ("open", "blocked") or row["claim_token"]
                or conn.execute("SELECT 1 FROM runs WHERE task_id=?", (tid,)).fetchone()
                or conn.execute("SELECT 1 FROM task_transfers WHERE task_id=? AND status='pending'", (tid,)).fetchone()
                or (row["status"] == "blocked" and row["fail_class"] not in ("quota", "team_dependencies")
                    and not (row["attempts"] == 0 and row["fail_class"] == "unknown"))):
            raise ValueError("本批存在执行中、已取消或回执待核对的分工，请先在原群核对")
        parts = row["body"].removeprefix("共同目标\n").split("\n\n你的分工\n")
        if len(parts) != 2 or (brief is not None and parts[0] != brief):
            raise ValueError("无法可靠拆分原任务内容")
        brief, work = parts
        title = row["title"].rsplit(" · ", 1)[0]
        review = conn.execute("SELECT 1 FROM room_team_review_inputs WHERE reviewer_task_id=?", (tid,)).fetchone()
        items.append({"source": tid, "work": work, "checkpoint": checkpoint(conn, tid)["body"],
                      "review": bool(review and items)})
    if not items:
        raise ValueError("本批已经交付，没有需要继续的分工")
    snapshot = {"version": 1, "title": title, "brief": brief, "items": items,
                "memory": text("\n\n".join(memory), 65536, "transferred memory")}
    raw = json.dumps(snapshot, ensure_ascii=False, sort_keys=True)
    digest = hashlib.sha256((recipient + operation["operation_id"] + raw).encode()).hexdigest()
    snapshot["id"] = digest[:32]
    if confirm:
        if confirm != digest:
            raise ValueError("任务或摘要已变化，请重新预览")
        for item in items:
            changed = conn.execute("""
                UPDATE tasks SET status='cancelled', result='已交接到另一台 Mac', updated_at=?
                WHERE id=? AND status IN ('open','blocked') AND claim_token IS NULL
            """, (now, item["source"]))
            if changed.rowcount != 1:
                raise ValueError("任务状态已变化，请重新预览")
        conn.execute("INSERT INTO room_team_moves VALUES(?,?,?,?)",
                     (ids[0], recipient, digest, json.dumps(snapshot, ensure_ascii=False)))
    # Set only for the call that atomically stopped the source. A replay is
    # never authority to issue another external Drive POST.
    return {"snapshot": snapshot, "digest": digest, "moved": bool(confirm), "fresh_stop": bool(confirm)}
