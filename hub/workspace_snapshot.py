"""Portable Pack content for the private Mac trial. No SQL or paths from Drive."""
import base64
import errno
import hashlib
import json
import os
import re
import secrets
import shutil
import sqlite3
import stat
import tempfile
import traceback
import uuid
from contextlib import closing
from pathlib import Path

LIMIT = 64 * 1024 * 1024
REQUEST = ".pack-restore-request"
RECEIPT = ".pack-restore-receipt"
RESTORE_STAGE_PREFIX = ".Pack-Trial.restore-"
WELCOME = "首次协作试用：请用两条简短的要点说明今天的工作计划。"

# Order is also the insert order. Keep new tables/columns local by default.
COLUMNS = {
    "rooms": "id name created_at archived_at",
    "members": "id name role profile created_at avatar provider kind display_name bound_room_id joined_msg_id removed_at",
    "tasks": "id room_id title body created_by assignee status attempts result envelope review_note fail_class urgent created_at updated_at",
    "messages": "id room_id author_id kind body task_id created_at deleted_at edited_at reply_to_id payload",
    "room_summaries": "room_id data updated_at updated_by",
    "task_templates": "id name title_tpl body_tpl assignee updated_at updated_by",
    "member_memory_versions": "id member scope key text author origin source_refs size created_at",
    "member_memory": "member scope key text version_id updated_at",
    "skills": "id name description current_version updated_at",
    "skill_versions": "id skill_id version body created_by created_at",
    "member_skills": "member_id skill_id enabled",
    "attachments": "id sha256 mime size original_name uploader_id room_id message_id created_at",
    "room_teams": "room_id parent_task_id return_message_id",
    "room_team_members": "room_id member_id",
    "room_team_lanes": "task_id primary_id backup_ids may_delegate",
    "room_team_origin": "task_id memory",
    "room_team_review_inputs": "reviewer_task_id source_task_id snapshot",
    "room_task_checkpoints": "task_id revision saved_by body saved_at",
    "collaboration_runs": "id room_id source_message_id source_message_edited_at owner_id mode plan_json max_calls calls_used deadline status created_at updated_at",
    "collaboration_steps": "run_id step_key member_id role status started_at ended_at",
    "collaboration_dependencies": "run_id step_key prerequisite",
    "collaboration_task_links": "run_id step_key task_id created_at",
    "collaboration_workflow_references": "run_id workflow_ref",
    "collaboration_room_extensions": "room_id family_id active_ref previous_ref",
    "collaboration_extension_inputs": "room_id operation_id owner_id workflow_ref message_id body_sha256",
    "collaboration_run_publications": "run_id message_id body_sha256",
    "collaboration_delivery_returns": "run_id returned_at",
    "collaboration_revisions": "run_id previous_run_id",
}
FIXED = {"agent-registry.json", "agent-execution-journal.json", "agent-cost-ledger.json"}
FOLDERS = {"LongTasks", "ExecutionResults"}
OBJECT = re.compile(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\.json")


def check(ok):
    if not ok:
        code = traceback.extract_stack(limit=2)[0].lineno
        raise ValueError(f"invalid or unsupported Pack workspace (W{code})")


def encoded(value):
    return json.dumps(value, allow_nan=False, ensure_ascii=False, separators=(",", ":"))


def private_dir(path):
    info = path.lstat()
    check(stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & 0o077)
    return path


def read(path, limit=LIMIT):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as f:
        info = os.fstat(f.fileno())
        check(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid()
              and info.st_nlink == 1 and info.st_size <= limit)
        data = f.read(limit + 1)
        check(len(data) == info.st_size)
        return data


def agent_content(name, data):
    folder, _, filename = name.partition("/")
    check(name in FIXED or (folder in FOLDERS and OBJECT.fullmatch(filename)))
    doc = json.loads(data)
    check(type(doc) is dict)
    if name == "agent-registry.json":
        check(set(doc) == {"schemaVersion", "profiles"} and doc["schemaVersion"] == 1)
        ids = set()
        for profile in doc["profiles"]:
            check(set(profile) <= set("id providerID displayName mode modelID accountLabel credentialReference contextBoundary memoryBoundary enabledCapabilities budgetPolicy".split()))
            ident = str(uuid.UUID(profile["id"]))
            check(ident not in ids)
            ids.add(ident)
            mode = {"officialAPI": "apiKey", "nativeAccount": "nativeSession"}[profile["mode"]]
            check(profile["credentialReference"] == {"kind": mode, "vaultKey": ident})
    if folder == "LongTasks":
        check(doc["schemaVersion"] == 1 and filename == str(uuid.UUID(doc["id"])) + ".json")
        if doc["state"] != "finished":
            # Applied on both export and import (including old snapshots). Never
            # trust a portable flag, or mutate the originating machine's queue.
            # A newer dispatch might exist beyond this version's local journal.
            doc["requiresDispatchAuthority"] = True
            doc["state"] = "paused"
            doc.pop("retry", None)
        return encoded(doc).encode()
    # Preserve result byte identity. The execution journal checks their SHA-256.
    return data


def agent_files(root):
    if not os.path.lexists(root):
        return
    private_dir(root)
    for name in sorted(FIXED):
        if os.path.lexists(root / name):
            yield name, root / name
    for folder in sorted(FOLDERS):
        if os.path.lexists(root / folder):
            for file in sorted(private_dir(root / folder).iterdir()):
                if file.suffix == ".json":
                    yield folder + "/" + file.name, file


def attachment_path(hub, row):
    return Path(hub._attach_path(row["sha256"], row["mime"]))


def verified(data, row):
    check(len(data) == row["size"] and hashlib.sha256(data).hexdigest() == row["sha256"])
    return data


def generation(root):
    def identity(file):
        st = file.stat(follow_symlinks=False)
        return st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns
    return {name: identity(file) for name, file in agent_files(root)}


def snapshot(path, hub):
    remaining = LIMIT
    tables, blobs, agents = {}, {}, {}
    before = generation(path / "Agents")
    with closing(hub.db()) as db:
        db.execute("BEGIN")
        for table, columns in COLUMNS.items():
            rows = tables[table] = []
            query = f"SELECT {','.join(columns.split())} FROM {table}"
            if table == "attachments":
                query += " WHERE message_id IN (SELECT id FROM messages WHERE deleted_at IS NULL)"
            for record in db.execute(query):
                row = dict(record)
                if table == "messages" and row["deleted_at"] is not None:
                    row.update(body="", payload=None)
                remaining -= len(encoded(row).encode())
                check(remaining >= 0)
                rows.append(row)
        for row in tables["attachments"]:
            key = row["sha256"]
            if key not in blobs:
                file = attachment_path(hub, row)
                check(file.resolve() == path.resolve() / file.relative_to(path))
                data = verified(read(file, remaining), row)
                blobs[key] = base64.b64encode(data).decode()
                remaining -= len(blobs[key])
                check(remaining >= 0)
        for name, file in agent_files(path / "Agents"):
            agents[name] = base64.b64encode(agent_content(name, read(file, remaining))).decode()
            remaining -= len(agents[name])
            check(remaining >= 0)
        after = generation(path / "Agents")
        check(after == before)
    # Canonical JSON object order for incremental backups. Keep arrays and opaque files intact.
    result = json.dumps(dict(schema=1, tables=tables, attachments=blobs, agents=agents),
                        allow_nan=False, ensure_ascii=False, separators=(",", ":"), sort_keys=True)
    check(len(result.encode()) <= LIMIT)
    return result


def register(server, hub, path, write_new):
    # A crash or cancellation after a late MCP reply must not leave export copies forever.
    for prior in path.glob(".pack-export-*"):
        if re.fullmatch(r"\.pack-export-[0-9a-f]{32}", prior.name) and prior.is_file():
            prior.unlink(missing_ok=True)

    @server.tool
    def workspace_export(ticket: str) -> dict:
        """Prepare a private one-use snapshot for the local trial App."""
        hub.require(hub.authenticate(), "dispatcher")
        check(re.fullmatch("[0-9a-f]{32}", ticket))
        with hub._lock:
            output = path / (".pack-export-" + ticket)
            data = snapshot(path, hub)
            write_new(output, data)
        return {"ticket": ticket, "bytes": len(data.encode())}


    @server.tool
    def workspace_reconnect(member_id: int, name: str, digest: str) -> dict:
        """Bind only a restored API profile to a fresh device credential."""
        hub.require(hub.authenticate(), "dispatcher")
        check((path / RECEIPT).is_file() and re.fullmatch("[0-9a-f]{64}", digest))
        check(re.fullmatch(r"pack-agent-(openai|gemini-api)-[0-9a-f]{32}-[0-9a-f]{8}", name))
        with hub._lock, closing(hub.db()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute("SELECT token_hash FROM members WHERE id=? AND name=? AND role='member' "
                             "AND removed_at IS NULL AND COALESCE(kind,'internal') != 'external'",
                             (member_id, name)).fetchone()
            if not row or not row[0].startswith("restore:"):
                return {"bound": bool(row and secrets.compare_digest(row[0], digest))}
            db.execute("UPDATE members SET token_hash=?,access_mode='workspace' WHERE id=?", (digest, member_id))
            hub.audit(db, "dispatcher", "workspace_reconnect", name)
            return {"bound": True}


def mark_profiles(db, agents):
    if "agent-registry.json" not in agents:
        return
    data = base64.b64decode(agents["agent-registry.json"], validate=True)
    profiles = json.loads(agent_content("agent-registry.json", data))["profiles"]
    for profile in profiles:
        provider = profile["providerID"]
        if profile["mode"] != "officialAPI" or provider not in ("openai", "gemini-api"):
            continue
        prefix = f"pack-agent-{provider}-{uuid.UUID(profile['id']).hex}-"
        matches = db.execute("SELECT id FROM members WHERE name GLOB ? AND profile=? "
                             "AND removed_at IS NULL AND COALESCE(kind,'internal') != 'external'",
                             (prefix + "[a-f0-9]" * 8, "Pack API Agent · " + provider)).fetchall()
        if len(matches) == 1:
            # This is not a valid token hash. Only the local dispatcher can complete the binding.
            db.execute("UPDATE members SET token_hash=? WHERE id=?",
                       ("restore:" + secrets.token_hex(16), matches[0][0]))


def empty_workspace(db, path):
    if os.path.lexists(path / RECEIPT):
        return False
    root = path / "Agents"
    if os.path.lexists(root):
        for file in private_dir(root).iterdir():
            if file.name == ".agent-workspace.lock":
                continue
            if file.name in (FOLDERS | {"ApprovedRequests"}) and not any(private_dir(file).iterdir()):
                continue
            if file.name in FIXED:
                doc = json.loads(read(file))
                key = {"agent-registry.json": "profiles", "agent-execution-journal.json": "records",
                       "agent-cost-ledger.json": "reservations"}[file.name]
                if doc.get(key) == [] and not doc.get("resultDigests"):
                    continue
            return False
    if (path / "attachments").exists() and any((path / "attachments").iterdir()):
        return False
    for table in COLUMNS.keys() - {"rooms", "members", "messages"}:
        if db.execute(f"SELECT 1 FROM {table} LIMIT 1").fetchone():
            return False
    # The two built-in identities can have user content even with no new
    # rooms or posts. import_tables would overwrite these customizations.
    if db.execute("SELECT 1 FROM members WHERE COALESCE(display_name,'') <> '' "
                  "OR COALESCE(profile,'') <> '' LIMIT 1").fetchone():
        return False
    if db.execute("SELECT 1 FROM audit WHERE action IN ('member_avatar_set','member_rename') LIMIT 1").fetchone():
        return False
    return (db.execute("SELECT id,name,archived_at FROM rooms").fetchall() == [(1, "pack-main", None)]
            and db.execute("SELECT id,name FROM members ORDER BY id").fetchall() == [(1, "dispatcher"), (2, "owner")]
            and db.execute("SELECT id,room_id,author_id,kind,body,edited_at,deleted_at FROM messages").fetchall()
            == [(1, 1, 2, "chat", WELCOME, None, None)])


def import_tables(db, tables):
    check(tables.keys() == COLUMNS.keys())
    check([(r["id"], r["name"]) for r in sorted(tables["members"], key=lambda r: r["id"])[:2]]
          == [(1, "dispatcher"), (2, "owner")])
    check(any(r["id"] == 1 and r["name"] == "pack-main" for r in tables["rooms"]))
    db.execute("DELETE FROM messages")
    db.execute("DELETE FROM member_read_cursors")
    links = {r["task_id"] for r in tables["collaboration_task_links"]}
    terminal_runs, terminal_steps = [], []
    for table, spec in COLUMNS.items():
        columns = spec.split()
        check(type(tables[table]) is list)
        for original in tables[table]:
            check(original.keys() == set(columns))
            row = original.copy()
            if "id" in row and table != "collaboration_runs":
                check(type(row["id"]) is int and row["id"] > 0)
            if table == "members":
                if row["id"] in (1, 2):
                    db.execute("UPDATE members SET profile=?,avatar=?,display_name=? WHERE id=?",
                               (row["profile"], row["avatar"], row["display_name"], row["id"]))
                    continue
                check(row["role"] == "member")
                row.update(token_hash=secrets.token_hex(32), access_mode="readonly",
                           login_state="pending" if row["provider"] else None)
            if table == "rooms" and row["id"] == 1:
                db.execute("UPDATE rooms SET created_at=? WHERE id=1", (row["created_at"],))
                continue
            if table == "messages" and row["kind"] == "approval_request":
                row["kind"] = "chat"
            if table == "tasks":
                if row["id"] in links:
                    row.update(status="blocked", fail_class="collaboration_hold")
                elif row["status"] not in {"done", "cancelled", "review"}:
                    row.update(status="blocked", fail_class="workspace_restored")
            # Replay immutable link checks inside the unpublished transaction.
            # No executor identity, mutation permission, lease or fence is portable.
            if table == "collaboration_runs":
                terminal_runs.append(("expired" if row["status"] == "active" else row["status"], row["id"]))
                row["status"] = "active"
            if table == "collaboration_steps":
                value = "cancelled" if row["status"] in {"pending", "running"} else row["status"]
                terminal_steps.append((value, row["run_id"], row["step_key"]))
                row["status"] = "pending"
            keys = columns + (["token_hash", "access_mode", "login_state"] if table == "members" else [])
            db.execute(f"INSERT INTO {table}({','.join(keys)}) VALUES({','.join('?' for _ in keys)})",
                       tuple(row[key] for key in keys))
    db.executemany("UPDATE collaboration_steps SET status=? WHERE run_id=? AND step_key=?", terminal_steps)
    db.executemany("UPDATE collaboration_runs SET status=? WHERE id=?", terminal_runs)
    import collaboration_task_adapter
    for run in tables["collaboration_runs"]:
        collaboration_task_adapter.sync_terminal_tasks(db, run["id"], now=run["updated_at"])
    for table, column, parent in (("messages", "room_id", "rooms"), ("messages", "author_id", "members"),
                                  ("tasks", "room_id", "rooms"), ("tasks", "created_by", "members"),
                                  ("member_skills", "member_id", "members"), ("member_skills", "skill_id", "skills"),
                                  ("skill_versions", "skill_id", "skills"), ("attachments", "message_id", "messages")):
        check(not db.execute(f"SELECT 1 FROM {table} WHERE {column} NOT IN (SELECT id FROM {parent})").fetchone())


def retryable_restore_storage_error(error):
    # SQLite extended codes retain their primary code in the low byte.
    if isinstance(error, sqlite3.OperationalError):
        code = getattr(error, "sqlite_errorcode", None)
        return type(code) is int and (code & 0xff) in {
            sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED, sqlite3.SQLITE_FULL,
        }
    return isinstance(error, OSError) and error.errno in {errno.EAGAIN, errno.EBUSY, errno.ENOSPC}


def restore(path, revision, trial):
    request = path / REQUEST
    if not os.path.lexists(request):
        return
    if path.name.startswith(RESTORE_STAGE_PREFIX):
        # A retained original is readable, but its old request is not actionable.
        print("PACK_RESTORE=ARCHIVED_REQUEST_IGNORED", flush=True)
        return
    stage = None
    exchange_attempted = False
    try:
        raw = read(trial["private_file"](request), LIMIT)
        check(len(raw) <= LIMIT)
        header, data = raw.split(b"\n", 1)
        prefs = json.loads(header)
        journal = prefs.pop("journal", False)
        check(type(journal) is bool)
        check(prefs.keys() <= {"drafts", "seen", "repository", "room", "id"} and
              re.fullmatch("[0-9a-f]{32}", prefs["id"]))
        doc = json.loads(data)
        check(doc.keys() == {"schema", "tables", "attachments", "agents"} and doc["schema"] == 1)
        stage = Path(tempfile.mkdtemp(prefix=RESTORE_STAGE_PREFIX, dir=path.parent))
        with closing(sqlite3.connect(path / "pack.db")) as source, closing(sqlite3.connect(stage / "pack.db")) as db:
            if not empty_workspace(source, path):
                raise FileExistsError()
            source.backup(db)
            db.row_factory = sqlite3.Row
            db.execute("PRAGMA foreign_keys=ON")
            with db:
                import_tables(db, doc["tables"])
                mark_profiles(db, doc["agents"])
        for name in ("config.json", ".dispatcher_token", ".pack-trial-id", ".pack-trial-layout", ".pack-trial-revision"):
            trial["write_new"](stage / name, trial["private_file"](path / name).read_text())
        # Carry the destination kit's local upgrade ownership across the
        # directory swap. It is not part of export or the portable schema.
        name = trial["UPGRADE_TRANSACTION"]
        local_transaction = path / name
        try:
            local_transaction.lstat()
        except FileNotFoundError:
            pass  # Existing non-upgraded workspaces have no local marker.
        else:
            marker = read(trial["private_file"](local_transaction), 33)
            check(re.fullmatch(rb"[0-9a-f]{32}\n", marker) is not None)
            trial["write_new"](stage / name, marker.decode("ascii"))
        for name, value in doc["agents"].items():
            data = agent_content(name, base64.b64decode(value, validate=True))
            dest = stage / "Agents" / name
            dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            with dest.open("xb") as out:
                out.write(data)
        hub = trial["initialize_hub"](stage)
        for row in doc["tables"]["attachments"]:
            dest = attachment_path(hub, row)
            data = verified(base64.b64decode(doc["attachments"][row["sha256"]], validate=True), row)
            dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            hub._write_attachment_atomic(str(dest), data)
        trial["verify_staged_database"](stage)
        trial["validate_workspace"](stage, revision)
        if journal:
            # Never compare a live, sanitized import to a portable pre-import DB:
            # pending jobs and approvals have intentionally been rewritten.
            prefs["journalBody"] = hashlib.sha256(snapshot(stage, hub).encode()).hexdigest()
        trial["write_new"](stage / RECEIPT, encoded(prefs))
        exchange_attempted = True
        trial["exchange_workspaces"](stage, path)
    except Exception as error:
        if not exchange_attempted and retryable_restore_storage_error(error):
            if stage:
                shutil.rmtree(stage, ignore_errors=True)
            # Stop this launch before the Hub is ready. Reopen is explicit.
            raise RuntimeError(
                "恢复暂未应用，原请求已保留。请检查磁盘空间或关闭占用工作区的程序，"
                "再重新双击 Start-Pack-Trial.command 重试。"
            ) from None
        # No imported values or credentials in diagnostics.
        print("Workspace check:", type(error).__name__,
              [frame.lineno for frame in traceback.extract_tb(error.__traceback__)], flush=True)
        if stage:
            shutil.rmtree(stage, ignore_errors=True)
        request.unlink(missing_ok=True)
        notice = path / ".pack-restore-error"
        notice.unlink(missing_ok=True)
        trial["write_new"](notice, "occupied" if isinstance(error, FileExistsError) else "invalid")
    else:
        # The live workspace and receipt are already committed; only the old
        # private transport copy remains. Never replay or roll back for cleanup.
        try:
            (stage / REQUEST).unlink(missing_ok=True)
        except OSError:
            print("PACK_RESTORE=COMMITTED_CLEANUP_DEFERRED", flush=True)
