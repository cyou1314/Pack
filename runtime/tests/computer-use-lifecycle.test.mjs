import { mkdtempSync, readdirSync, realpathSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import assert from 'node:assert/strict';

import { acquireDesktopLease } from '../computer-use/desktop-lease.mjs';
import { ComputerUseDriver } from '../computer-use/driver.mjs';
import { createSimulatedComputerUseDriver, simulatedDesktopTarget } from '../computer-use/simulated-driver.mjs';
import { DesktopSupervisor } from '../computer-use/supervisor.mjs';
import { runBoundedProcess } from '../process-supervisor.mjs';

const bootId = 'a9ce21ce-084b-4a3b-bd27-f38d94b91355';
const profileId = '47b72d93-1d8f-49ca-b861-0a355bd42c3b';
const { windowId } = simulatedDesktopTarget;
const target = { ...simulatedDesktopTarget, width: 32, height: 24 };
const privateText = 'sensitive fixture: secret prompt and login';
const grant = { profileId, taskId: 41, member: 'fixture-agent',
  allowedTarget: simulatedDesktopTarget, allowedActions: ['readAX', 'captureWindow', 'typeText', 'click'],
  durationMs: 5000, maxActions: 10 };
const generation = 'b'.repeat(32);
const proof = { held: true, verified: true, fenced: true, generation,
  task_id: grant.taskId, holder: grant.member };
const click = { target: windowId, action: 'click', parameters: { x: 3, y: 5 } };

function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}

function makeDriver(overrides = {}) {
  return new ComputerUseDriver({ kind: 'simulated', capabilities: ['click'],
    health: async () => true, start: async () => {}, resolveTarget: async () => target,
    click: async () => true, stop: () => ({ quiescent: true }), ...overrides });
}

function setup(t, driver = createSimulatedComputerUseDriver(), options = {}) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'pack-computer-use-lifecycle-')));
  const leaseFactory = id => acquireDesktopLease(id, { root, getBootId: () => bootId });
  const host = new DesktopSupervisor({ driver, leaseFactory, ...options });
  t.after(async () => {
    await host.stop();
    rmSync(root, { recursive: true, force: true });
  });
  const calls = [];
  const hub = {
    async acquire(args) { calls.push(['acquire', args]); return proof; },
    async verify(args) { calls.push(['verify', args]); return proof; },
    async release(args) { calls.push(['release', args]); },
  };
  return { host, hub, calls, root };
}

test('simulated lifecycle keeps text, AX and screenshot data local and creates no result files', async t => {
  const { host, hub, calls, root } = setup(t);
  const session = await host.start(grant, hub);
  await assert.rejects(host.execute(session, { ...click, target: 'different-window' }),
    { code: 'scope_denied' });
  await assert.rejects(host.execute(session, { ...click, action: 'pressKey', parameters: { key: 'Tab' } }),
    { code: 'scope_denied' });
  await host.execute(session, { action: 'typeText', target: windowId, parameters: { text: privateText } });
  const ax = await host.execute(session, { action: 'readAX', target: windowId });
  assert.equal(ax.label, `Typed ${Buffer.byteLength(privateText)} bytes`);
  const pixels = await host.execute(session, { action: 'captureWindow', target: windowId });
  assert.equal(pixels.rgba.byteLength, 32 * 24 * 4);
  assert.deepEqual(readdirSync(root), [`desktop-${bootId}.lock`]);
  assert.deepEqual(await host.stop(), { phase: 'idle', inFlight: false });
  assert.deepEqual(readdirSync(root), []);
  assert.deepEqual(calls[0], ['acquire', { taskId: 41, fenced: true }]);
  assert.deepEqual(calls.at(-1), ['release', { taskId: 41, generation }]);
  assert.ok(calls.filter(([method]) => method === 'verify').every(([, args]) =>
    JSON.stringify(args) === JSON.stringify({ taskId: 41, member: grant.member, generation })));
  assert.ok(!JSON.stringify([calls, host.status()]).includes(privateText));
});

test('a backend-reported different application cannot bypass the owner grant', async t => {
  let effects = 0;
  const { host, hub } = setup(t, makeDriver({
    resolveTarget: async () => ({ ...target, appId: 'com.example.Different' }),
    click: () => { effects++; },
  }));
  const session = await host.start(grant, hub);
  await assert.rejects(host.execute(session, click), { code: 'scope_denied' });
  assert.equal(effects, 0);
});

for (const [reason, revoke] of [
  ['cancelled task', () => ({ held: false })],
  ['task transferred', () => ({ ...proof, holder: 'other-agent' })],
  ['generation replaced', () => ({ ...proof, generation: 'c'.repeat(32) })],
  ['connection lost', () => { throw Error(privateText); }],
]) {
  test(`polling stops an idle session on ${reason}`, { timeout: 5000 }, async t => {
    const released = deferred();
    const { host, hub } = setup(t, makeDriver(), { pollMs: 10 });
    let valid = true;
    hub.verify = async () => valid ? proof : revoke();
    hub.release = async () => { released.resolve(); };
    const session = await host.start(grant, hub);
    valid = false;
    await released.promise;
    assert.equal((await host.stop()).phase, 'idle');
    await assert.rejects(host.execute(session, click), { code: 'session_inactive' });
  });
}

test('start stops on an unresponsive Hub acquire; late proof cannot start the driver', { timeout: 5000 }, async t => {
  const response = deferred();
  let starts = 0, signal;
  const { host, hub } = setup(t, makeDriver({ start: () => { starts++; } }), { hubTimeoutMs: 30 });
  hub.acquire = async (_args, options) => {
    signal = options.signal;
    return response.promise;
  };
  await assert.rejects(host.start(grant, hub), { code: 'hub_authorization_lost' });
  response.resolve(proof);
  assert.equal(signal.aborted, true);
  assert.equal(starts, 0);
  assert.equal(host.status().phase, 'idle');
});

test('independent expiry drains without a new call', { timeout: 5000 }, async t => {
  const stopped = deferred();
  const { host, hub } = setup(t, makeDriver({ stop() {
    stopped.resolve();
    return { quiescent: true };
  } }));
  await host.start({ ...grant, durationMs: 100 }, hub);
  await stopped.promise;
  assert.equal((await host.stop()).phase, 'idle');
});

test('operation deadline aborts work and never replays an unknown result', { timeout: 5000 }, async t => {
  let actions = 0;
  const { host, hub } = setup(t, makeDriver({ click: async ({ signal }) => {
    actions++;
    if (!signal.aborted) await new Promise(resolve => signal.addEventListener('abort', resolve, { once: true }));
    throw Error(privateText);
  } }), { operationTimeoutMs: 70 });
  const session = await host.start(grant, hub);
  await assert.rejects(host.execute(session, click), { code: 'desktop_outcome_unknown' });
  assert.equal((await host.stop()).phase, 'idle');
  await assert.rejects(host.execute(session, click), { code: 'session_inactive' });
  assert.equal(actions, 1);
});

test('no positive acknowledgement or a private driver error never appears as success', async t => {
  for (const clickImpl of [async () => false, async () => { throw Error(privateText); }]) {
    const { host, hub } = setup(t, makeDriver({ click: clickImpl }));
    const session = await host.start(grant, hub);
    await assert.rejects(host.execute(session, click), { message: 'desktop_outcome_unknown' });
    assert.equal((await host.stop()).phase, 'idle');
  }
});

test('unconfirmed exit fails closed even when stop itself claims success', { timeout: 5000 }, async t => {
  const entered = deferred();
  const hung = deferred();
  const { host, hub } = setup(t, makeDriver({ click: async () => {
    entered.resolve();
    return hung.promise;
  } }), { drainTimeoutMs: 20 });
  const session = await host.start(grant, hub);
  const result = assert.rejects(host.execute(session, click), { code: 'desktop_outcome_unknown' });
  await entered.promise;
  assert.equal((await host.stop()).phase, 'recovery_required');
  await result;
  await assert.rejects(host.start(grant, hub), { code: 'recovery_required' });
  hung.resolve();
  assert.equal((await host.confirmRecovery()).phase, 'idle');
});

test('unexpected driver exit forces drain without reading an error payload', { timeout: 5000 }, async t => {
  const signalled = deferred();
  const stopped = deferred();
  const { host, hub } = setup(t, makeDriver({
    start: () => ({ exited: signalled.promise }),
    stop: () => { stopped.resolve(); return { quiescent: true }; },
  }));
  const session = await host.start(grant, hub);
  signalled.resolve(privateText);
  await stopped.promise;
  assert.equal((await host.stop()).phase, 'idle');
  await assert.rejects(host.execute(session, click), { code: 'session_inactive' });
});

test('a child surviving leader exit keeps desktop recovery required', { timeout: 5000 }, async t => {
  let processQuiescent = false;
  const { host, hub } = setup(t, makeDriver({
    async click({ signal }) {
      // It inherits the dedicated group, closes all pipes and self-terminates.
      // The leader can exit successfully before its other processes are gone.
      await runBoundedProcess(process.execPath, ['-e', `
        const child = require('node:child_process').spawn(process.execPath,
          ['-e', 'setTimeout(() => {}, 750)'], {stdio: 'ignore'});
        child.unref();
      `], { signal, timeoutMs: 2000, maxOutputBytes: 1024, requireProcessGroupExit: true });
      processQuiescent = true;
    },
    stop: () => ({ quiescent: processQuiescent }),
  }));
  const session = await host.start(grant, hub);
  await assert.rejects(host.execute(session, click), { code: 'desktop_outcome_unknown' });
  assert.equal((await host.stop()).phase, 'recovery_required');
  assert.equal(processQuiescent, false);
});

test('the approved window survives resize but rejects its replacement and a restarted process', async t => {
  let actual = target;
  let effects = 0;
  const { host, hub } = setup(t, makeDriver({
    resolveTarget: async () => actual,
    click: () => { effects++; return true; },
  }));
  const session = await host.start(grant, hub);
  await assert.rejects(host.execute(session, { ...click, target: 'sibling-window' }),
    { code: 'scope_denied' });
  actual = { ...target, windowId: 'reopened-window' };
  await assert.rejects(host.execute(session, click), { code: 'target_unavailable' });
  await assert.rejects(host.execute(session, { ...click, target: actual.windowId }),
    { code: 'scope_denied' });
  actual = { ...target, instanceId: 'restarted-app-instance' };
  await assert.rejects(host.execute(session, click), { code: 'scope_denied' });
  actual = { ...target, width: 48, height: 36 };
  assert.deepEqual(await host.execute(session, click), { applied: true });
  assert.equal(effects, 1);
});

test('a revoked Hub generation suppresses a result even before the next poll', async t => {
  let current = proof;
  const { host, hub } = setup(t, makeDriver({
    click: () => { current = { ...proof, generation: 'c'.repeat(32) }; return true; },
  }), { pollMs: 2000 });
  hub.verify = async () => current;
  const session = await host.start(grant, hub);
  await assert.rejects(host.execute(session, click), { code: 'desktop_outcome_unknown' });
  assert.equal((await host.stop()).phase, 'idle');
});
