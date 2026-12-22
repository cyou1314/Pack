import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdtempSync, realpathSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createInterface } from 'node:readline';
const script = fileURLToPath(new URL('../computer-use/app-fixture.mjs', import.meta.url));

function fixture(t, root) {
  const child = spawn(process.execPath, [script, '--fixture-root', root],
    { stdio: ['pipe', 'pipe', 'ignore'] });
  const events = [];
  const lines = createInterface({ input: child.stdout });
  let notify;
  let closed = false;
  lines.on('line', line => {
    events.push(JSON.parse(line));
    notify?.();
  });
  const exit = new Promise(resolve => child.once('close', (code, signal) => {
    closed = true;
    notify?.();
    resolve({ code, signal });
  }));
  t.after(async () => {
    if (!closed) { child.stdin.end(); await exit; }
  });
  async function wait(predicate) {
    const deadline = Date.now() + 5000;
    while (!events.some(predicate)) {
      if (closed || Date.now() >= deadline) throw Error('fixture_state_missing');
      await new Promise(resolve => {
        const timer = setTimeout(() => { notify = null; resolve(); }, 50);
        notify = () => { clearTimeout(timer); notify = null; resolve(); };
      });
    }
    return events.find(predicate);
  }
  return { events, send: command => child.stdin.write(command + '\n'), wait, exit };
}
const phase = value => event => event.phase === value;
function rootFor(t) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'pack-app-fixture-')));
  // Cleanup after every child teardown; individual tests await exit.
  t.after(() => rmSync(root, { recursive: true, force: true }));
  return root;
}

test('App protocol requires approval and exposes metadata-only observation and stop', async t => {
  const f = fixture(t, rootFor(t));
  await f.wait(phase('awaiting_authorization'));
  f.send('observe'); // ignored until approved
  f.send('authorize');
  await f.wait(phase('active'));
  assert.equal(f.events.some(e => e.observed), false);
  f.send('observe');
  await f.wait(e => e.observed && !e.inFlight);
  f.send('stop');
  f.send('observe');
  await f.wait(phase('draining'));
  await f.wait(phase('idle'));
  assert.deepEqual(await f.exit, { code: 0, signal: null });
  assert.ok(f.events.every(e => Object.keys(e).sort().join(',') === 'inFlight,observed,phase'));
  const drained = f.events.findIndex(phase('draining'));
  assert.equal(f.events.slice(drained).some(phase('active')), false);
});

test('owner decline exits without ever opening a session', async t => {
  const f = fixture(t, rootFor(t));
  await f.wait(phase('awaiting_authorization'));
  f.send('stop');
  await f.wait(phase('idle'));
  assert.equal((await f.exit).code, 0);
  assert.equal(f.events.some(phase('active')), false);
});

test('stop during startup invalidates approval and never admits a late operation', async t => {
  const f = fixture(t, rootFor(t));
  await f.wait(phase('awaiting_authorization'));
  f.send('authorize\nstop\nobserve');
  await f.wait(phase('idle'));
  assert.equal((await f.exit).code, 0);
  assert.equal(f.events.some(phase('active')), false);
  assert.equal(f.events.some(e => e.observed), false);
});

test('two fixture processes cannot concurrently hold the same local lease', async t => {
  const root = rootFor(t);
  const first = fixture(t, root);
  await first.wait(phase('awaiting_authorization'));
  first.send('authorize');
  await first.wait(phase('active'));
  const second = fixture(t, root);
  await second.wait(phase('awaiting_authorization'));
  second.send('authorize');
  await second.wait(phase('recovery_required'));
  assert.equal((await second.exit).code, 1);
  assert.equal(second.events.some(phase('active')), false);
  first.send('stop');
  await first.wait(phase('idle'));
  assert.equal((await first.exit).code, 0);
});
