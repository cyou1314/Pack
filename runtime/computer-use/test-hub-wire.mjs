// Invoked only by hub/test_desktop_runtime_transport.py. Synthetic credentials
// enter through stdin, never arguments, environment or output.
import assert from 'node:assert/strict';
import { realpathSync } from 'node:fs';
import { createDesktopHubTransport } from './hub-transport.mjs';
import { createAgentDesktopCapability } from './agent-capability.mjs';
import { createSimulatedComputerUseDriver, simulatedDesktopTarget } from './simulated-driver.mjs';
import { acquireDesktopLease } from './desktop-lease.mjs';
import { DesktopSupervisor } from './supervisor.mjs';

async function run() {
  let input = '';
  for await (const chunk of process.stdin) {
    input += chunk.toString('utf8');
    if (Buffer.byteLength(input) > 4096) throw Error('invalid_fixture');
  }
  const { memberToken, taskId, claimToken, root, member, scenario } = JSON.parse(input);
  const profileId = 'ea084cd7-4154-4177-80bc-8cff0f8e08c1';
  const callHub = createDesktopHubTransport({ hubURL: 'http://127.0.0.1:8794/mcp',
    memberToken, taskId, claimToken, timeoutMs: 4000 });
  const host = new DesktopSupervisor({ driver: createSimulatedComputerUseDriver(),
    hubTimeoutMs: 4000, pollMs: 100, leaseFactory: id => acquireDesktopLease(id, { root: realpathSync(root) }) });
  const broker = createAgentDesktopCapability({ supervisor: host,
    resolveBinding: async () => ({ declaration: { profileId, mode: 'officialAPI',
      providerSupportsComputerUse: true, profileDeclaresComputerUse: true }, taskId, member, claimToken, callHub }) });
  try {
    if (scenario === 'wrong_claim') {
      await assert.rejects(broker.start({ task: { profileId, taskId, requiresDesktop: true },
        ownerGrant: { profileId, taskId, member, claimToken, allowedTarget: simulatedDesktopTarget,
          allowedActions: ['readAX'], durationMs: 20000, maxActions: 2 } }),
        { code: 'hub_authorization_lost' });
      assert.equal(host.status().phase, 'idle');
      return;
    }
    const task = { profileId, taskId, requiresDesktop: true };
    assert.equal(await broker.start({ task: { ...task, requiresDesktop: false } }), null);
    const session = await broker.start({ task, ownerGrant: { profileId, taskId, member,
      claimToken, allowedTarget: simulatedDesktopTarget, allowedActions: ['readAX'],
      durationMs: 20000, maxActions: 2 } });
    assert.equal(host.status().phase, 'active');
    assert.equal((await session.run({ action: 'readAX', target: simulatedDesktopTarget.windowId })).role, 'window');
    await session.stop();
    assert.equal(host.status().phase, 'idle');
    await assert.rejects(session.run({ action: 'readAX', target: simulatedDesktopTarget.windowId }),
      { code: 'session_inactive' });
  } finally { await host.stop(); }
}

try { await run(); process.stdout.write('PASS desktop runtime transport\n'); }
catch { process.stderr.write('FAIL desktop runtime transport\n'); process.exitCode = 1; }
