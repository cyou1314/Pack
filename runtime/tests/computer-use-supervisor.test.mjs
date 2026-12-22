import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdtempSync, realpathSync, rmSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { acquireDesktopLease } from '../computer-use/desktop-lease.mjs';
import { ComputerUseDriver } from '../computer-use/driver.mjs';
import { DesktopSupervisor } from '../computer-use/supervisor.mjs';

const bootId = '741593f0-98c7-44ea-bd14-c6d949e655ad';
const nextBoot = '741593f0-98c7-44ea-bd14-c6d949e655ae';
const generation = 'a'.repeat(32);
const appId = 'com.example.Fixture';
const allowedTarget = { appId, windowId: 'fixture', instanceId: 'test-1' };
const request = { action: 'click', target: allowedTarget.windowId, parameters: { x: 5, y: 6 } };
const grant = { profileId: 'f178af32-985e-4ca5-947a-89cc4aab21fa', taskId: 17,
  member: 'agent-a', allowedTarget, allowedActions: ['click'],
  durationMs: 2500, maxActions: 5 };
const proof = { held: true, verified: true, fenced: true,
  task_id: grant.taskId, holder: grant.member, generation };
const hub = { acquire: async () => proof, verify: async () => proof, release: async () => {} };

function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}

function leaseFixture(t) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'pack-desktop-test-')));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  return { root, leaseFactory: id => acquireDesktopLease(id, { root, getBootId: () => bootId }) };
}

function fixture(t, overrides = {}, options = {}) {
  const driver = new ComputerUseDriver({ kind: 'simulated', capabilities: ['click'],
    health: async () => true, start: async () => {},
    resolveTarget: async () => ({ ...allowedTarget, width: 50, height: 50 }),
    click: async () => true, stop: async () => ({ quiescent: true }), ...overrides });
  const { leaseFactory } = leaseFixture(t);
  const settings = { driver, leaseFactory, ...options };
  const supervisor = new DesktopSupervisor(settings);
  t.after(() => supervisor.stop());
  return { supervisor, settings };
}

test('another Runtime process cannot acquire an active lease or take over after a crash', { timeout: 5000 }, async t => {
  const { root, leaseFactory } = leaseFixture(t);
  const moduleURL = new URL('../computer-use/desktop-lease.mjs', import.meta.url).href;
  const child = spawn(process.execPath, ['--input-type=module', '-e', `
    import { randomUUID } from 'node:crypto';
    import { acquireDesktopLease } from ${JSON.stringify(moduleURL)};
    acquireDesktopLease(randomUUID(), { root: process.argv[1], getBootId: () => process.argv[2] });
    process.stdout.write('ready');
    setInterval(() => {}, 1000);
  `, root, bootId], { stdio: ['ignore', 'pipe', 'ignore'] });
  t.after(() => { if (child.exitCode === null && child.signalCode === null) child.kill('SIGKILL'); });
  const exited = once(child, 'exit');
  const ready = await Promise.race([once(child.stdout, 'data'), exited]);
  assert.equal(String(ready[0]), 'ready');
  assert.throws(() => leaseFactory(randomUUID()), { code: 'desktop_lease_held' });
  child.kill('SIGKILL');
  await exited;
  assert.throws(() => leaseFactory(randomUUID()), { code: 'desktop_lease_held' });
  const restarted = acquireDesktopLease(randomUUID(), { root, getBootId: () => nextBoot });
  restarted.assertHeld();
  restarted.release();
  assert.throws(() => leaseFactory(randomUUID()), { code: 'desktop_lease_held' });
});

test('a symlink at the fixed lock location is rejected and preserved', t => {
  const { root, leaseFactory } = leaseFixture(t);
  symlinkSync('/dev/null', join(root, `desktop-${bootId}.lock`));
  assert.throws(() => leaseFactory(randomUUID()), { code: 'desktop_lease_unavailable' });
});

test('cross-instance competition; fresh authorized session after quiescent release', async t => {
  const { supervisor, settings } = fixture(t);
  const other = new DesktopSupervisor(settings);
  t.after(() => other.stop());
  const session = await supervisor.start(grant, hub);
  await assert.rejects(other.start({ ...grant, taskId: 18 }, hub), { code: 'desktop_lease_held' });
  await assert.rejects(supervisor.execute({}, request), { code: 'session_inactive' });
  assert.deepEqual(await supervisor.execute(session, request), { applied: true });
  assert.equal((await supervisor.stop()).phase, 'idle');
  await other.start(grant, hub);
  await assert.rejects(other.execute(session, request), { code: 'session_inactive' });
  assert.equal((await other.stop()).phase, 'idle');
});

test('stop during Hub operation verification rejects the proof and prevents dispatch', async t => {
  const verifying = deferred();
  const response = deferred();
  let verifies = 0;
  let calls = 0;
  const { supervisor } = fixture(t, { click: async () => { calls++; } });
  const session = await supervisor.start(grant, { ...hub, verify: async () => {
    if (++verifies === 1) return proof;
    verifying.resolve();
    return response.promise;
  } });
  const operation = supervisor.execute(session, request);
  await verifying.promise;
  const stopped = supervisor.stop();
  response.resolve(proof);
  await assert.rejects(operation, { code: 'hub_authorization_lost' });
  assert.equal((await stopped).phase, 'idle');
  assert.equal(calls, 0);
});

test('in-flight operation drains; uncertain stop prevents another session until confirmed', async t => {
  const operating = deferred();
  const result = deferred();
  let confirmed = false;
  const { supervisor, settings } = fixture(t, {
    click: async request => {
      request.assertCurrent();
      operating.resolve(request);
      return result.promise;
    },
    stop: async () => ({ quiescent: confirmed }),
  });
  const session = await supervisor.start(grant, hub);
  const pending = supervisor.execute(session, request);
  const dispatched = await operating.promise;
  const stopped = supervisor.stop();
  assert.equal(dispatched.signal.aborted, true);
  await assert.rejects(pending, { code: 'desktop_outcome_unknown' });
  assert.equal((await stopped).phase, 'recovery_required');
  assert.throws(dispatched.assertCurrent, { code: 'session_inactive' });
  await assert.rejects(new DesktopSupervisor(settings).start(grant, hub), { code: 'desktop_lease_held' });
  result.resolve('late sensitive result');
  confirmed = true;
  assert.equal((await supervisor.confirmRecovery()).phase, 'idle');
});
