import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { cpSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

// The real bridge loop, under the existing harness. In the recovery scenario
// the first paid create is processed by the provider and then the answer is
// lost; the bridge must retry it under the same idempotency key and finish
// the task. The harness fails the run if the key changes between the two
// creates, if a third create appears, or if the task completes without the
// retry. Nothing here reaches the network, an account or a payment: the
// bridge runs in a throwaway directory with a fake member token and a fake
// key, and the harness answers every request in-process.

const here = path.dirname(fileURLToPath(import.meta.url));
const bridgeDir = path.resolve(here, '..');
const runtimeDir = path.resolve(bridgeDir, '..');

function sandbox() {
  const root = mkdtempSync(path.join(tmpdir(), 'pack-bridge-recovery-'));
  const dir = path.join(root, 'muse4ai-bridge');
  mkdirSync(path.join(dir, 'tests'), { recursive: true });
  cpSync(path.join(runtimeDir, 'runtime-helpers.mjs'), path.join(root, 'runtime-helpers.mjs'));
  cpSync(path.join(runtimeDir, 'room-team-contract.mjs'), path.join(root, 'room-team-contract.mjs'));
  cpSync(path.join(bridgeDir, 'bridge.mjs'), path.join(dir, 'bridge.mjs'));
  cpSync(path.join(bridgeDir, 'pack-contracts.mjs'), path.join(dir, 'pack-contracts.mjs'));
  cpSync(path.join(here, 'mock.mjs'), path.join(dir, 'tests', 'mock.mjs'));
  writeFileSync(path.join(root, 'config.json'), JSON.stringify({ memberName: 'absent', memberToken: 'fake-token' }));
  writeFileSync(path.join(dir, '.api-key'), 'msk_' + '0'.repeat(24));
  return { root, dir };
}

function runBridge(dir, scenario) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [
      '--import', pathToFileURL(path.join(dir, 'tests', 'mock.mjs')).href,
      path.join(dir, 'bridge.mjs'),
    ], {
      cwd: dir,
      // No inherited PACK_MUSE_API_URL or PACK_RUNTIME_CONFIG: the defaults are the ones under test.
      env: { PATH: process.env.PATH ?? '', HOME: process.env.HOME ?? '', SCENARIO: scenario },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let out = '';
    child.stdout.on('data', chunk => { out += chunk; });
    child.stderr.on('data', chunk => { out += chunk; });
    const kill = setTimeout(() => child.kill('SIGKILL'), 30000);
    child.on('error', e => { clearTimeout(kill); reject(e); });
    child.on('close', code => { clearTimeout(kill); resolve({ code, out }); });
  });
}

test('the bridge retries a lost paid create under the same key and finishes the task', { timeout: 60000 }, async () => {
  const { root, dir } = sandbox();
  try {
    const { code, out } = await runBridge(dir, 'recovery');
    assert.equal(code, 0, out);
    assert.ok(!out.includes('MOCK_FAIL'), out);
    assert.ok(out.includes('MOCK_PASS recovery exact completion and eligible task'), out);
    assert.ok(out.includes('retry after error'), 'the lost create must be retried');
    const submitted = out.split('\n').filter(line => line.includes('task 9876 submitted to Muse4AI')).length;
    assert.equal(submitted, 1, 'exactly one create may be answered');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
