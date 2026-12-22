import { test } from 'node:test';
import assert from 'node:assert/strict';
import { ComputerUseDriver, prepareDesktopOperation } from '../computer-use/driver.mjs';

const target = { appId: 'com.example.Fixture', windowId: 'window-1',
  instanceId: 'process-instance-1', width: 20, height: 20 };
const backend = {
  kind: 'simulated', capabilities: ['readAX', 'captureWindow', 'click', 'pressKey', 'typeText'],
  health: async () => true, start: async () => {},
  resolveTarget: async () => target, stop: async () => ({ quiescent: true }),
  readAX: async () => ({ role: 'window', label: 'fixture', value: 'unrequested private value',
    children: [{ role: 'button', label: 'submit', children: [] }] }),
  captureWindow: async () => ({ width: 2, height: 1, rgba: new Uint8Array(8) }),
  click: async () => {}, pressKey: async () => {}, typeText: async () => {},
};

function request(action, parameters) {
  return { action, parameters, target, signal: new AbortController().signal, assertCurrent() {} };
}

test('the driver declares observation and state changes separately; real adapters are disabled', () => {
  const driver = new ComputerUseDriver(backend);
  assert.deepEqual(driver.capabilities(), { observe: ['readAX', 'captureWindow'],
    change: ['click', 'typeText', 'pressKey'] });
  assert.throws(() => new ComputerUseDriver({ ...backend, kind: 'macOS' }),
    { code: 'desktop_driver_disabled' });
});

test('driver admits only bounded named operations and input shapes', () => {
  for (const [action, selector, parameters] of [
    ['runShell', 'window-1', {}],
    ['click', { appId: target.appId }, { x: 0, y: 0 }],
    ['click', 'window-1', { x: -1, y: 5 }],
    ['click', 'window-1', { x: 1, y: 2, button: 'right' }],
    ['typeText', 'window-1', { text: 'line\nreturn' }],
    ['typeText', 'window-1', { text: '雪'.repeat(2000) }],
    ['pressKey', 'window-1', { key: 'Cmd+Space' }],
    ['readAX', 'window-1', { includeSecretValues: true }],
  ]) {
    assert.throws(() => prepareDesktopOperation(action, selector, parameters),
      { code: 'invalid_desktop_operation' });
  }
  assert.deepEqual(prepareDesktopOperation('typeText', 'window-1', { text: '合成测试' }),
    { text: '合成测试' });
});

test('wrong window or process instance, out-of-window click and revoked guard prevent effects', async () => {
  let calls = 0;
  let actual = { ...target, windowId: 'other' };
  const driver = new ComputerUseDriver({ ...backend, resolveTarget: async () => actual,
    click: async () => { calls++; } });
  const signal = new AbortController().signal;
  assert.equal(await driver.resolveTarget(target.windowId, { signal }), null);
  actual = { ...target, instanceId: 'replaced' };
  await assert.rejects(driver.execute(request('click', { x: 3, y: 4 })),
    { code: 'desktop_target_changed' });
  actual = target;
  await assert.rejects(driver.execute(request('click', { x: target.width, y: 4 })),
    { code: 'desktop_target_changed' });
  const revoked = { ...request('click', { x: 3, y: 4 }),
    assertCurrent() { throw Error('revoked'); } };
  await assert.rejects(driver.execute(revoked), { message: 'revoked' });
  assert.equal(calls, 0);
});

test('AX fields and size are bounded; window pixels bypass filesystem and are copied', async () => {
  const rgba = new Uint8Array(8);
  const driver = new ComputerUseDriver({ ...backend,
    captureWindow: async () => ({ width: 2, height: 1, rgba }) });
  const ax = await driver.execute(request('readAX'));
  assert.deepEqual(ax, { role: 'window', label: 'fixture',
    children: [{ role: 'button', label: 'submit', children: [] }] });
  const capture = await driver.execute(request('captureWindow'));
  rgba[0] = 255;
  assert.equal(capture.rgba[0], 0);
  const circular = { role: 'fixture', children: [] };
  circular.children.push(circular);
  const overLimit = new ComputerUseDriver({ ...backend, readAX: async () => circular,
    captureWindow: async () => ({ width: 21, height: 1, rgba: new Uint8Array(84) }) });
  await assert.rejects(overLimit.execute(request('readAX')), { code: 'desktop_output_limit' });
  await assert.rejects(overLimit.execute(request('captureWindow')), { code: 'desktop_output_limit' });
});

test('a window replacement during observation suppresses the returned content', async () => {
  let actual = target;
  const driver = new ComputerUseDriver({ ...backend,
    resolveTarget: async () => actual,
    readAX: async () => {
      actual = { ...target, instanceId: 'new-instance' };
      return { role: 'window', label: 'private fixture text', children: [] };
    },
  });
  await assert.rejects(driver.execute(request('readAX')), { code: 'desktop_target_changed' });
});
