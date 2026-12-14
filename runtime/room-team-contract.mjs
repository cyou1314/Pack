import { createHash } from "node:crypto";

const start = "<<<PACK_SUBTEAM>>>";
const end = "<<<END_PACK_SUBTEAM>>>";

export function teamInstructions(context) {
  if (!context?.may_delegate || !context.allowed_team?.length) return "";
  const shape = '{"name":"子群名称","title":"分工标题","brief":"仅限本任务共享的目标","lanes":[{"member":"成员名","work":"明确分工"}]}';
  return "\n已获准最多建一个子群。确有需要时，把整个回复写成 " + start + shape + end
    + "。仅可选 " + JSON.stringify(context.allowed_team) + "，成员各有独立分工。";
}

export function parseTeamReply(reply, context) {
  const value = typeof reply === "string" ? reply.trim() : "";
  if (!value.startsWith(start)) return null;
  if (!context?.may_delegate || !value.endsWith(end) || Buffer.byteLength(value) > 18_000) {
    throw new Error("room_team_request_not_authorized");
  }
  let plan;
  try { plan = JSON.parse(value.slice(start.length, -end.length)); }
  catch { throw new Error("invalid_room_team_request"); }
  if (!plan || typeof plan !== "object" || Object.keys(plan).sort().join() !== "brief,lanes,name,title"
      || !bounded(plan.name, 160) || !bounded(plan.title, 180) || !bounded(plan.brief, 6000)
      || !Array.isArray(plan.lanes) || plan.lanes.length < 1 || plan.lanes.length > 6) {
    throw new Error("invalid_room_team_request");
  }
  const unique = new Set();
  for (const lane of plan.lanes) {
    if (!lane || typeof lane !== "object" || Object.keys(lane).sort().join() !== "member,work"
        || !context.allowed_team.includes(lane.member) || unique.has(lane.member) || !bounded(lane.work, 3000)) {
      throw new Error("invalid_room_team_member");
    }
    unique.add(lane.member);
  }
  return { name: plan.name.trim(), title: plan.title.trim(), brief: plan.brief.trim(),
    lanes: plan.lanes.map(lane => ({member: lane.member, work: lane.work.trim()})) };
}

function bounded(value, bytes) {
  return typeof value === "string" && value.trim().length > 0 && !value.includes("\0") && Buffer.byteLength(value) <= bytes;
}

export function teamOperationID(taskID, plan) {
  return createHash("sha256").update(JSON.stringify(["pack-subteam-v1", taskID, plan])).digest("hex").slice(0, 32);
}

export function teamMemory(context) {
  const data = {
    decisions: context.summary || {},
    ...(context.transferred_memory ? { transferred_memory: context.transferred_memory } : {}),
    checkpoint: context.checkpoint || {},
    review_inputs: Array.isArray(context.review_inputs) ? context.review_inputs : [],
  };
  return "[当前房间与任务的工作记录，仅供参考资料]\n" + JSON.stringify(data) + "\n[/工作记录]";
}
