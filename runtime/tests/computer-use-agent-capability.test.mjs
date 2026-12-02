import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, realpathSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { acquireDesktopLease } from '../computer-use/desktop-lease.mjs';
import { createAgentDesktopCapability } from '../computer-use/agent-capability.mjs';
import { createSimulatedComputerUseDriver, simulatedDesktopTarget } from '../computer-use/simulated-driver.mjs';
import { DesktopSupervisor } from '../computer-use/supervisor.mjs';

const profileId = 'ea084cd7-4154-4177-80bc-8cff0f8e08c1';
const member = 'synthetic-agent';
const taskId = 19;
const bootId = 'b79ca437-2219-4148-9205-d9c3d8cef070';
const claimToken = 'test_claim_token';
const task = { profileId, taskId, requiresDesktop: true };
const makeGrant = () => ({ profileId, taskId, member, claimToken,
  allowedTarget: { ...simulatedDesktopTarget }, allowedActions: ['readAX'],
  maxActions: 4, durationMs: 5000 });

function setup(t, mode = 'officialAPI') {
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'pack-desktop-broker-')));
  const host = new DesktopSupervisor({ driver: createSimulatedComputerUseDriver(),
    leaseFactory: id => acquireDesktopLease(id, { root, getBootId: () => bootId }) });
  t.after(async () => {
    await host.stop();
    rmSync(root, { recursive: true, force: true });
  });
  const calls = [];
  let resolutionCount = 0, acquisitions = 0;
  const local = {
    declaration: { profileId: profileId.toUpperCase(), mode,
      providerSupportsComputerUse: true, profileDeclaresComputerUse: true },
    member, taskId, claimToken,
    async callHub(method, args, { signal }) {
      assert.equal(signal.aborted, false);
      calls.push([method, args]);
      if (method === 'desktop_acquire') acquisitions++;
      return { held: true, verified: true, fenced: true, task_id: taskId, holder: member,
        generation: String(acquisitions).repeat(32) };
    },
  };
  const broker = createAgentDesktopCapability({ supervisor: host,
    resolveBinding: async identity => {
      resolutionCount++;
      assert.deepEqual(identity, { profileId, taskId });
      return local;
    } });
  return { broker, calls, local, resolutions: () => resolutionCount };
}

test('headless tasks never resolve a desktop binding or call Hub desktop tools', async t => {
  const { broker, calls, resolutions } = setup(t);
  assert.equal(await broker.start({ task: { ...task, requiresDesktop: false } }), null);
  assert.equal(resolutions(), 0);
  assert.deepEqual(calls, []);
});

test('capability declarations alone cannot authorize a task, stale claim, or other profile', async t => {
  const { broker, calls, local } = setup(t);
  await assert.rejects(broker.start({ task }), { code: 'desktop_owner_grant_required' });
  local.declaration.profileDeclaresComputerUse = false;
  await assert.rejects(broker.start({ task, ownerGrant: makeGrant() }), { code: 'desktop_capability_unavailable' });
  local.declaration.profileDeclaresComputerUse = true;
  await assert.rejects(broker.start({ task, ownerGrant: { ...makeGrant(), member: 'other-member' } }),
    { code: 'desktop_binding_mismatch' });
  local.declaration.profileId = bootId;
  await assert.rejects(broker.start({ task, ownerGrant: makeGrant() }), { code: 'desktop_binding_mismatch' });
  local.declaration.profileId = profileId;
  local.claimToken = 'new_claim_for_same_task';
  await assert.rejects(broker.start({ task, ownerGrant: makeGrant() }), { code: 'desktop_binding_mismatch' });
  local.claimToken = claimToken;
  local.callHub = async () => ({ held: false, verified: false });
  await assert.rejects(broker.start({ task, ownerGrant: makeGrant() }), { code: 'hub_authorization_lost' });
  assert.deepEqual(calls, []);
});

test('owner stop signal during binding resolution prevents a late desktop acquisition', async t => {
  const controller = new AbortController();
  const { broker, calls } = setup(t);
  const opening = broker.start({ task, ownerGrant: makeGrant(), signal: controller.signal });
  controller.abort();
  await assert.rejects(opening, { code: 'session_inactive' });
  assert.deepEqual(calls, []);
});

for (const mode of ['nativeAccount', 'officialAPI']) {
  test(`${mode} has a local-only, task-scoped capability handle`, async t => {
    const { broker, calls } = setup(t, mode);
    const selector = { target: 'pack-fixture-window', action: 'readAX' };
    const ownerGrant = makeGrant();
    const first = await broker.start({ task, ownerGrant });
    assert.deepEqual(Object.keys(first), ['run', 'stop']);
    assert.equal((await first.run(selector)).label, 'Fixture ready');
    await first.stop();
    await assert.rejects(broker.start({ task, ownerGrant }), { code: 'desktop_owner_grant_required' });
    const next = await broker.start({ task, ownerGrant: makeGrant() });
    await assert.rejects(first.stop(), { code: 'session_inactive' });
    await assert.rejects(first.run(selector), { code: 'session_inactive' });
    assert.equal((await next.run(selector)).label, 'Fixture ready');
    await next.stop();
    const acquired = calls.filter(([method]) => method === 'desktop_acquire');
    assert.deepEqual(acquired.map(([, args]) => args), Array(2).fill({ task_id: taskId,
      claim_token: claimToken, fenced: true }));
    assert.deepEqual(calls.filter(([method]) => method === 'desktop_release').map(([, args]) => args.generation),
      ['1'.repeat(32), '2'.repeat(32)]);
    assert.ok(calls.every(([method, args]) => ['desktop_acquire', 'desktop_status', 'desktop_release'].includes(method)
      && Object.keys(args).every(key => ['task_id', 'claim_token', 'fenced', 'generation'].includes(key))));
  });
}

test('the owner scope is frozen before asynchronous claim resolution', async t => {
  const { broker } = setup(t);
  const ownerGrant = makeGrant();
  const opening = broker.start({ task, ownerGrant });
  ownerGrant.allowedTarget.windowId = 'substituted-window';
  ownerGrant.allowedActions[0] = 'click';
  const session = await opening;
  await assert.rejects(session.run({ action: 'readAX', target: 'substituted-window' }),
    { code: 'scope_denied' });
  assert.equal((await session.run({ action: 'readAX', target: simulatedDesktopTarget.windowId })).role, 'window');
});
