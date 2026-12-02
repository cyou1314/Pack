"""SQLite schema, migrations and audit storage for the Pack Hub."""
import json
import os
import re
import secrets
import sqlite3
import time

TASK_REF_RE = re.compile(r"任务#(\d+)")


def connect(path):
    conn = sqlite3.connect(path, timeout=30)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA foreign_keys=ON")
    conn.execute("PRAGMA busy_timeout=30000")
    return conn


SCHEMA = """
CREATE TABLE IF NOT EXISTS members(
  id INTEGER PRIMARY KEY, name TEXT UNIQUE NOT NULL, role TEXT NOT NULL,
  token_hash TEXT NOT NULL, profile TEXT, last_heartbeat REAL, created_at REAL NOT NULL,
  avatar TEXT);
CREATE TABLE IF NOT EXISTS rooms(
  id INTEGER PRIMARY KEY, name TEXT UNIQUE NOT NULL, created_at REAL NOT NULL);
CREATE TABLE IF NOT EXISTS messages(
  id INTEGER PRIMARY KEY, room_id INTEGER NOT NULL, author_id INTEGER NOT NULL,
  kind TEXT NOT NULL, body TEXT NOT NULL, task_id INTEGER, created_at REAL NOT NULL,
  deleted_at REAL, edited_at REAL);
CREATE INDEX IF NOT EXISTS idx_messages_room ON messages(room_id, id);
CREATE INDEX IF NOT EXISTS idx_messages_approval_task
  ON messages(task_id, id DESC) WHERE kind='approval_request';
CREATE INDEX IF NOT EXISTS idx_messages_dispatch_decisions
  ON messages(author_id, id) WHERE kind IN ('chat','decision');
CREATE TABLE IF NOT EXISTS tasks(
  id INTEGER PRIMARY KEY, room_id INTEGER NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL,
  created_by INTEGER NOT NULL, assignee INTEGER, status TEXT NOT NULL,
  claim_token TEXT, lease_expires REAL, attempts INTEGER NOT NULL DEFAULT 0,
  result TEXT, envelope TEXT, review_note TEXT, fail_class TEXT, next_claim_at REAL,
  created_at REAL NOT NULL, updated_at REAL NOT NULL);
CREATE TABLE IF NOT EXISTS audit(
  id INTEGER PRIMARY KEY, ts REAL NOT NULL, actor TEXT NOT NULL, action TEXT NOT NULL,
  detail TEXT, task_id INTEGER);
CREATE TABLE IF NOT EXISTS room_summaries(
  room_id INTEGER PRIMARY KEY, data TEXT NOT NULL,
  updated_at REAL NOT NULL, updated_by TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS desktop_lock(
  id INTEGER PRIMARY KEY CHECK(id=1),
  holder TEXT, task_id INTEGER, acquired_at REAL, generation TEXT,
  fenced INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS task_templates(
  id INTEGER PRIMARY KEY, name TEXT UNIQUE NOT NULL, title_tpl TEXT NOT NULL,
  body_tpl TEXT NOT NULL, assignee TEXT NOT NULL DEFAULT '',
  updated_at REAL NOT NULL, updated_by TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS approval_rules(
  id INTEGER PRIMARY KEY, action TEXT NOT NULL DEFAULT '', target TEXT NOT NULL DEFAULT '',
  effect TEXT NOT NULL, source TEXT NOT NULL DEFAULT '', enabled INTEGER NOT NULL DEFAULT 1,
  created_by TEXT NOT NULL, created_at REAL NOT NULL, UNIQUE(action, target));
CREATE TABLE IF NOT EXISTS egress_rules(
  id INTEGER PRIMARY KEY, pattern TEXT NOT NULL UNIQUE, effect TEXT NOT NULL,
  source TEXT NOT NULL DEFAULT '', enabled INTEGER NOT NULL DEFAULT 1,
  created_by TEXT NOT NULL, created_at REAL NOT NULL);
CREATE TABLE IF NOT EXISTS review_log(
  id INTEGER PRIMARY KEY, task_id INTEGER NOT NULL, target_url TEXT NOT NULL,
  owner_quote TEXT NOT NULL, member_desc TEXT NOT NULL, verdict TEXT NOT NULL,
  reviewer TEXT NOT NULL, created_at REAL NOT NULL);
CREATE INDEX IF NOT EXISTS idx_review_log_task_time
  ON review_log(task_id, created_at);
CREATE TABLE IF NOT EXISTS runs(
  id INTEGER PRIMARY KEY, task_id INTEGER NOT NULL, member_id INTEGER NOT NULL,
  fence INTEGER NOT NULL, claim_token TEXT, status TEXT NOT NULL DEFAULT 'running',
  outcome TEXT, detail TEXT, started_at REAL NOT NULL, ended_at REAL,
  UNIQUE(task_id, fence));
CREATE UNIQUE INDEX IF NOT EXISTS idx_runs_one_running ON runs(task_id) WHERE status='running';
CREATE TABLE IF NOT EXISTS member_memory(
  member TEXT NOT NULL, scope TEXT NOT NULL, key TEXT NOT NULL DEFAULT '',
  text TEXT NOT NULL, version_id INTEGER NOT NULL, updated_at REAL NOT NULL,
  PRIMARY KEY (member, scope, key));
CREATE TABLE IF NOT EXISTS member_memory_versions(
  id INTEGER PRIMARY KEY, member TEXT NOT NULL, scope TEXT NOT NULL,
  key TEXT NOT NULL DEFAULT '', text TEXT NOT NULL, author TEXT NOT NULL,
  origin TEXT NOT NULL, source_refs TEXT NOT NULL DEFAULT '[]',
  size INTEGER NOT NULL, created_at REAL NOT NULL);
CREATE INDEX IF NOT EXISTS idx_memver ON member_memory_versions(member, scope, key, id DESC);
CREATE TABLE IF NOT EXISTS task_transfers(
  id INTEGER PRIMARY KEY, task_id INTEGER NOT NULL, from_member TEXT NOT NULL,
  to_member TEXT NOT NULL, reason TEXT, actor TEXT NOT NULL, created_at REAL NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending', accepted_at REAL, expires_at REAL);
CREATE INDEX IF NOT EXISTS idx_transfers_task ON task_transfers(task_id, id);
CREATE TABLE IF NOT EXISTS skills(
  id INTEGER PRIMARY KEY, name TEXT UNIQUE NOT NULL, description TEXT NOT NULL DEFAULT '',
  current_version INTEGER NOT NULL DEFAULT 0, updated_at REAL NOT NULL);
CREATE TABLE IF NOT EXISTS skill_versions(
  id INTEGER PRIMARY KEY, skill_id INTEGER NOT NULL, version INTEGER NOT NULL,
  body TEXT NOT NULL, created_by TEXT NOT NULL, created_at REAL NOT NULL,
  UNIQUE(skill_id, version));
CREATE INDEX IF NOT EXISTS idx_skillver ON skill_versions(skill_id, version DESC);
CREATE TABLE IF NOT EXISTS member_skills(
  member_id INTEGER NOT NULL, skill_id INTEGER NOT NULL, enabled INTEGER NOT NULL DEFAULT 1,
  PRIMARY KEY (member_id, skill_id));
CREATE TABLE IF NOT EXISTS attachments(
  id INTEGER PRIMARY KEY, sha256 TEXT NOT NULL, mime TEXT NOT NULL,
  size INTEGER NOT NULL, original_name TEXT NOT NULL DEFAULT '',
  uploader_id INTEGER NOT NULL, room_id INTEGER NOT NULL,
  message_id INTEGER, created_at REAL NOT NULL);
CREATE INDEX IF NOT EXISTS idx_attach_msg ON attachments(message_id);
CREATE INDEX IF NOT EXISTS idx_attach_room ON attachments(room_id, id);
CREATE TABLE IF NOT EXISTS pair_codes(
  id INTEGER PRIMARY KEY, code_hash TEXT UNIQUE NOT NULL,
  member_name TEXT NOT NULL, provider TEXT NOT NULL DEFAULT '',
  bound_room_id INTEGER NOT NULL, display_name TEXT,
  reclaim INTEGER NOT NULL DEFAULT 0,
  created_by TEXT NOT NULL, created_at REAL NOT NULL, expires_at REAL NOT NULL,
  redeemed_member_id INTEGER, redeemed_at REAL, revoked_at REAL,
  fail_count INTEGER NOT NULL DEFAULT 0, locked_at REAL);
CREATE TABLE IF NOT EXISTS member_read_cursors(
  member_id INTEGER NOT NULL, room_id INTEGER NOT NULL,
  cursor_id INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (member_id, room_id));
CREATE TABLE IF NOT EXISTS hub_settings(
  key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS message_op_keys(
  member_id INTEGER NOT NULL, op_key TEXT NOT NULL, message_id INTEGER,
  created_at REAL NOT NULL, PRIMARY KEY (member_id, op_key));
CREATE TABLE IF NOT EXISTS pair_attempts(
  id INTEGER PRIMARY KEY, ts REAL NOT NULL, success INTEGER NOT NULL DEFAULT 0);
CREATE INDEX IF NOT EXISTS idx_pair_attempts_ts ON pair_attempts(ts);
"""


AUDIT_TASK_RE = re.compile(r"^task ([0-9]+)(?:$|[: ])")
SQLITE_INT_MAX = (1 << 63) - 1


def _bounded_task_id(match):
    """把正则捕获的十进制任务号限制在 SQLite 有符号 64 位整数范围。"""
    if not match:
        return None
    digits = match.group(1).lstrip("0") or "0"
    if len(digits) > 19:
        return None
    value = int(digits)
    return value if value <= SQLITE_INT_MAX else None


def _audit_task_id(detail):
    if not isinstance(detail, str):
        return None
    return _bounded_task_id(AUDIT_TASK_RE.match(detail))


def audit(conn, actor, action, detail=""):
    """写审计时同步提取标准 task 前缀，供 task_audit 使用结构化索引。"""
    conn.execute(
        "INSERT INTO audit(ts,actor,action,detail,task_id) VALUES(?,?,?,?,?)",
        (time.time(), actor, action, detail, _audit_task_id(detail)))


def _task_audit_events(conn, task_id):
    """按结构化 task_id 读取任务事件，额外读取一行用于截断判断。"""
    rows = conn.execute(
        """SELECT ts, actor, action, detail FROM audit
           WHERE task_id=? ORDER BY id ASC LIMIT 201""",
        (task_id,)).fetchall()
    return [dict(r) for r in rows[:200]], len(rows) > 200


def initialize(conn, base, *, avatar_for, hash_token, used_combos, avatar_combo):
    # WAL is a persistent database mode: set it once at initialization rather
    # than issuing a journal-mode transition check for every tool connection.
    conn.execute("PRAGMA journal_mode=WAL")
    conn.executescript(SCHEMA)
    desktop_cols = [r[1] for r in conn.execute("PRAGMA table_info(desktop_lock)")]
    if "generation" not in desktop_cols:
        conn.execute("ALTER TABLE desktop_lock ADD COLUMN generation TEXT")
    if "fenced" not in desktop_cols:
        conn.execute("ALTER TABLE desktop_lock ADD COLUMN fenced INTEGER NOT NULL DEFAULT 0")
    # Legacy held locks without a generation remain unverifiable until released.
    # audit() is used while init creates the dispatcher, so the additive column
    # must exist before any initialization audit event can be written.
    acols = [r[1] for r in conn.execute("PRAGMA table_info(audit)").fetchall()]
    if "task_id" not in acols:
        conn.execute("ALTER TABLE audit ADD COLUMN task_id INTEGER")
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_audit_task ON audit(task_id, id)")
    conn.execute("INSERT OR IGNORE INTO rooms(name,created_at) VALUES('pack-main',?)", (time.time(),))
    # 存量 DB 的 members 可能没有 avatar 列：迁移必须先于下面带 avatar 的
    # dispatcher INSERT，否则全新/未迁移 DB 在建调度员时就炸（顺序坑）。
    cols = [r[1] for r in conn.execute("PRAGMA table_info(members)").fetchall()]
    if "avatar" not in cols:
        conn.execute("ALTER TABLE members ADD COLUMN avatar TEXT")
    for r in conn.execute("SELECT id, name FROM members WHERE avatar IS NULL").fetchall():
        conn.execute("UPDATE members SET avatar=? WHERE id=?",
                     (json.dumps(avatar_for(r["name"])), r["id"]))
    row = conn.execute("SELECT id FROM members WHERE role='dispatcher'").fetchone()
    if not row:
        tok = "pk-disp-" + secrets.token_urlsafe(32)
        conn.execute("INSERT INTO members(name,role,token_hash,created_at,avatar) VALUES('dispatcher','dispatcher',?,?,?)",
                     (hash_token(tok), time.time(), json.dumps(avatar_for("dispatcher"))))
        audit(conn, "system", "init", "dispatcher created")
        _tok_path = os.path.join(base, ".dispatcher_token")
        _tmp_path = _tok_path + f".tmp-{os.getpid()}"
        _fd = os.open(_tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(_fd, "w") as f:
            f.write(tok)
        os.replace(_tmp_path, _tok_path)
    tcols = [r[1] for r in conn.execute("PRAGMA table_info(tasks)").fetchall()]
    if "envelope" not in tcols:
        conn.execute("ALTER TABLE tasks ADD COLUMN envelope TEXT")
    if "fail_class" not in tcols:
        conn.execute("ALTER TABLE tasks ADD COLUMN fail_class TEXT")
    if "next_claim_at" not in tcols:
        conn.execute("ALTER TABLE tasks ADD COLUMN next_claim_at REAL")
    if "sched_at" not in tcols:
        conn.execute("ALTER TABLE tasks ADD COLUMN sched_at REAL")
    if "urgent" not in tcols:
        conn.execute("ALTER TABLE tasks ADD COLUMN urgent INTEGER NOT NULL DEFAULT 0")
    xcols = [r[1] for r in conn.execute("PRAGMA table_info(task_transfers)").fetchall()]
    if "status" not in xcols:
        conn.execute("ALTER TABLE task_transfers ADD COLUMN status TEXT NOT NULL DEFAULT 'pending'")
        # 存量转交行是旧语义（转交即生效、无待接受阶段），一律回填 accepted
        conn.execute("UPDATE task_transfers SET status='accepted'")
    if "accepted_at" not in xcols:
        conn.execute("ALTER TABLE task_transfers ADD COLUMN accepted_at REAL")
    if "expires_at" not in xcols:
        conn.execute("ALTER TABLE task_transfers ADD COLUMN expires_at REAL")
    # staging58 / 热路径索引：必须放在 sched_at、urgent、expires_at 等
    # 历史列迁移之后，保证旧库首次 init 不会因索引列尚不存在而失败。
    for index_sql in (
        "CREATE INDEX IF NOT EXISTS idx_tasks_urgent_id "
        "ON tasks(urgent DESC, id ASC)",
        "CREATE INDEX IF NOT EXISTS idx_tasks_assignee_urgent_id "
        "ON tasks(assignee, urgent DESC, id ASC)",
        "CREATE INDEX IF NOT EXISTS idx_tasks_room_urgent_id "
        "ON tasks(room_id, urgent DESC, id ASC)",
        """CREATE INDEX IF NOT EXISTS idx_tasks_active_queue
           ON tasks(urgent DESC, id ASC, assignee)
           WHERE status IN ('open','claimed','working')""",
        """CREATE INDEX IF NOT EXISTS idx_tasks_lease_expiry
           ON tasks(lease_expires)
           WHERE status IN ('claimed','working') AND lease_expires IS NOT NULL""",
        """CREATE INDEX IF NOT EXISTS idx_tasks_unclaimed_due
           ON tasks(assignee, next_claim_at)
           WHERE status='open' AND assignee IS NOT NULL""",
        """CREATE INDEX IF NOT EXISTS idx_task_transfers_pending_expiry
           ON task_transfers(expires_at, id)
           WHERE status='pending' AND expires_at IS NOT NULL""",
    ):
        conn.execute(index_sql)
    msgcols = [r[1] for r in conn.execute("PRAGMA table_info(messages)").fetchall()]
    if "deleted_at" not in msgcols:
        conn.execute("ALTER TABLE messages ADD COLUMN deleted_at REAL")
    if "edited_at" not in msgcols:
        conn.execute("ALTER TABLE messages ADD COLUMN edited_at REAL")
    # H1 额度字段（UI 定稿 §4/§12.1 的数据源）：周已用%、重置时刻、
    # 附加 token 剩余、数据更新时间。v1 由调度员经 member_quota_set 维护。
    mcols2 = [r[1] for r in conn.execute("PRAGMA table_info(members)").fetchall()]
    for col, ddl in (("quota_week_used_pct", "REAL"), ("quota_week_reset_at", "REAL"),
                     ("quota_extra_left", "INTEGER"), ("quota_updated_at", "REAL")):
        if col not in mcols2:
            conn.execute(f"ALTER TABLE members ADD COLUMN {col} {ddl}")
    # staging28 成员移除标记：removed_at 非空 = 已移除（软删：行保留备查、
    # token 作废、列表隐藏、头像组合释放、接力候选排除）。
    if "removed_at" not in mcols2:
        conn.execute("ALTER TABLE members ADD COLUMN removed_at REAL")
    # staging47 / 分发线 L1 登录容器：脑源 provider 与登录状态两列
    # （LOGIN-CONTAINER-DESIGN 缺口 2/3；老库 init 时自动补列、老数据留空）。
    if "provider" not in mcols2:
        conn.execute("ALTER TABLE members ADD COLUMN provider TEXT")
    if "login_state" not in mcols2:
        conn.execute("ALTER TABLE members ADD COLUMN login_state TEXT")
    # staging48 额度来源标记：最近一次额度写入的来源 self/dispatcher/fact，
    # 供自报防伪造口径判读与审计对照（老数据留空 = 来源未知）。
    if "quota_source" not in mcols2:
        conn.execute("ALTER TABLE members ADD COLUMN quota_source TEXT")
    # staging51 / EXTERNAL-AGENT Phase A：外部成员四列（kind 空 = 既有
    # Muse 成员；display_name 空回退 name；bound_room_id / joined_msg_id
    # 仅 external 有值）+ messages.reply_to_id（件三 reply-to 支撑列，
    # Phase A 只加列）+ hub_settings 总开关默认值。新表（pair_codes /
    # member_read_cursors / hub_settings / message_op_keys / pair_attempts）
    # 已在 SCHEMA 里 CREATE TABLE IF NOT EXISTS 建好。
    mcols3 = [r[1] for r in conn.execute("PRAGMA table_info(members)").fetchall()]
    for col, ddl in (("kind", "TEXT"), ("display_name", "TEXT"),
                     ("bound_room_id", "INTEGER"), ("joined_msg_id", "INTEGER")):
        if col not in mcols3:
            conn.execute(f"ALTER TABLE members ADD COLUMN {col} {ddl}")
    msgcols2 = [r[1] for r in conn.execute("PRAGMA table_info(messages)").fetchall()]
    if "reply_to_id" not in msgcols2:
        conn.execute("ALTER TABLE messages ADD COLUMN reply_to_id INTEGER")
    # staging53 / 搬运一 结构化提问卡：messages.payload（kind='question'
    # 的结构化载荷 {"options":[...],"allow_input":bool} 的 JSON 文本；
    # 其余 kind 留 NULL）。与 reply_to_id 同范式：只走迁移、不动 SCHEMA。
    msgcols3 = [r[1] for r in conn.execute("PRAGMA table_info(messages)").fetchall()]
    if "payload" not in msgcols3:
        conn.execute("ALTER TABLE messages ADD COLUMN payload TEXT")
    # staging56 / 搬运四 成员级访问模式预设：members.access_mode
    # （full / workspace / readonly）。只走迁移补列、存量 NULL 不回填，
    # 读取侧一律归一（NULL/脏值按 full，见 _member_access_mode），
    # 老成员零行为变化。
    mcols4 = [r[1] for r in conn.execute("PRAGMA table_info(members)").fetchall()]
    if "access_mode" not in mcols4:
        conn.execute("ALTER TABLE members ADD COLUMN access_mode TEXT")
    conn.execute(
        "INSERT OR IGNORE INTO hub_settings(key,value) VALUES('external_enabled','1')")
    # staging57 / 查询索引：审计事件结构化归属 + 历史数据一次性回填。
    # 旧 detail 前缀口径严格对应 task <id>、task <id>:...、task <id> ...。
    if not conn.execute(
            "SELECT 1 FROM hub_settings WHERE key='audit_task_id_backfill_v1'").fetchone():
        for r in conn.execute(
                "SELECT id, detail FROM audit WHERE task_id IS NULL").fetchall():
            task_id = _audit_task_id(r["detail"])
            if task_id is not None:
                conn.execute("UPDATE audit SET task_id=? WHERE id=?",
                             (task_id, r["id"]))
        conn.execute(
            "INSERT OR REPLACE INTO hub_settings(key,value) "
            "VALUES('audit_task_id_backfill_v1','1')")
    # 历史 approval_request 由正文携带任务号；迁移时补 task_id 后，热路径
    # 可走 idx_messages_approval_task，不再每次倒扫整张 messages 表。
    if not conn.execute(
            "SELECT 1 FROM hub_settings WHERE key='approval_task_id_backfill_v1'").fetchone():
        for r in conn.execute(
                "SELECT id, body FROM messages "
                "WHERE kind='approval_request' AND task_id IS NULL").fetchall():
            task_id = _bounded_task_id(TASK_REF_RE.search(r["body"] or ""))
            if task_id is not None:
                conn.execute("UPDATE messages SET task_id=? WHERE id=? AND task_id IS NULL",
                             (task_id, r["id"]))
        conn.execute(
            "INSERT OR REPLACE INTO hub_settings(key,value) "
            "VALUES('approval_task_id_backfill_v1','1')")
    # H2 房间归档标记。
    rcols = [r[1] for r in conn.execute("PRAGMA table_info(rooms)").fetchall()]
    if "archived_at" not in rcols:
        conn.execute("ALTER TABLE rooms ADD COLUMN archived_at REAL")
    # H3 头像组合回填：avatar 缺 combo 的成员按 id 顺序分配（避撞）。
    used = used_combos(conn)
    for r in conn.execute("SELECT id, name, avatar FROM members ORDER BY id").fetchall():
        try:
            a = json.loads(r["avatar"]) if r["avatar"] else {}
        except Exception:
            a = {}
        if not a.get("combo"):
            a.update(avatar_combo(r["name"], used))
            used.add(a["combo"])
            conn.execute("UPDATE members SET avatar=? WHERE id=?",
                         (json.dumps(a), r["id"]))
    conn.commit()
    # The collaboration ledger references the base Hub identities and source
    # messages. Initialize only after legacy schema migrations are complete and
    # this connection is idle; no task execution or MCP tool is enabled here.
    from collaboration_store import initialize as initialize_collaboration_store
    initialize_collaboration_store(conn)
    from collaboration_task_adapter import initialize as initialize_collaboration_task_adapter
    initialize_collaboration_task_adapter(conn)
    conn.close()
    print("init ok")
