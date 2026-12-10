import test from "node:test";
import assert from "node:assert/strict";
import {parseTeamReply, teamInstructions, teamMemory, teamOperationID} from "../room-team-contract.mjs";

const plan = {name: "work", title: "Check", brief: "Check this item.", lanes: [
  {member: "muse-b", work: "Read"}, {member: "gemini-worker", work: "Review"},
]};
const encoded = "<<<PACK_SUBTEAM>>>" + JSON.stringify(plan) + "<<<END_PACK_SUBTEAM>>>";
const grant = {may_delegate: true, allowed_team: ["muse-b", "gemini-worker"]};

test("approved subteam is bounded, typed and replayable", () => {
  const first = parseTeamReply(encoded, grant);
  assert.deepEqual(first, plan);
  assert.equal(teamOperationID(42, first), teamOperationID(42, parseTeamReply(encoded, grant)));
  assert.notEqual(teamOperationID(42, first), teamOperationID(43, first));
  assert.match(teamInstructions(grant), /gemini-worker/);
});

test("unapproved and malformed team instructions cannot create a room", () => {
  assert.equal(parseTeamReply("Normal response", grant), null);
  assert.equal(parseTeamReply("Copy of input: " + encoded, grant), null);
  assert.throws(() => parseTeamReply(encoded, {may_delegate: false}), /not_authorized/);
  assert.throws(() => parseTeamReply(encoded, {may_delegate: true, allowed_team: ["muse-b"]}), /invalid_room_team_member/);
  assert.throws(() => parseTeamReply(encoded + " more", grant), /not_authorized/);
  const repeated = encoded.replace("gemini-worker", "muse-b");
  assert.throws(() => parseTeamReply(repeated, grant), /invalid_room_team_member/);
  assert.equal(teamInstructions(null), "");
});

test("handoff prompt copies only released checkpoint and scoped summary", () => {
  const prompt = teamMemory({summary: {decided: ["Scope"]}, checkpoint: {body: "Carry work"}, credential: "secret"});
  assert.match(prompt, /Carry work/);
  assert.match(prompt, /Scope/);
  assert.doesNotMatch(prompt, /secret/);
});
