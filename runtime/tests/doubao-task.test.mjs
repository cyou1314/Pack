import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { prepareFixture, resultText, runOne } from "../doubao-task.mjs";

const ok = { type: "result", subtype: "success", is_error: false, tool_calls: [],
  tool_calls_truncated: false, result: { type: "text", content: "正文" } };
const decode = (patch, exit = 0) =>
  resultText(Buffer.from(JSON.stringify({ ...ok, ...patch })), exit, ["sensitive-placeholder"]);

test("only the final text is eligible, never trace, auth, tool or partial output", () => {
  assert.equal(decode({ session_id: "private", log_id: "private" }), "正文");
  for (const patch of [
    { subtype: "error_during_execution" }, { is_error: true }, { type: "stream_event" },
    { tool_calls: undefined }, { tool_calls: [{ name: "test" }] },
    { permission_denials: [{}] }, { tool_calls_truncated: true },
    { errors: ["ignored?"] }, { result: { type: "other", content: "正文" } },
  ]) assert.throws(() => decode(patch));
  assert.throws(() => decode({}, 1), { code: "unknown" });
  for (const content of [" ", "pk-mem-test", "sensitive-placeholder",
    "Bearer demo", "Cookie: value", "a\u001b[2J", "b\u202e", "中".repeat(12000)])
    assert.throws(() => decode({ result: { type: "text", content } }), { code: "unsafe" });
  for (const [code, expected] of [["login_required", "login"],
      ["interaction_required", "permission"], ["capacity_exceeded", "unknown"]]) {
    assert.throws(() => decode({ is_error: true, subtype: "error_during_execution",
      error: { code } }, 1), { code: expected });
  }
  for (const raw of [Buffer.from("broken"), Buffer.from([0xc0]), Buffer.from("{}\n{}")]) {
    assert.throws(() => resultText(raw, 0), { code: "unknown" });
  }
});

test("real or unrecognized launch modes fail before profile, Hub or CLI access", () => {
  const entry = fileURLToPath(new URL("../pack-agent.mjs", import.meta.url));
  const cmd = spawnSync(process.execPath, [entry, "doubao", "1", "--cli", "/untrusted/doubao"],
    { encoding: "utf8", env: { HOME: "/no-profile" } });
  assert.equal(cmd.status, 2);
  assert.match(cmd.stderr, /真实豆包 CLI 未开放/);
  assert.equal(cmd.stdout, "");
});

test("synthetic subprocess enforces stdin-only, empty workspace, no inherited keys, timeout and cap", async t => {
  const dir = fs.realpathSync(fs.mkdtempSync("/tmp/pack-doubao-node-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const signal = new AbortController().signal;
  const run = await prepareFixture(dir, signal);
  assert.equal(await run("$(printf text)", [], signal), "春天来了。");
  await assert.rejects(run("wait-test $(printf text)", [], signal, 90), { code: "unknown" });
  await assert.rejects(run("overflow-test $(printf text)", [], signal), { code: "unknown" });
  fs.writeFileSync(dir + "/unexpected", "file");
  await assert.rejects(run("$(printf text)", [], signal), { code: "unavailable" });
});

function scenario() {
  const cfg = { member: "doubao-cli-demo", room: "doubao-test-0123456789abcdef",
    hub: "http://127.0.0.1:8888", token: "test-credential" };
  const task = { id: 41, assignee: cfg.member, room: cfg.room, status: "open",
    title: "摘要", body: "$(printf text)", attempts: 0 };
  const calls = [];
  const mcp = { async call(name, args) {
    calls.push(name);
    const task_id = task.id;
    switch (name) {
      case "heartbeat": return { ok: true, member: cfg.member };
      case "member_list": return { members: [{ name: cfg.member, kind: "external",
        provider: "generic", role: "member" }] };
      case "task_list": return { tasks: [{ ...task }] };
      case "egress_check": return { task_id, host: "www.doubao.com", decision: "allow" };
      case "task_claim":
        task.status = "claimed"; task.attempts++;
        return { task_id, status: task.status, claim_token: "transient-claim-token" };
      case "run_start": return { task_id, status: "running", fence: 1 };
      case "task_update":
        task.status = "working"; task.lease_expires = Date.now() / 1000 + 1800;
        return { task_id, status: task.status, lease_expires: task.lease_expires };
      case "task_complete":
        assert.equal(args.result, "[模拟豆包，无真实调用] 春天来了。");
        throw new Error("uncertain delivery");
      default: throw new Error("unexpected call");
    }
  } };
  return { task, calls, run: approve => runOne({ cfg, task_id: task.id,
    mcp, signal: new AbortController().signal, approve }) };
}

test("declined, stale, already-attempted, delegated and sensitive input never claimed", async () => {
  const dry = scenario();
  assert.equal(await dry.run(() => false), "open");
  assert.ok(!dry.calls.includes("task_claim"));
  const changed = scenario();
  await assert.rejects(changed.run(() => { changed.task.body = "edited"; return true; }), { code: "lost" });
  assert.ok(!changed.calls.includes("task_claim"));
  for (const patch of [{ attempts: 1 }, { team_work: true }, { room: "other" },
    { body: "test-credential" }, { body: "Cookie: abc" }]) {
    const x = scenario();
    Object.assign(x.task, patch);
    await assert.rejects(x.run(() => true));
    assert.ok(!x.calls.includes("task_claim"));
  }
});

test("ambiguous Hub receipt is never reposted, blocked, or sent to another member", async () => {
  const x = scenario(), approved = [];
  await assert.rejects(x.run(verb => { approved.push(verb); return true; }), { code: "publication" });
  assert.deepEqual(approved, ["SEND", "POST"]);
  assert.equal(x.calls.filter(k => k === "task_complete").length, 1);
  assert.equal(x.calls.at(-1), "task_complete");
  assert.ok(!x.calls.includes("task_block"));
});
