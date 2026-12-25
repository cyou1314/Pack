import { test } from 'node:test';
import assert from 'node:assert/strict';
import os from 'node:os';
import path from 'node:path';
import { mkdtemp, rm } from 'node:fs/promises';
import { createServer } from 'node:net';
import {
  LOCAL_OWNER_APPROVAL_PROTOCOL,
  openWithPackLocalOwnerUI
} from '../computer-use/local-owner-approval.mjs';
import { SyntheticOpenSkydiveMCP, SyntheticOpenSkydiveBackend } from '../computer-use/synthetic-open-skydive-mcp.mjs';

const target = { identity: 'com.example.local-ui-test', windowId: 'window-test-1' };
const policy = {
  revision: 'local-ui-policy-1',
  allowedTargets: [target],
  allowedActionKinds: ['click', 'type'],
  maxApprovalMs: 60_000,
  expiresAt: 1_800_000_120_000
};

async function localUI(handler) {
  const directory = await mkdtemp(path.join(os.tmpdir(), 'pack-cu-approval-'));
  const socketPath = path.join(directory, 'owner.sock');
  const server = createServer(socket => {
    let buffer = '';
    socket.setEncoding('utf8');
    socket.on('data', chunk => {
      buffer += chunk;
      if (buffer.length > 24 * 1024) { socket.destroy(); return; }
      const newline = buffer.indexOf('\n');
      if (newline < 0) return;
      const request = JSON.parse(buffer.slice(0, newline));
      Promise.resolve(handler(request)).then(response => {
        socket.end(`${JSON.stringify(response)}\n`);
      }, () => socket.destroy());
    });
  });
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(socketPath, resolve);
  });
  return {
    socketPath,
    close: async () => {
      await new Promise(resolve => server.close(resolve));
      await rm(directory, { recursive: true, force: true });
    }
  };
}

function decision(request, approved) {
  return {
    protocol: LOCAL_OWNER_APPROVAL_PROTOCOL,
    type: 'approval_decision',
    requestId: request.requestId,
    actionHash: request.binding.actionHash,
    approved
  };
}

async function gateFor(socketPath, clock) {
  const mcp = new SyntheticOpenSkydiveMCP({ target, policy, now: clock.now });
  const backend = new SyntheticOpenSkydiveBackend(mcp);
  const gate = await openWithPackLocalOwnerUI({
    backend,
    policy,
    profile: { id: 'profile-local-ui-test', enabledCapabilities: ['computerUse'] },
    socketPath,
    now: clock.now
  });
  return { gate, mcp };
}

test('Pack local UI callback reviews and approves the exact frozen action through the gate', async t => {
  let now = 1_800_000_000_000;
  const clock = { now: () => now };
  let seen;
  const ui = await localUI(request => {
    seen = request;
    return decision(request, true);
  });
  t.after(ui.close);

  const { gate, mcp } = await gateFor(ui.socketPath, clock);
  const action = { kind: 'type', text: 'private synthetic input' };
  const request = gate.prepareAction({
    runId: 'run-local-ui-test',
    profileId: 'profile-local-ui-test',
    target,
    action,
    expiresAt: now + 10_000
  });
  const preview = gate.getLocalApprovalPreview(request.requestId);
  assert.deepEqual(await gate.requestOwnerApproval(request.requestId), {
    status: 'approved', binding: preview.binding
  });
  assert.equal(seen.protocol, LOCAL_OWNER_APPROVAL_PROTOCOL);
  assert.equal(seen.type, 'approval_request');
  assert.equal(seen.requestId, preview.requestId);
  assert.deepEqual(seen.binding, preview.binding);
  assert.deepEqual(seen.target, preview.target);
  assert.deepEqual(seen.action, action);
  assert.deepEqual(await gate.execute(request.requestId), { status: 'executed' });
  assert.equal(mcp.counts.executions, 1);
});

test('Pack local UI denial is final and does not execute the synthetic action', async t => {
  const now = 1_800_000_000_000;
  const clock = { now: () => now };
  const ui = await localUI(request => decision(request, false));
  t.after(ui.close);

  const { gate, mcp } = await gateFor(ui.socketPath, clock);
  const request = gate.prepareAction({
    runId: 'run-local-ui-denied',
    profileId: 'profile-local-ui-test',
    target,
    action: { kind: 'click', x: 3, y: 8 },
    expiresAt: now + 10_000
  });
  assert.deepEqual(await gate.requestOwnerApproval(request.requestId), { status: 'denied' });
  await assert.rejects(gate.execute(request.requestId), /approval_required_or_consumed/);
  assert.equal(mcp.counts.executions, 0);
});

test('misbound UI reply and unavailable local UI fail closed', async t => {
  const now = 1_800_000_000_000;
  const clock = { now: () => now };
  const ui = await localUI(request => ({ ...decision(request, true), actionHash: '0'.repeat(64) }));
  t.after(ui.close);

  const { gate, mcp } = await gateFor(ui.socketPath, clock);
  const request = gate.prepareAction({
    runId: 'run-local-ui-mismatch',
    profileId: 'profile-local-ui-test',
    target,
    action: { kind: 'click', x: 1, y: 2 },
    expiresAt: now + 10_000
  });
  await assert.rejects(gate.requestOwnerApproval(request.requestId), /owner_approval_unavailable/);
  await assert.rejects(gate.execute(request.requestId), /approval_required_or_consumed/);
  assert.equal(mcp.counts.executions, 0);

  const unavailable = await gateFor(path.join(os.tmpdir(), `missing-pack-cu-${process.pid}.sock`), clock);
  const second = unavailable.gate.prepareAction({
    runId: 'run-local-ui-unavailable',
    profileId: 'profile-local-ui-test',
    target,
    action: { kind: 'click', x: 2, y: 3 },
    expiresAt: now + 10_000
  });
  await assert.rejects(unavailable.gate.requestOwnerApproval(second.requestId), /owner_approval_unavailable/);
  assert.equal(unavailable.mcp.counts.executions, 0);
});

test('non-synthetic backends remain unavailable even when using the native UI adapter', async t => {
  const now = 1_800_000_000_000;
  const ui = await localUI(request => decision(request, true));
  t.after(ui.close);
  let opened = false;
  await assert.rejects(openWithPackLocalOwnerUI({
    backend: {
      executionGuard: 'pack.computer-use.atomic-revalidation.v1',
      openDedicatedSession() { opened = true; },
      verifySessionOwnership() {},
      executeIfCurrent() {},
      reconcileAttempt() {},
      stopOwnedSession() {},
      releaseExclusiveLease() {}
    },
    policy,
    profile: { id: 'profile-local-ui-test', enabledCapabilities: ['computerUse'] },
    socketPath: ui.socketPath,
    now: () => now
  }), /backend_read_only/);
  assert.equal(opened, false);
});
