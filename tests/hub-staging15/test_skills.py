#!/usr/bin/env python3
"""Pack hub Skill 模组 S1 专测（只打 staging13：8813 + 全新 DB）。
覆盖：新版工具目录含六个协作控制工具、房间分工和六个 skill 工具 / publish v1→v2 版本递增且全量留版 /
成员读未指派被拒 / assign 后可读、目录只见自己的 / 成员间隔离 /
调度员全读 / rollback 生成新版本且正文等于目标版、回滚不存在版本被拒 /
超限 publish（正文 20001 字、简介 201 字）整笔拒绝不落版 /
assign 不存在的成员与 skill 被拒 / unassign 后读不到、再指派恢复 /
非调度员 publish 被拒 / 原 37 工具关键回归抽测
（发帖读帖、建房列表、任务全链带信封、转交+领令牌、记忆写读）。"""
import asyncio
import json
import sqlite3
import room_team

from fastmcp import Client
from fastmcp.client.transports import StreamableHttpTransport

URL = "http://127.0.0.1:8813/mcp"
BASE = "/home/hatch/workspace/pack/hub-staging15"

passed = 0
failed = 0


def check(name, cond, extra=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"  PASS {name}")
    else:
        failed += 1
        print(f"  FAIL {name} {extra}")


def client(token):
    return Client(StreamableHttpTransport(URL, headers={"Authorization": f"Bearer {token}"}))


def val(res):
    if getattr(res, "structured_content", None):
        return res.structured_content
    return json.loads(res.content[0].text)


async def call(token, tool, **kw):
    async with client(token) as c:
        return val(await c.call_tool(tool, kw))


async def call_err(token, tool, **kw):
    try:
        r = await call(token, tool, **kw)
        return f"NO-ERROR: {r}"
    except Exception as e:
        return str(e)


async def tools_of(token):
    async with client(token) as c:
        return await c.list_tools()


def sql(q, args=()):
    conn = sqlite3.connect(f"{BASE}/pack.db")
    conn.row_factory = sqlite3.Row
    rows = conn.execute(q, args).fetchall()
    conn.close()
    return rows


def check_review_links_fail_closed():
    # A separate in-memory corruption fixture: the number of frozen inputs
    # is right, but one belongs to a different task in the same room.
    db = sqlite3.connect(":memory:")
    db.row_factory = sqlite3.Row
    try:
        db.executescript("""
            CREATE TABLE tasks(id INTEGER PRIMARY KEY, room_id INTEGER, status TEXT, attempts INTEGER, assignee INTEGER);
            CREATE TABLE members(id INTEGER PRIMARY KEY, name TEXT, removed_at REAL);
            CREATE TABLE rooms(id INTEGER PRIMARY KEY);
            CREATE TABLE runs(task_id INTEGER);
            CREATE TABLE task_transfers(task_id INTEGER, to_member TEXT, status TEXT, expires_at REAL);
        """)
        room_team.initialize(db)
        db.executemany("INSERT INTO tasks VALUES(?, 1, 'review', 1, NULL)", [(101,), (102,), (103,), (109,)])
        db.executemany("INSERT INTO room_team_lanes VALUES(?, 1, '[]', 0)", [(101,), (102,), (103,), (109,)])
        db.executemany("INSERT INTO room_team_review_inputs VALUES(103, ?, '{}')", [(101,), (109,)])
        try:
            room_team.batch_progress(db, 1, 103, 1, [101, 102, 103])
        except ValueError as error:
            check("同数量但证据并非本批工作时拒绝", "unverified room team review linkage" in str(error))
        else:
            check("同数量但证据并非本批工作时拒绝", False)
    finally:
        db.close()


async def main():
    disp = open(f"{BASE}/.dispatcher_token").read().strip()

    # ---------- 工具面 ----------
    entries = await tools_of(disp)
    tools = [tool.name for tool in entries]
    check("工具数 94", len(tools) == 94 and len(set(tools)) == 94, f"got {len(tools)}")
    move = next((tool for tool in entries if tool.name == "room_team_move_v1"), None)
    move_schema = move.inputSchema if move else {}
    check("新版停源需要全部原范围字段",
          set(move_schema.get("properties", {})) == set(move_schema.get("required", []))
          == {"room_id", "task_id", "recipient", "confirm", "expected_instance", "expected_actor"})
    entry = next((tool for tool in entries if tool.name == "room_team_progress"), None)
    schema = entry.inputSchema if entry else {}
    fields = schema.get("properties", {})
    check("只读进度必填房间和任务号，选填原批次身份而非正文",
          set(schema.get("required", [])) == {"room_id", "task_id"}
          and set(fields) == {"room_id", "task_id", "expected_actor_id", "expected_hub_id", "expected_operation_id"}
          and all(fields[k].get("type") == "integer" for k in ("room_id", "task_id", "expected_actor_id"))
          and all(fields[k].get("type") == "string" for k in ("expected_hub_id", "expected_operation_id")))
    check("原有八个房间分工工具保留", all(name in tools for name in (
        "room_team_create", "room_team_get", "room_team_launch", "room_team_move",
        "task_team_api_poll", "task_team_context", "task_team_checkpoint", "task_team_child_create",
    )))
    check("含六个协作控制工具", all(t in tools for t in (
        "collaboration_run_create", "collaboration_run_get",
        "collaboration_run_enable", "collaboration_step_claim",
        "collaboration_step_finish", "collaboration_run_cancel")))
    check("含六个 skill 工具", all(t in tools for t in (
        "skill_publish", "skill_list", "skill_read",
        "skill_assign", "skill_unassign", "skill_rollback")))

    # ---------- 成员 ----------
    check_review_links_fail_closed()
    absent = (await call(disp, "member_register", name="absent"))["token"]
    bert = (await call(disp, "member_register", name="bert"))["token"]

    # ---------- scoped recovery read, without a runner or credentials ----------
    progress_room = await call(disp, "room_team_create", name="metadata-contract",
                               member_names=["absent", "bert"], operation_id="aa"*16)
    progress_id = progress_room["room_id"]
    batch = await call(disp, "room_team_launch", room_id=progress_id, title="metadata",
                       brief="bounded QA", lanes=[{"member": "absent", "work": "check"}],
                       operation_id="ab"*16)
    progress_task = batch["task_ids"][0]
    observed = await call(disp, "room_team_progress", room_id=progress_id, task_id=progress_task)
    check("调度员只读本房未认领状态",
          observed.get("room_id") == progress_id and observed.get("task_id") == progress_task
          and observed.get("progress", {}).get("dispatch") == "not_claimed")
    denied = await call_err(absent, "room_team_progress", room_id=progress_id, task_id=progress_task)
    check("同房执行者不能读取群主协作恢复视图", "room owner or dispatcher" in denied)
    status_entry = next((tool for tool in entries if tool.name == "room_team_launch_status"), None)
    status_schema = status_entry.inputSchema if status_entry else {}
    check("原派发核对无正文或付费参数",
          set(status_schema.get("required", [])) == {"room_id", "operation_id"}
          and set(status_schema.get("properties", {})) == {
              "room_id", "operation_id", "expected_hub_id", "expected_actor_id"})
    legacy_write = next((tool for tool in entries if tool.name == "room_team_launch"), None)
    pinned_write = next((tool for tool in entries if tool.name == "room_team_launch_v1"), None)
    scoped = {"expected_hub_id", "expected_actor_id"}
    check("新旧写入工具独立，v1 作用域必填",
          legacy_write is not None and pinned_write is not None
          and not (scoped & set(legacy_write.inputSchema.get("properties", {})))
          and scoped <= set(pinned_write.inputSchema.get("required", [])))
    original = await call(disp, "room_team_launch_status", room_id=progress_id, operation_id="ab"*16)
    check("原编号只读返回已记录工作项",
          original.get("observed") == "recorded" and original.get("task_ids") == [progress_task])
    foreign = await call_err(disp, "room_team_launch_status", room_id=progress_id, operation_id="ab"*16,
                             expected_hub_id="0"*32, expected_actor_id=original["actor_id"])
    check("换了同地址 Hub 时拒绝查原编号", "dispatch context changed" in foreign)

    # ---------- publish 与版本 ----------
    r = await call(disp, "skill_publish", name="web-research",
                   body="规程 v1：先查来源再引用。", description="网页调研规程")
    check("publish 新建 version=1", r["version"] == 1 and r["name"] == "web-research", str(r))
    r = await call(disp, "skill_publish", name="web-research",
                   body="规程 v2：先查来源、交叉核对、再引用。")
    check("publish 更新 version=2", r["version"] == 2, str(r))
    rows = sql("SELECT version FROM skill_versions ORDER BY version")
    check("skill_versions 全量留版 2 行", [x["version"] for x in rows] == [1, 2],
          str([dict(x) for x in rows]))
    lst = (await call(disp, "skill_list"))["skills"]
    check("调度员目录含该 skill 且简介保留",
          len(lst) == 1 and lst[0]["version"] == 2 and lst[0]["description"] == "网页调研规程",
          str(lst))

    e = await call_err(absent, "skill_publish", name="x", body="y")
    check("非调度员 publish 被拒", "forbidden" in e, e)

    # ---------- 指派前不可见不可读 ----------
    check("成员目录未指派为空", (await call(absent, "skill_list"))["skills"] == [])
    e = await call_err(absent, "skill_read", name="web-research")
    check("读未指派被拒", "not assigned" in e, e)

    # ---------- assign 校验 ----------
    e = await call_err(disp, "skill_assign", name="web-research", member_name="ghost")
    check("assign 不存在成员被拒", "no such member" in e, e)
    e = await call_err(disp, "skill_assign", name="no-skill", member_name="absent")
    check("assign 不存在 skill 被拒", "no such skill" in e, e)

    # ---------- assign 后可读 + 隔离 ----------
    r = await call(disp, "skill_assign", name="web-research", member_name="absent")
    check("assign 成功", r["enabled"] is True, str(r))
    lst = (await call(absent, "skill_list"))["skills"]
    check("absent 目录见已指派", [x["name"] for x in lst] == ["web-research"], str(lst))
    rd = await call(absent, "skill_read", name="web-research")
    check("absent 读到 v2 正文",
          rd["version"] == 2 and rd["body"] == "规程 v2：先查来源、交叉核对、再引用。", str(rd))
    check("bert 目录为空（隔离）", (await call(bert, "skill_list"))["skills"] == [])
    e = await call_err(bert, "skill_read", name="web-research")
    check("bert 读他人 skill 被拒（隔离）", "not assigned" in e, e)
    rd = await call(disp, "skill_read", name="web-research")
    check("调度员可读全部", rd["body"].startswith("规程 v2"), str(rd))

    # ---------- rollback ----------
    e = await call_err(disp, "skill_rollback", name="web-research", version=99)
    check("回滚不存在版本被拒", "no such version" in e, e)
    r = await call(disp, "skill_rollback", name="web-research", version=1)
    check("rollback 生成新版本 3", r["version"] == 3 and r["restored_from"] == 1, str(r))
    rd = await call(absent, "skill_read", name="web-research")
    check("回滚后正文等于 v1", rd["version"] == 3 and rd["body"] == "规程 v1：先查来源再引用。",
          str(rd))
    rows = sql("SELECT version FROM skill_versions ORDER BY version")
    check("回滚不删历史（3 行）", [x["version"] for x in rows] == [1, 2, 3],
          str([dict(x) for x in rows]))

    # ---------- unassign / 再指派 ----------
    await call(disp, "skill_unassign", name="web-research", member_name="absent")
    e = await call_err(absent, "skill_read", name="web-research")
    check("unassign 后读不到", "not assigned" in e, e)
    await call(disp, "skill_assign", name="web-research", member_name="absent")
    rd = await call(absent, "skill_read", name="web-research")
    check("再指派后恢复可读", rd["version"] == 3, str(rd))

    # ---------- 超限整笔拒绝 ----------
    before = sql("SELECT COUNT(*) AS c FROM skill_versions")[0]["c"]
    e = await call_err(disp, "skill_publish", name="web-research", body="x" * 20001)
    check("正文 20001 字被拒", "skill_limit_exceeded" in e, e[:200])
    after = sql("SELECT COUNT(*) AS c FROM skill_versions")[0]["c"]
    check("超限不落版", before == after, f"{before} -> {after}")
    e = await call_err(disp, "skill_publish", name="big-new", body="x" * 20001)
    check("超限新建也被拒", "skill_limit_exceeded" in e, e[:200])
    names = [x["name"] for x in (await call(disp, "skill_list"))["skills"]]
    check("超限新建不落库", "big-new" not in names, str(names))
    e = await call_err(disp, "skill_publish", name="d-long", body="ok",
                       description="d" * 201)
    check("简介 201 字被拒", "skill_desc_limit_exceeded" in e, e[:200])
    r = await call(disp, "skill_publish", name="exact-20000", body="y" * 20000,
                   description="刚好两万字")
    check("正文整 20000 字可发布", r["version"] == 1, str(r))

    # ---------- 审计不记正文 ----------
    rows = sql("SELECT action, detail FROM audit WHERE action LIKE 'skill_%'")
    actions = {x["action"] for x in rows}
    check("审计含四类 skill 动作",
          {"skill_publish", "skill_assign", "skill_unassign", "skill_rollback"} <= actions,
          str(actions))
    check("审计不含正文", all("规程" not in (x["detail"] or "") for x in rows))

    # ---------- 原 37 工具关键回归抽测 ----------
    m = await call(absent, "room_post", room="pack-main", body="regression hello")
    msgs = (await call(disp, "room_read_new", room="pack-main", since_id=0))["messages"]
    check("回归：发帖读帖", any(x["id"] == m["message_id"] for x in msgs))
    rc = await call(disp, "room_create", name="reg-room")
    rl = (await call(absent, "room_list"))["rooms"]
    check("回归：建房与房间列表",
          rc["name"] == "reg-room" and any(x["name"] == "reg-room" for x in rl))

    t = await call(disp, "task_create", room="pack-main", title="reg task", body="b",
                   assignee_name="absent")
    cl = await call(absent, "task_claim", task_id=t["task_id"])
    done = await call(absent, "task_complete", task_id=t["task_id"],
                      claim_token=cl["claim_token"], result="",
                      envelope={"verdict": "done", "summary": "reg ok"})
    check("回归：任务全链带信封", done["status"] == "review", str(done))

    t2 = await call(disp, "task_create", room="pack-main", title="reg transfer", body="b",
                    assignee_name="absent")
    cl2 = await call(absent, "task_claim", task_id=t2["task_id"])
    tr = await call(absent, "task_transfer", task_id=t2["task_id"],
                    claim_token=cl2["claim_token"], to_member="bert", reason="reg")
    ac = await call(bert, "task_accept_transfer", task_id=t2["task_id"])
    check("回归：转交+领令牌", bool(tr.get("transfer_id")) and bool(ac.get("claim_token")),
          f"{tr} / {ac}")

    await call(absent, "memory_write", scope="private-core", key="", text="reg core")
    mr = await call(absent, "memory_read", scope="private-core")
    check("回归：记忆写读", mr["text"] == "reg core", str(mr))

    print(f"\n{passed}/{passed + failed} passed")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))
