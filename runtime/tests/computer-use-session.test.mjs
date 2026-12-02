import { test } from 'node:test';
import assert from 'node:assert/strict';
import { DesktopSessionPolicy } from '../computer-use/session-policy.mjs';

const identity = Object.freeze({
  profileId: 'f178af32-985e-4ca5-947a-89cc4aab21fa', taskId: 17, member: 'agent-a'
});
const target = { appId: 'com.example.Fixture', windowId: 'window-1', instanceId: 'instance-1' };
const grant = () => ({ ...identity, allowedTarget: { ...target },
  allowedActions: ['readAX'], durationMs: 1000, maxActions: 2 });
const request = () => ({ ...identity, ...target, action: 'readAX' });
const rejects = (fn, code) => assert.throws(fn, { code });

test('default deny, malformed or broad grants rejected', () => {
  const policy = new DesktopSessionPolicy();
  rejects(() => policy.begin({}, request()), 'session_inactive');
  for (const override of [{ allowedTarget: { ...target, appId: '*' } }, { allowedActions: ['runScript'] },
    { durationMs: 300001 }, { maxActions: 0 }, { profileId: 'invalid' },
    { taskId: 0 }, { allowedTarget: undefined }, { allowedActions: ['readAX', 'readAX'] }]) {
    rejects(() => policy.open({ ...grant(), ...override }), 'invalid_grant');
  }
  assert.equal(policy.status().phase, 'idle');
});

test('scopes are copied; exact identity, window instance and action required', () => {
  const policy = new DesktopSessionPolicy();
  const g = grant();
  const session = policy.open(g);
  g.allowedTarget.appId = 'com.example.Other';
  g.allowedTarget.windowId = 'other-window';
  g.allowedTarget.instanceId = 'other-instance';
  g.allowedActions.push('click');
  rejects(() => policy.begin({}, request()), 'session_inactive');
  for (const override of [{ taskId: 18 }, { member: 'agent-b' },
    { profileId: '00000000-0000-0000-0000-000000000000' }]) {
    rejects(() => policy.begin(session, { ...request(), ...override }), 'binding_mismatch');
  }
  rejects(() => policy.begin(session, { ...request(), action: 'click' }), 'scope_denied');
  for (const override of [{ appId: 'com.example.Other' }, { windowId: 'other-window' },
    { instanceId: 'other-instance' }]) {
    rejects(() => policy.begin(session, { ...request(), ...override }), 'scope_denied');
  }
  const { ticket } = policy.begin(session, request());
  policy.finish(ticket);
  assert.equal(policy.status().remainingActions, 1);
});

test('single active session and one operation; stale tickets cannot finish', () => {
  const policy = new DesktopSessionPolicy();
  const session = policy.open(grant());
  rejects(() => policy.open(grant()), 'desktop_busy');
  const first = policy.begin(session, request());
  rejects(() => policy.begin(session, request()), 'operation_busy');
  rejects(() => policy.finish({}), 'stale_ticket');
  policy.finish(first.ticket);
  const second = policy.begin(session, request());
  rejects(() => policy.finish(first.ticket), 'stale_ticket');
  policy.finish(second.ticket);
  assert.equal(policy.status().phase, 'idle');
  rejects(() => policy.begin(session, request()), 'session_inactive');
});

test('stop aborts current operation but retains exclusive access while draining', () => {
  const policy = new DesktopSessionPolicy();
  const session = policy.open(grant());
  const first = policy.begin(session, request());
  policy.stop();
  assert.equal(first.signal.aborted, true);
  assert.equal(policy.status().phase, 'draining');
  rejects(() => policy.open(grant()), 'desktop_busy');
  rejects(() => policy.begin(session, request()), 'session_inactive');
  policy.finish(first.ticket);
  const next = policy.open(grant());
  rejects(() => policy.begin(session, request()), 'session_inactive');
  assert.notEqual(next, session);
});

test('expiry denies idle work and drains in-flight work at a policy check', () => {
  let now = 0;
  const policy = new DesktopSessionPolicy({ now: () => now });
  const session = policy.open(grant());
  now = 1000;
  rejects(() => policy.begin(session, request()), 'session_inactive');
  const next = policy.open(grant());
  const first = policy.begin(next, request());
  assert.equal(first.remainingMs, 1000);
  now = 2000;
  assert.equal(policy.status().phase, 'draining');
  assert.equal(first.signal.aborted, true);
  rejects(() => policy.open(grant()), 'desktop_busy');
  policy.finish(first.ticket);
  assert.equal(policy.status().phase, 'idle');
});

test('stop with no operation invalidates grant; status is metadata only', () => {
  const policy = new DesktopSessionPolicy();
  const session = policy.open(grant());
  assert.deepEqual(policy.status(), { phase: 'active', inFlight: false, remainingActions: 2 });
  policy.stop();
  policy.stop();
  rejects(() => policy.begin(session, request()), 'session_inactive');
  assert.equal(policy.status().phase, 'idle');
});

test('explicit write scope does not implicitly authorize observation or another action', () => {
  const policy = new DesktopSessionPolicy();
  const session = policy.open({ ...grant(), allowedActions: ['click'] });
  rejects(() => policy.begin(session, request()), 'scope_denied');
  const operation = policy.begin(session, { ...request(), action: 'click' });
  policy.finish(operation.ticket);
  rejects(() => policy.begin(session, { ...request(), action: 'typeText' }), 'scope_denied');
});

test('sparse action scopes and partial window identities are rejected', () => {
  const policy = new DesktopSessionPolicy();
  for (const key of Object.keys(target)) {
    const allowedTarget = { ...target };
    delete allowedTarget[key];
    rejects(() => policy.open({ ...grant(), allowedTarget }), 'invalid_grant');
  }
  rejects(() => policy.open({ ...grant(), allowedActions: new Array(1) }), 'invalid_grant');
});

test('deadline crossed during begin never reserves or returns an operation', () => {
  const ticks = [0, 999, 1000];
  const policy = new DesktopSessionPolicy({ now: () => ticks.shift() });
  const session = policy.open(grant());
  rejects(() => policy.begin(session, request()), 'session_inactive');
  assert.equal(policy.status().phase, 'idle');
});
