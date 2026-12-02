// Explicit developer-only stdio fixture. No real desktop, account, network or
// provider credentials. The parent is the trusted local App, never an Agent.
import { randomBytes } from 'node:crypto';
import { lstatSync, realpathSync } from 'node:fs';
import { acquireDesktopLease } from './desktop-lease.mjs';
import { createAgentDesktopCapability } from './agent-capability.mjs';
import { createSimulatedComputerUseDriver, simulatedDesktopTarget } from './simulated-driver.mjs';
import { DesktopSupervisor } from './supervisor.mjs';
import { createDesktopHubTransport } from './hub-transport.mjs';

const root = process.argv[3];
const authenticated = process.argv[2] === '--authenticated-fixture-root';
if (process.argv.length !== 4 || (!authenticated && process.argv[2] !== '--fixture-root') ||
    typeof root !== 'string' || !root.startsWith('/')) {
  process.exitCode = 2;
} else {
  await run(root);
}

async function run(root) {
  let profileId = 'ea084cd7-4154-4177-80bc-8cff0f8e08c1';
  let taskId = 19, member = 'synthetic-agent';
  let claimToken = 'synthetic_fixture_claim', mode = 'officialAPI';
  let authenticatedCall;
  const host = new DesktopSupervisor({ driver: createSimulatedComputerUseDriver(),
    leaseFactory: id => {
      // Foundation and Node may spell macOS temporary paths differently
      // (/var versus /private/var). Only this dedicated fixture accepts the
      // trusted path spelling; never follow a symlink at the lock directory.
      if (!lstatSync(root).isDirectory()) throw Error('fixture_root_invalid');
      return acquireDesktopLease(id, { root: realpathSync(root) });
    } });
  let generation = null;
  const broker = createAgentDesktopCapability({ supervisor: host,
    resolveBinding: async () => ({ declaration: { profileId, mode,
      providerSupportsComputerUse: true, profileDeclaresComputerUse: true },
      taskId, member, claimToken,
      async callHub(method, args, { signal }) {
        signal.throwIfAborted();
        if (authenticated) {
          if (!authenticatedCall) throw Error('fixture_binding_mismatch');
          return authenticatedCall(method, args, { signal });
        }
        if (args.task_id !== taskId || args.claim_token !== claimToken)
          throw Error('fixture_binding_mismatch');
        if (method === 'desktop_acquire' && args.fenced === true && !generation) {
          generation = randomBytes(16).toString('hex');
        } else if (!generation || args.generation !== generation) {
          throw Error('fixture_binding_mismatch');
        }
        const proof = { held: true, verified: true, fenced: true,
          task_id: taskId, holder: member, generation };
        if (method === 'desktop_release') {
          generation = null;
          return { held: false, released: true, was_task_id: taskId };
        }
        if (method !== 'desktop_acquire' && method !== 'desktop_status')
          throw Error('fixture_method_denied');
        return proof;
      },
    }),
  });
  const controller = new AbortController();
  let phase = 'awaiting_authorization', opening, handle, stopping;
  let authorized = false, stopped = false, done = false, observed = false;
  let inFlight = false, parentGone = false, buffer = '', last = '', reason;
  let timer;
  const publish = () => {
    const event = JSON.stringify({ phase, inFlight, observed, ...(reason ? { reason } : {}) });
    if (event !== last && !parentGone) {
      last = event;
      process.stdout.write(event + '\n');
    }
  };
  function finish(next) {
    if (done) return;
    done = true;
    phase = next;
    inFlight = false;
    clearInterval(timer);
    publish();
    process.exitCode = next === 'idle' ? 0 : 1;
    process.stdin.destroy();
  }
  function reflect() {
    if (done || !authorized || opening || stopping) return;
    const s = host.status();
    if (s.phase === 'idle') { finish('idle'); return; }
    phase = s.phase;
    inFlight = s.inFlight;
    if (phase === 'draining' || phase === 'recovery_required') {
      stopped = true;
      controller.abort();
    }
    publish();
  }
  function authorize() {
    if (authorized || stopped || done) return;
    if (authenticated && !authenticatedCall) { stop(); return; }
    authorized = true;
    const grant = Object.freeze({ profileId, taskId, member,
      claimToken, allowedTarget: simulatedDesktopTarget, allowedActions: ['readAX'],
      durationMs: 30000, maxActions: 4 });
    phase = 'starting';
    publish();
    opening = broker.start({ task: { profileId, taskId, requiresDesktop: true },
      ownerGrant: grant, signal: controller.signal });
    opening.then(value => {
      handle = value;
      opening = null;
      if (!stopped && !done) reflect();
    }, error => {
      opening = null;
      if (!stopped && !done) {
        // Fixed diagnostic codes only. Never send raw errors or credentials.
        const allowed = ['desktop_lease_held', 'desktop_lease_unavailable',
          'desktop_lease_lost', 'hub_authorization_lost', 'desktop_driver_failed',
          'session_inactive', 'recovery_required'];
        reason = allowed.includes(error?.code) ? error.code : 'fixture_start_failed';
        // A failed acquisition is not a successful authorization; never retry.
        stopped = true;
        if (host.status().phase === 'recovery_required') {
          phase = 'recovery_required'; publish();
        } else {
          finish('recovery_required');
        }
      }
    });
  }
  function stop(recover = false) {
    if (done || stopping) return;
    if (recover && host.status().phase !== 'recovery_required') return;
    stopped = true;
    phase = 'draining';
    controller.abort();
    publish();
    const pending = opening;
    stopping = (async () => {
      // Abort reaches the supervisor before awaiting any pending start.
      await (recover ? host.confirmRecovery() : host.stop());
      if (pending) await pending.catch(() => {});
      const s = await host.stop();
      if (s.phase === 'idle') finish('idle');
      else {
        phase = 'recovery_required';
        inFlight = s.inFlight;
        publish();
        if (parentGone) finish('recovery_required');
      }
    })().catch(() => {
      phase = 'recovery_required'; publish();
      if (parentGone) finish('recovery_required');
    }).finally(() => { stopping = null; });
  }
  async function observe() {
    if (done || stopped || phase !== 'active' || !handle || inFlight) return;
    inFlight = true;
    publish();
    try {
      // No result payload may leave the child; only a boolean fixture receipt.
      await handle.run({ action: 'readAX', target: simulatedDesktopTarget.windowId });
      if (!stopped) observed = true;
    } catch {
      stop();
    } finally {
      inFlight = false;
      publish();
      reflect();
    }
  }
  function dispatch(line) {
    if (done) return;
    if (line === 'authorize' && !authenticated) authorize();
    else if (authenticated && line.startsWith('authorize_hub ') && !authorized && !stopped) {
      try {
        const wire = JSON.parse(line.slice('authorize_hub '.length));
        if (!wire || Object.keys(wire).sort().join(',') !==
            'claimToken,hubURL,member,memberToken,mode,profileId,taskId' ||
            wire.hubURL !== 'http://127.0.0.1:8794/mcp' ||
            wire.mode !== 'officialAPI' ||
            typeof wire.profileId !== 'string' ||
            !/^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(wire.profileId) ||
            typeof wire.member !== 'string' || !/^[A-Za-z0-9_-]{1,128}$/.test(wire.member))
          throw Error('fixture_binding_mismatch');
        authenticatedCall = createDesktopHubTransport(wire);
        ({ profileId, taskId, member, claimToken, mode } = wire);
        authorize();
      } catch { stop(); }
    }
    else if (line === 'observe') void observe();
    else if (line === 'stop') stop();
    else if (line === 'recover' && phase === 'recovery_required') stop(true);
    else stop(); // Unknown or out-of-scope command: fail closed.
  }
  const parentClosed = () => { parentGone = true; stop(); };
  process.stdout.on('error', parentClosed);
  process.stdin.on('error', parentClosed);
  process.stdin.on('end', parentClosed);
  process.stdin.on('data', chunk => {
    // Authenticated mode accepts one bounded credential envelope on this
    // private pipe. It is never echoed, persisted or forwarded to a provider.
    buffer += chunk.toString('utf8');
    if (Buffer.byteLength(buffer) > (authenticated ? 4096 : 256)) { buffer = ''; stop(); return; }
    for (let i; (i = buffer.indexOf('\n')) >= 0;) {
      const line = buffer.slice(0, i);
      buffer = buffer.slice(i + 1);
      dispatch(line);
    }
  });
  process.once('SIGTERM', () => stop());
  process.once('SIGINT', () => stop());
  timer = setInterval(reflect, 100);
  publish();
}
