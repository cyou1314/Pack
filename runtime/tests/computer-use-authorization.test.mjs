import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  COMPUTER_USE_EXECUTION_GUARD,
  ComputerUseAuthorization
} from '../computer-use/authorization.mjs';
import {
  SyntheticOpenSkydiveMCP,
  SyntheticOpenSkydiveBackend
} from '../computer-use/synthetic-open-skydive-mcp.mjs';

const target = { identity: 'com.example.synthetic-app', windowId: 'window-1' };
const policy = {
  revision: 'policy-1',
  allowedTargets: [target],
  allowedActionKinds: ['click', 'type'],
  maxApprovalMs: 60_000,
  expiresAt: 1_800_000_120_000
};
const privateText = 'synthetic-private-input-not-for-hub-or-audit';

// Test-only local owner UI stub; production must supply its actual owner-review UI.
async function harness(initialPolicy = policy, requestLocalOwnerApproval = async () => true) {
  let now = 1_800_000_000_000;
  const clock = { now: () => now, advance: ms => { now += ms; } };
  const mcp = new SyntheticOpenSkydiveMCP({ target, policy: initialPolicy, now: clock.now });
  const backend = new SyntheticOpenSkydiveBackend(mcp);
  const gate = await ComputerUseAuthorization.open({
    backend, policy: initialPolicy,
    profile: { id: 'profile-synthetic-1', enabledCapabilities: ['computerUse'] },
    requestLocalOwnerApproval,
    now: clock.now
  });
  return { gate, backend, mcp, clock };
}

async function prepareApproved(gate, clock, action = { kind: 'type', text: privateText }) {
  const request = gate.prepareAction({
    runId: 'run-synthetic-1',
    profileId: 'profile-synthetic-1',
    target,
    action,
    expiresAt: clock.now() + 10_000
  });
  const preview = gate.getLocalApprovalPreview(request.requestId);
  const approval = await gate.requestOwnerApproval(request.requestId);
  assert.equal(approval.status, 'approved');
  return { request, preview };
}

test('MCP synthetic endpoint advertises only its local test tools', async () => {
  const { backend } = await harness();
  const tools = await backend.listTools();
  assert.equal(tools.length, 6);
  assert.ok(tools.every(tool => tool.name.startsWith('pack.synthetic.open_skydive.')));
  assert.ok(tools.every(tool => tool.description.includes('Synthetic local regression fixture')));
});

test('approval binds run, profile, revision, target window, action hash, and expiry', async () => {
  const ownerReviews = [];
  const { gate, clock } = await harness(policy, async preview => {
    ownerReviews.push(preview);
    return true;
  });
  assert.throws(() => gate.prepareAction({
    runId: 'run-synthetic-1', profileId: 'different-profile', target,
    action: { kind: 'click', x: 1, y: 1 }, expiresAt: clock.now() + 1_000
  }), /profile_mismatch/);
  const request = gate.prepareAction({
    runId: 'run-synthetic-1', profileId: 'profile-synthetic-1', target,
    action: { kind: 'type', text: privateText }, expiresAt: clock.now() + 10_000
  });
  const preview = gate.getLocalApprovalPreview(request.requestId);
  const fields = ['runId', 'profileId', 'policyRevision', 'targetIdentity', 'windowId', 'actionHash', 'expiresAt'];
  for (const field of fields) {
    request.binding[field] = field === 'expiresAt'
      ? preview.binding.expiresAt + 1
      : `${preview.binding[field]}-changed`;
  }
  assert.equal(typeof gate.approve, 'undefined');
  const approval = await gate.requestOwnerApproval(request.requestId);
  assert.equal(approval.status, 'approved');
  assert.deepEqual(ownerReviews[0].binding, preview.binding);
  assert.deepEqual(approval.binding, preview.binding);
  assert.equal(Object.isFrozen(ownerReviews[0]), true);
  assert.equal(Object.isFrozen(ownerReviews[0].binding), true);
});

test('owner UI denial cannot execute and missing owner UI keeps the path unavailable', async () => {
  const { gate, clock } = await harness(policy, async () => false);
  const request = gate.prepareAction({
    runId: 'run-synthetic-1', profileId: 'profile-synthetic-1', target,
    action: { kind: 'click', x: 1, y: 2 }, expiresAt: clock.now() + 5_000
  });
  assert.deepEqual(await gate.requestOwnerApproval(request.requestId), { status: 'denied' });
  await assert.rejects(gate.execute(request.requestId), /approval_required_or_consumed/);

  const mcp = new SyntheticOpenSkydiveMCP({ target, policy, now: () => 1_800_000_000_000 });
  const backend = new SyntheticOpenSkydiveBackend(mcp);
  await assert.rejects(ComputerUseAuthorization.open({
    backend, policy,
    profile: { id: 'profile-synthetic-1', enabledCapabilities: ['computerUse'] },
    now: () => 1_800_000_000_000
  }), /local_owner_approval_unavailable/);
  assert.equal(mcp.callNames.length, 0);
});

test('execution rejects a changed target window or changed action before the side effect', async t => {
  await t.test('target identity changed', async () => {
    const { gate, clock, mcp } = await harness();
    const { request } = await prepareApproved(gate, clock);
    mcp.setTarget({ identity: 'com.example.other-app', windowId: target.windowId });
    assert.deepEqual(await gate.execute(request.requestId), {
      status: 'rejected', reason: 'target_changed'
    });
    assert.equal(mcp.counts.executions, 0);
  });
  await t.test('window identity changed', async () => {
    const { gate, clock, mcp } = await harness();
    const { request } = await prepareApproved(gate, clock);
    mcp.setTarget({ identity: target.identity, windowId: 'window-2' });
    assert.deepEqual(await gate.execute(request.requestId), {
      status: 'rejected', reason: 'window_changed'
    });
    assert.equal(mcp.counts.executions, 0);
  });
  await t.test('action payload changed at the bridge boundary', async () => {
    const { gate, clock, mcp } = await harness();
    const { request } = await prepareApproved(gate, clock);
    mcp.changeNextAction({ kind: 'type', text: 'different-action' });
    assert.deepEqual(await gate.execute(request.requestId), {
      status: 'rejected', reason: 'action_changed'
    });
    assert.equal(mcp.counts.executions, 0);
  });
});

test('late approval after action expiry or policy revision change is rejected', async t => {
  await t.test('action expiry', async () => {
    const { gate, clock } = await harness();
    const request = gate.prepareAction({
      runId: 'run-synthetic-1', profileId: 'profile-synthetic-1', target,
      action: { kind: 'click', x: 10, y: 20 }, expiresAt: clock.now() + 2_000
    });
    const preview = gate.getLocalApprovalPreview(request.requestId);
    clock.advance(2_001);
    await assert.rejects(gate.requestOwnerApproval(request.requestId), /authorization_expired/);
  });
  await t.test('action expires while the owner UI is reviewing it', async () => {
    let reviewStarted;
    let finishReview;
    const started = new Promise(resolve => { reviewStarted = resolve; });
    const waitForReview = new Promise(resolve => { finishReview = resolve; });
    const { gate, clock } = await harness(policy, async () => {
      reviewStarted();
      await waitForReview;
      return true;
    });
    const request = gate.prepareAction({
      runId: 'run-synthetic-1', profileId: 'profile-synthetic-1', target,
      action: { kind: 'click', x: 10, y: 20 }, expiresAt: clock.now() + 2_000
    });
    const approval = gate.requestOwnerApproval(request.requestId);
    await started;
    assert.throws(() => gate.replacePolicy({ ...policy, revision: 'policy-2' }), /operation_in_progress/);
    clock.advance(2_001);
    finishReview();
    await assert.rejects(approval, /authorization_expired/);
  });
  await t.test('policy expiry', async () => {
    const shortPolicy = { ...policy, expiresAt: 1_800_000_005_000 };
    const { gate, clock } = await harness(shortPolicy);
    const request = gate.prepareAction({
      runId: 'run-synthetic-1', profileId: 'profile-synthetic-1', target,
      action: { kind: 'click', x: 10, y: 20 }, expiresAt: clock.now() + 4_000
    });
    const preview = gate.getLocalApprovalPreview(request.requestId);
    clock.advance(5_001);
    await assert.rejects(gate.requestOwnerApproval(request.requestId), /policy_expired/);
  });
  await t.test('policy revision changed before approval', async () => {
    const { gate, clock, mcp } = await harness();
    const request = gate.prepareAction({
      runId: 'run-synthetic-1', profileId: 'profile-synthetic-1', target,
      action: { kind: 'click', x: 10, y: 20 }, expiresAt: clock.now() + 2_000
    });
    const preview = gate.getLocalApprovalPreview(request.requestId);
    const nextPolicy = { ...policy, revision: 'policy-2' };
    gate.replacePolicy(nextPolicy);
    mcp.setPolicy(nextPolicy);
    await assert.rejects(gate.requestOwnerApproval(request.requestId), /policy_changed/);
  });
  await t.test('policy revision changed at execution', async () => {
    const { gate, clock, mcp } = await harness();
    const { request } = await prepareApproved(gate, clock);
    mcp.setPolicy({ ...policy, revision: 'policy-2' });
    assert.deepEqual(await gate.execute(request.requestId), {
      status: 'rejected', reason: 'policy_changed'
    });
    assert.equal(mcp.counts.executions, 0);
  });
  await t.test('action expires after approval', async () => {
    const { gate, clock, mcp } = await harness();
    const { request } = await prepareApproved(gate, clock, { kind: 'click', x: 4, y: 8 });
    clock.advance(10_001);
    await assert.rejects(gate.execute(request.requestId), /authorization_expired/);
    assert.equal(mcp.counts.executions, 0);
  });
});

test('lost acknowledgement blocks retry, later actions, Stop, and lease release until reconciled', async () => {
  const { gate, clock, mcp } = await harness();
  const first = await prepareApproved(gate, clock, { kind: 'click', x: 3, y: 9 });
  const second = await prepareApproved(gate, clock, { kind: 'type', text: 'later-action' });
  mcp.loseNextAcknowledgement({ pendingReconciliations: 1 });

  assert.deepEqual(await gate.execute(first.request.requestId), { status: 'outcome_uncertain' });
  assert.equal(gate.state, 'outcome_uncertain');
  assert.equal(mcp.counts.executions, 1);
  await assert.rejects(gate.execute(second.request.requestId), /outcome_uncertain/);
  await assert.rejects(gate.stopOwnedSession(), /outcome_uncertain/);
  await assert.rejects(gate.releaseExclusiveLease(), /outcome_uncertain/);
  assert.throws(() => gate.transferExclusiveLease(), /lease_transfer_unavailable/);
  assert.equal(mcp.counts.stops, 0);
  assert.equal(mcp.counts.releases, 0);
  assert.equal(mcp.counts.leaseHeld, true);

  assert.deepEqual(await gate.reconcile(), { status: 'outcome_uncertain' });
  await assert.rejects(gate.execute(second.request.requestId), /outcome_uncertain/);
  assert.deepEqual(await gate.reconcile(), { status: 'reconciled', outcome: 'executed' });
  assert.equal(gate.state, 'ready');

  await assert.rejects(gate.execute(first.request.requestId), /approval_required_or_consumed/);
  assert.deepEqual(await gate.execute(second.request.requestId), { status: 'executed' });
  assert.equal(mcp.counts.executions, 2);
  assert.equal(mcp.counts.leaseHeld, true);
});

test('Stop is not sent unless the same session ownership proof remains unambiguous', async () => {
  const { gate, mcp } = await harness();
  mcp.setOwnership('ambiguous');
  await assert.rejects(gate.stopOwnedSession(), /session_ownership_ambiguous/);
  assert.equal(mcp.counts.stops, 0);
  assert.equal(gate.leaseHeld, true);

  mcp.setOwnership(true);
  assert.deepEqual(await gate.confirmSessionOwnership(), { status: 'owned' });
  assert.deepEqual(await gate.stopOwnedSession(), { status: 'stopped' });
  assert.equal(mcp.counts.stops, 1);
  assert.equal(mcp.counts.leaseHeld, true);
  assert.deepEqual(await gate.releaseExclusiveLease(), { status: 'released' });
  assert.equal(mcp.counts.releases, 1);
  assert.equal(mcp.counts.leaseHeld, false);
});

test('self-declared guard and arbitrary MCP transport cannot enable a production backend', async () => {
  assert.throws(() => new SyntheticOpenSkydiveBackend({ request: async () => ({}) }),
    /invalid_synthetic_mcp/);
  let opened = false;
  const backend = {
    executionGuard: COMPUTER_USE_EXECUTION_GUARD,
    openDedicatedSession() { opened = true; },
    verifySessionOwnership() {},
    executeIfCurrent() {},
    reconcileAttempt() {},
    stopOwnedSession() {},
    releaseExclusiveLease() {}
  };
  await assert.rejects(ComputerUseAuthorization.open({
    backend, policy, profile: { id: 'profile-1', enabledCapabilities: ['computerUse'] },
    requestLocalOwnerApproval: async () => true
  }),
    /backend_read_only/);
  assert.equal(opened, false);
});

test('profile without explicit computerUse opt-in cannot open the guarded path', async () => {
  let opened = false;
  const backend = {
    executionGuard: 'none',
    openDedicatedSession() { opened = true; }
  };
  await assert.rejects(ComputerUseAuthorization.open({
    backend, policy, profile: { id: 'profile-1', enabledCapabilities: ['chat'] }
  }), /computer_use_not_enabled/);
  assert.equal(opened, false);
});

test('expired policy fails before opening a session and policy revisions cannot be reused', async () => {
  const expiredPolicy = { ...policy, expiresAt: 1_799_999_999_999 };
  const expiredBridge = new SyntheticOpenSkydiveMCP({ target, policy: expiredPolicy, now: () => 1_800_000_000_000 });
  const expiredBackend = new SyntheticOpenSkydiveBackend(expiredBridge);
  await assert.rejects(ComputerUseAuthorization.open({
    backend: expiredBackend,
    policy: expiredPolicy,
    profile: { id: 'profile-synthetic-1', enabledCapabilities: ['computerUse'] },
    now: () => 1_800_000_000_000
  }), /policy_expired/);
  assert.equal(expiredBridge.callNames.length, 0);

  const { gate } = await harness();
  gate.replacePolicy({ ...policy, revision: 'policy-2' });
  assert.throws(() => gate.replacePolicy(policy), /policy_revision_reuse/);
});

test('synthetic MCP does not retain private action text in its exposed call trace', async () => {
  const { gate, clock, mcp } = await harness();
  const { request } = await prepareApproved(gate, clock);
  assert.deepEqual(await gate.execute(request.requestId), { status: 'executed' });
  assert.ok(!JSON.stringify(mcp.callNames).includes(privateText));
  assert.equal(mcp.counts.executions, 1);
});
