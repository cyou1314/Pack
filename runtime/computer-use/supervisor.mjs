import { randomUUID } from 'node:crypto';
import { acquireDesktopLease } from './desktop-lease.mjs';
import { ComputerUseDriver, prepareDesktopOperation } from './driver.mjs';
import { DesktopHubSession } from './hub-session.mjs';
import { DesktopPolicyError, snapshotDesktopGrant } from './session-policy.mjs';

const deny = code => { throw new DesktopPolicyError(code); };

function waitFor(promise, signal, code) {
  let abort;
  return new Promise((resolve, reject) => {
    abort = () => reject(new DesktopPolicyError(code));
    // Observe late rejections even when the caller has already stopped waiting.
    Promise.resolve(promise).then(resolve, reject);
    if (signal.aborted) abort();
    else signal.addEventListener('abort', abort, { once: true });
  }).finally(() => signal.removeEventListener('abort', abort));
}

function boundedSignal(parent, ms) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), ms);
  const signal = parent ? AbortSignal.any([controller.signal, parent]) : controller.signal;
  return { signal, clear: () => clearTimeout(timer) };
}

// Trusted Runtime entry point. The driver and Hub client are supplied by Pack,
// never by an Agent. There is no default driver and no desktop IPC server.
export class DesktopSupervisor {
  #driver;
  #leaseFactory;
  #limits;
  #now;
  #state = null;

  constructor({ driver, leaseFactory = acquireDesktopLease, now = () => performance.now(),
    pollMs = 500, hubTimeoutMs = 2000, operationTimeoutMs = 10000, drainTimeoutMs = 5000 } = {}) {
    for (const [value, maximum] of [[pollMs, 2000], [hubTimeoutMs, 5000],
      [operationTimeoutMs, 30000], [drainTimeoutMs, 30000]]) {
      if (!Number.isSafeInteger(value) || value < 1 || value > maximum) deny('invalid_desktop_limits');
    }
    this.#driver = driver;
    this.#leaseFactory = leaseFactory;
    this.#now = now;
    this.#limits = { pollMs, hubTimeoutMs, operationTimeoutMs, drainTimeoutMs };
  }

  async start(grant, hub, { signal } = {}) {
    if (this.#state) deny(this.#state.phase === 'recovery_required' ? 'recovery_required' : 'desktop_busy');
    if (signal !== undefined && !(signal instanceof AbortSignal)) deny('invalid_grant');
    if (signal?.aborted) deny('session_inactive');
    if (!(this.#driver instanceof ComputerUseDriver)) deny('desktop_driver_disabled');
    if (typeof hub?.acquire !== 'function' || typeof hub.verify !== 'function' ||
        typeof hub.release !== 'function') deny('invalid_hub_binding');
    // Validate the grant before reserving anything. HubSession creates its own
    // policy below using the time remaining after Hub acquisition.
    const snapshot = snapshotDesktopGrant(grant);
    const session = Object.freeze({});
    const id = randomUUID();
    const identity = Object.freeze({ profileId: snapshot.profileId,
      taskId: snapshot.taskId, member: snapshot.member });
    const deadline = this.#now() + snapshot.durationMs;
    const state = {
      id, session, identity, allowedTarget: snapshot.allowedTarget, phase: 'starting', hub, deadline,
      controller: new AbortController(), driverCalls: new Set(), driverUsed: false,
      lease: this.#leaseFactory(id), generation: null, proof: null,
    };
    this.#state = state;
    state.ownerSignal = signal;
    state.ownerStop = () => this.#drain(state);
    signal?.addEventListener('abort', state.ownerStop, { once: true });
    state.expiry = setTimeout(() => this.#drain(state), snapshot.durationMs);
    if (signal?.aborted) this.#drain(state);
    try {
      const acquired = await this.#hubCall(state, 'acquire', { taskId: identity.taskId, fenced: true },
        state.controller.signal);
      this.#assertLive(state);
      if (acquired?.held !== true || acquired.fenced !== true || acquired.idempotent === true ||
          acquired.task_id !== identity.taskId || typeof acquired.generation !== 'string' ||
          !/^[a-f0-9]{32}$/.test(acquired.generation)) deny('hub_authorization_lost');
      state.generation = acquired.generation;
      state.proof = new DesktopHubSession({
        grant: { ...snapshot, durationMs: Math.max(1, Math.floor(deadline - this.#now())) },
        generation: state.generation, requireFence: true, now: this.#now,
        verificationTimeoutMs: this.#limits.hubTimeoutMs,
        verify: (binding, options) => state.hub.verify(binding, options),
      });
      await state.proof.revalidate();
      this.#assertLive(state);
      await this.#checkDriverHealth(state);
      this.#assertLive(state);
      state.driverUsed = true;
      const started = await this.#driverCall(state, 'start', Object.freeze({ sessionId: id,
        generation: state.generation, signal: state.controller.signal }), state.controller.signal);
      this.#assertLive(state);
      state.phase = 'active';
      if (started?.exited) {
        const exited = () => { if (state.phase === 'active') this.#drain(state); };
        Promise.resolve(started.exited).then(exited, exited);
      }
      this.#scheduleProof(state);
      return session;
    } catch (error) {
      await this.#drain(state);
      throw error;
    }
  }

  async execute(session, { action, target, parameters } = {}) {
    const state = this.#state;
    if (!state || state.session !== session || state.phase !== 'active') deny('session_inactive');
    if (state.operation) deny('operation_busy');
    this.#assertLive(state);
    const input = prepareDesktopOperation(action, target, parameters);
    if (target !== state.allowedTarget.windowId) deny('scope_denied');
    const { observe, change } = this.#driver.capabilities();
    if (!observe.includes(action) && !change.includes(action)) deny('scope_denied');
    const operation = { id: randomUUID(), deadline: this.#now() + this.#limits.operationTimeoutMs };
    state.operation = operation;
    const timer = setTimeout(() => this.#drain(state), this.#limits.operationTimeoutMs);
    let auth;
    try {
      const signal = state.controller.signal;
      const actual = await this.#driverCall(state, 'resolveTarget', target, signal);
      if (!actual) deny('target_unavailable');
      if (state.polling) await waitFor(state.polling, signal, 'session_inactive');
      this.#assertLive(state, operation);
      auth = await state.proof.begin({ ...state.identity, ...actual, action });
      const assertCurrent = () => {
        this.#assertLive(state, operation);
        if (auth.signal.aborted) deny('session_inactive');
      };
      assertCurrent();
      const result = await this.#driverCall(state, 'execute', Object.freeze({
        action, target: actual, parameters: input, sessionId: state.id, executionId: operation.id,
        generation: state.generation, signal: AbortSignal.any([signal, auth.signal]), assertCurrent,
      }), signal);
      if (state.polling) await waitFor(state.polling, signal, 'session_inactive');
      assertCurrent();
      await state.proof.revalidate();
      assertCurrent();
      state.proof.finish(auth.ticket);
      if (state.proof.status().phase !== 'active') this.#drain(state);
      return result;
    } catch (error) {
      if (auth || ['hub_authorization_lost', 'desktop_driver_failed', 'desktop_lease_lost',
        'session_inactive'].includes(error.code)) this.#drain(state);
      if (operation.dispatched) deny('desktop_outcome_unknown');
      throw error;
    } finally {
      clearTimeout(timer);
      if (state.operation === operation) state.operation = null;
    }
  }

  stop(session) {
    if (session !== undefined && this.#state?.session !== session)
      return Promise.reject(new DesktopPolicyError('session_inactive'));
    return this.#state ? this.#drain(this.#state) : Promise.resolve(this.status());
  }

  // Retry a trusted driver's stop/exit confirmation only. No operation is replayed.
  confirmRecovery() {
    const state = this.#state;
    if (state?.phase !== 'recovery_required') return this.stop();
    state.stopping = null;
    return this.#drain(state);
  }

  status() {
    return Object.freeze({ phase: this.#state?.phase ?? 'idle',
      inFlight: Boolean(this.#state?.operation) });
  }

  #assertLive(state, operation) {
    if (this.#state !== state || !['starting', 'active'].includes(state.phase) ||
        state.controller.signal.aborted || this.#now() >= state.deadline ||
        (operation && (operation !== state.operation || this.#now() >= operation.deadline)))
      deny('session_inactive');
    state.lease.assertHeld();
  }

  async #hubCall(state, method, args, parent) {
    const budget = boundedSignal(parent, this.#limits.hubTimeoutMs);
    try {
      if (budget.signal.aborted) deny('hub_authorization_lost');
      return await waitFor(state.hub[method](args, { signal: budget.signal }),
        budget.signal, 'hub_authorization_lost');
    } catch {
      deny('hub_authorization_lost');
    } finally {
      budget.clear();
    }
  }

  async #driverCall(state, method, value, signal) {
    if (signal.aborted) deny('session_inactive');
    const pending = Promise.resolve().then(() => {
      if (signal.aborted) deny('session_inactive');
      if (method === 'execute') {
        value.assertCurrent();
        state.operation.dispatched = true;
      }
      return this.#driver[method](value, { signal });
    });
    const settle = pending.then(() => {}, () => {});
    state.driverCalls.add(settle);
    settle.then(() => state.driverCalls.delete(settle));
    try {
      return await waitFor(pending, signal, 'session_inactive');
    } catch {
      deny(signal.aborted ? 'session_inactive' : 'desktop_driver_failed');
    }
  }

  async #checkDriverHealth(state) {
    const budget = boundedSignal(state.controller.signal, this.#limits.hubTimeoutMs);
    try {
      if (await this.#driverCall(state, 'health', { signal: budget.signal }, budget.signal) !== true)
        deny('desktop_driver_failed');
    } finally {
      budget.clear();
    }
  }

  #scheduleProof(state) {
    state.pollTimer = setTimeout(() => {
      if (state.phase !== 'active') return;
      void this.#poll(state);
    }, this.#limits.pollMs);
  }

  async #poll(state) {
    try {
      this.#assertLive(state);
      if (!state.proof.status().checking) {
        state.polling = state.proof.revalidate();
        await state.polling;
      }
      if (!state.operation) await this.#checkDriverHealth(state);
    } catch {
      this.#drain(state);
    } finally {
      state.polling = null;
      if (state.phase === 'active') this.#scheduleProof(state);
    }
  }

  #drain(state) {
    if (state.stopping) return state.stopping;
    state.phase = 'draining';
    clearTimeout(state.expiry);
    clearTimeout(state.pollTimer);
    state.ownerSignal?.removeEventListener('abort', state.ownerStop);
    state.stopping = Promise.resolve().then(() => this.#finishDrain(state));
    state.controller.abort();
    state.proof?.stop();
    return state.stopping;
  }

  async #finishDrain(state) {
    const budget = boundedSignal(null, this.#limits.drainTimeoutMs);
    try {
      if (state.driverUsed) {
        const result = await waitFor(this.#driver.stop({ signal: budget.signal }),
          budget.signal, 'recovery_required');
        if (result?.quiescent !== true) deny('recovery_required');
        await waitFor(Promise.all(state.driverCalls), budget.signal, 'recovery_required');
      }
      if (state.generation) {
        // An obsolete Hub lock may already have been revoked. A failed release
        // cannot revive that authorization. Local quiescence is required either way.
        try {
          await this.#hubCall(state, 'release', { taskId: state.identity.taskId,
            generation: state.generation }, budget.signal);
        } catch {}
      }
      state.lease.release();
      this.#state = null;
    } catch {
      state.phase = 'recovery_required';
    } finally {
      budget.clear();
    }
    return this.status();
  }
}
