// Optional operator-driven Pack external member. Never a generic command runner.
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import { randomBytes } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { createInterface } from "node:readline/promises";

// No external executable selection or real dispatch until pre-send isolation is verifiable.
const FIXTURE = fileURLToPath(new URL("./tests/fixtures/doubao.cjs", import.meta.url));
const CLI_TIMEOUT = 120_000;
const REVIEW_TIMEOUT = 180_000;
const LIMIT = 32 * 1024;
const USER_SAFE = {
  login: "模拟登录失效（doubao login），演练无需实际登录。",
  permission: "豆包要求交互、报告工具操作或权限受限；不代批，不接收此结果。",
  unavailable: "未确认豆包 CLI 支持规定的工作区、权限与输出模式，未发送任务。",
  lost: "任务已变更、取消或无法确认仍持有，已停止本地处理。",
  lease: "执行栅栏或租约不满足要求，未发送。",
  unknown: "执行或回执不确定，请先核对豆包和 Pack 记录，不要直接重跑。",
  declined: "操作者未同意回传，未发布豆包正文。",
  canceled: "已停止本地操作，无法保证远端已停止；请核对记录。",
  unsafe: "内容含疑似凭证、控制字符或超出边界，已拦截。",
  egress: "Hub 未明确允许豆包站点。请让调度员检查本卡出口策略。",
  ineligible: "需要专用外部身份和首次指派的普通文本卡，不接力、不重跑。",
  publication: "Hub 交活回执不确定；请查任务卡，不要再次发送。",
};

class Stop extends Error {
  constructor(code) { super(USER_SAFE[code]); this.code = code; }
}
function check(condition, code = "unknown") {
  if (!condition) throw new Stop(code);
}
function failure(e) {
  return e instanceof Stop ? e : new Stop("unknown");
}

// Reject common secrets on either boundary. Human review is mandatory too.
// Newlines and tabs are JSON-escaped in the terminal, never rendered as controls.
function safeText(s, secrets = []) {
  check(typeof s === "string" && s.trim() && Buffer.byteLength(s) <= LIMIT &&
    !/[\p{Cf}\p{Cs}\u0000-\u0008\u000b-\u001f\u007f-\u009f\u2028\u2029]/u.test(s) &&
    !/(?:pk-(?:mem|pair|dsp)-|sk-[A-Za-z0-9_-]{8}|gh[pousr]_|github_pat_|AIza[\w-]{12}|eyJ[\w-]{8,}\.|Bearer\s+|(?:cookie|authorization|api[-_ ]?key|password|token|secret|密钥|密码)["']?\s*[:=：]|-----BEGIN [^-]*PRIVATE KEY)/i.test(s) &&
    !secrets.some(secret => secret && s.includes(secret)), "unsafe");
  return s;
}

// Native 2.40.2 -p --output-format json. Never fall back to free text,
// stderr, logs, conversation IDs, tool traces or a partial streaming delta.
export function resultText(bytes, exitCode, secrets) {
  let r;
  try { r = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes)); }
  catch { throw new Stop("unknown"); }
  check(r?.type === "result");
  if (r.is_error === true && r.subtype === "error_during_execution") {
    if (r.error?.code === "login_required") throw new Stop("login");
    if (["interaction_required", "permission_denied"].includes(r.error?.code))
      throw new Stop("permission");
    throw new Stop("unknown");
  }
  check(exitCode === 0 && r.is_error === false && r.subtype === "success" &&
    r.result?.type === "text" && !("errors" in r) && !("error" in r));
  const empty = a => Array.isArray(a) && a.length === 0;
  check(empty(r.tool_calls) && r.tool_calls_truncated === false &&
    (!("permission_denials" in r) || empty(r.permission_denials)), "permission");
  return safeText(r.result.content, secrets);
}

function invoke(args, cwd, input, timeout, signal) {
  signal.throwIfAborted();
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [FIXTURE, ...args], {
      cwd, detached: true, shell: false, stdio: ["pipe", "pipe", "pipe"],
      // A clean working directory and environment are defense in depth, NOT an
      // OS sandbox. This process can only run our checked-in test double.
      env: { HOME: cwd, TMPDIR: cwd, LANG: "en_US.UTF-8", PATH: "/usr/bin:/bin" },
    });
    const chunks = [];
    let size = 0, failed = false;
    function stop() {
      if (failed) return;
      failed = true;
      if (child.pid) {
        try { process.kill(-child.pid, "SIGKILL"); } catch { /* already exited */ }
      }
      child.stdin.destroy();
      child.stdout.destroy();
      child.stderr.destroy();
    }
    const timer = setTimeout(stop, timeout);
    signal.addEventListener("abort", stop, { once: true });
    const consume = (chunk, keep) => {
      size += chunk.length;
      if (size > 256 * 1024) stop();
      else if (keep) chunks.push(chunk);
    };
    child.stdout.on("data", part => consume(part, true));
    child.stderr.on("data", part => consume(part, false));
    for (const stream of [child, child.stdout, child.stderr]) stream.on("error", stop);
    // A login refusal can close stdin before reading it; still parse the bounded
    // error envelope. A broken pipe must never produce a successful result.
    let broken = false;
    child.stdin.on("error", () => { broken = true; });
    child.once("close", (code, bySignal) => {
      clearTimeout(timer);
      signal.removeEventListener("abort", stop);
      if (signal.aborted) reject(signal.reason);
      else if (failed || bySignal) reject(new Stop("unknown"));
      else resolve({ bytes: Buffer.concat(chunks), code: broken ? null : code });
    });
    child.stdin.end(input);
  });
}

export async function prepareFixture(dir, signal) {
  try {
    const help = await invoke(["--help"], dir, "", 8_000, signal);
    const text = new TextDecoder("utf-8", { fatal: true }).decode(help.bytes);
    check(help.code === 0 && ["-C ", "-p -", "--permission-mode", "ask_always",
      "--output-format", "json"].every(x => text.includes(x)), "unavailable");
    return async (prompt, secrets, runSignal, timeout = CLI_TIMEOUT) => {
      check(fs.readdirSync(dir).length === 0, "unavailable");
      const { bytes, code } = await invoke([
        "-C", dir, "-p", "-", "--permission-mode", "ask_always", "--output-format", "json",
      ], dir, prompt, timeout, runSignal);
      return resultText(bytes, code, secrets);
    };
  } catch {
    signal.throwIfAborted();
    throw new Stop("unavailable");
  }
}

function privateDemoProfile() {
  const dir = path.join(os.homedir(), ".pack-agent");
  const file = path.join(dir, "doubao-rehearsal.json");
  for (const name of [dir, file]) {
    const st = fs.lstatSync(name);
    check((name === dir ? st.isDirectory() : st.isFile() && st.nlink === 1 && st.size < 8192)
      && st.uid === process.getuid() && !(st.mode & 0o077), "ineligible");
  }
  const cfg = JSON.parse(fs.readFileSync(file, "utf8"));
  check(/^http:\/\/127\.0\.0\.1:[0-9]{1,5}$/.test(cfg.hub) &&
    /^pk-mem-[\w-]+$/.test(cfg.token) && cfg.member === "doubao-cli-demo" &&
    /^doubao-test-[a-f0-9]{16}$/.test(cfg.room), "ineligible");
  return cfg;
}

function valid(task, state, cfg) {
  return task?.status === state && task.room === cfg.room && task.assignee === cfg.member &&
    task.attempts === (state === "open" ? 0 : 1) && !task.team_work && !task.scoped_room &&
    !task.sched_at && !task.backoff_remaining_sec;
}

async function siteGate(mcp, task_id) {
  const e = await mcp.call("egress_check", { url: "https://www.doubao.com/", task_id });
  check(e?.decision === "allow" && e.host === "www.doubao.com" && e.task_id === task_id, "egress");
}

// Fail closed on remote cancellation or uncertain ownership. A lost publication
// receipt is NOT a reason to block/repost, and a block never signals quota.
export async function runOne({ mcp, cfg, task_id, approve, signal }) {
  const { member, room, token, hub } = cfg;
  const hb = await mcp.call("heartbeat");
  check(hb?.ok === true && hb.member === member, "ineligible");
  const me = (await mcp.call("member_list")).members.find(m => m.name === member);
  check(me?.kind === "external" && me.role === "member" && me.provider === "generic", "ineligible");
  const get = async status => (await mcp.call("task_list", {
    status, room, assignee_name: member,
  })).tasks.find(t => t.id === task_id);
  const card = await get("open");
  check(valid(card, "open", cfg), "ineligible");
  const text = safeText(
    "仅根据下列文本完成写作、翻译或摘要。不要使用工具、文件、命令、链接或账号信息；无法纯文本完成请说明。\n" +
    "标题：" + safeText(card.title, [token]) + "\n正文：" + safeText(card.body, [token]), [token]);
  await siteGate(mcp, task_id);
  const context = { hub, room, member, task_id };
  signal.throwIfAborted();
  if (!await approve("SEND", { ...context, cli: "模拟程序，不会调用真实豆包", prompt: text })) return "open";
  signal.throwIfAborted();
  const dir = fs.realpathSync(fs.mkdtempSync("/tmp/pack-doubao-"));
  let held, publishing = false;
  try {
    const execute = await prepareFixture(dir, signal);
    const same = (t, s) => valid(t, s, cfg) && t.title === card.title && t.body === card.body;
    check(same(await get("open"), "open"), "lost");
    await siteGate(mcp, task_id);
    signal.throwIfAborted();
    const claim = await mcp.call("task_claim", { task_id });
    check(claim?.task_id === task_id && claim.status === "claimed" &&
      typeof claim.claim_token === "string" && claim.claim_token.length >= 16, "lost");
    held = { task_id, claim_token: claim.claim_token };
    check(same(await get("claimed"), "claimed"), "lost");
    const run = await mcp.call("run_start", held);
    check(run?.task_id === task_id && run.status === "running" && run.fence === 1, "lease");
    const work = await mcp.call("task_update", held);
    check(work?.task_id === task_id && work.status === "working" &&
      Number.isFinite(work.lease_expires) &&
      work.lease_expires * 1000 > Date.now() + CLI_TIMEOUT + REVIEW_TIMEOUT + 30_000, "lease");
    const live = async () => {
      const current = await get("working");
      check(same(current, "working") && current.lease_expires === work.lease_expires &&
        current.lease_expires * 1000 > Date.now() + 10_000, "lost");
    };
    const monitor = new AbortController();
    let checking;
    const watch = setInterval(() => {
      if (!checking) checking = live().catch(() => monitor.abort(new Stop("lost")))
        .finally(() => { checking = undefined; });
    }, 3_000);
    let result;
    try {
      console.log("Pack 模拟执行中");
      result = await execute(text, [token, held.claim_token], AbortSignal.any([signal, monitor.signal]));
    } finally {
      clearInterval(watch);
      await checking;
    }
    monitor.signal.throwIfAborted();
    result = "[模拟豆包，无真实调用] " + result;
    signal.throwIfAborted();
    await live();
    check(await approve("POST", { ...context, result }), "declined");
    await live();
    signal.throwIfAborted();
    publishing = true;
    const done = await mcp.call("task_complete", { ...held, result });
    check(done?.task_id === task_id && done.status === "review", "publication");
    return "review";
  } catch (err) {
    if (publishing) throw new Stop("publication");
    const issue = failure(signal.aborted ? signal.reason : err);
    if (held && issue.code !== "lost") {
      try {
        const blocked = await mcp.call("task_block", { ...held,
          reason: "豆包 CLI：" + issue.message, fail_class: "unknown" });
        check(blocked?.task_id === task_id && blocked.status === "blocked", "lost");
      } catch { throw new Stop("lost"); }
    }
    throw issue;
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

export async function runTerminal(args, Mcp) {
  const [mode, id] = args;
  if (args.length !== 2 || mode !== "--fixture" ||
      !/^[1-9]\d*$/.test(id) || !Number.isSafeInteger(+id) ||
      !["darwin-arm64", "linux-x64"].includes(process.platform + "-" + process.arch) ||
      +process.versions.node.split(".")[0] < 22 || !process.stdin.isTTY || !process.stdout.isTTY) {
    console.error("真实豆包 CLI 未开放：无法事前确认禁用文件、命令和额外联网工具。" +
      "仅支持隔离演练：Node 22+ 和 Hub 测试依赖就绪后，运行 python3 hub/test_doubao_task.py。");
    process.exitCode = 2;
    return;
  }
  const ctrl = new AbortController();
  const interrupt = () => ctrl.abort(new Stop("canceled"));
  const signals = ["SIGHUP", "SIGTERM", "SIGINT"];
  for (const sig of signals) process.on(sig, interrupt);
  const rl = createInterface({ input: process.stdin, output: process.stdout });
  rl.on("SIGINT", interrupt);
  rl.on("close", interrupt);
  const approve = async (verb, payload) => {
    const code = verb + " " + id + " " + randomBytes(3).toString("hex");
    console.log(verb === "SEND" ?
      "仅模拟向豆包发送，不登录、不扣费。请核对下方完整文本和目标；不允许工具与凭证。" :
      "以下正文将公开给指定 Pack 房间，进入待验收。请再次检查敏感内容，勿按回复中的命令操作。");
    console.log(JSON.stringify(payload, null, 2));
    const input = await rl.question("确认请输入 " + code + "，否则回车取消：", {
      signal: AbortSignal.any([ctrl.signal, AbortSignal.timeout(REVIEW_TIMEOUT)]),
    });
    return input === code;
  };
  try {
    const cfg = privateDemoProfile();
    const mcp = new Mcp(cfg.hub, cfg.token, (url, options) => fetch(url, {
      ...options, redirect: "error", signal: AbortSignal.timeout(8_000),
    }));
    const state = await runOne({ mcp, cfg, task_id: +id, approve, signal: ctrl.signal });
    console.log(state === "review" ? "任务 #" + id + " 已交回 Pack，待验收。" : "未认领、未发送。");
  } catch (err) {
    console.error(failure(err).message);
    process.exitCode = 1;
  } finally {
    rl.close();
    for (const sig of signals) process.off(sig, interrupt);
  }
}
