// Local, in-process authorization state machine. Not a desktop backend.
// Only trusted Pack owner UI / runtime code may call these methods.
const ACTIONS = new Set(['readAX', 'captureWindow', 'click', 'typeText', 'pressKey']);
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const TARGET_ID = /^[A-Za-z0-9_.:-]{1,128}$/;
const APP_ID = /^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/;
const validList = (values, predicate, limit) =>
  Array.isArray(values) && values.length > 0 && values.length <= limit &&
  Array.from(values).every(predicate) && new Set(values).size === values.length;
const validMember = value => typeof value === 'string' && value.trim() === value &&
  value.length > 0 && value.length <= 128 && !/[\x00-\x1f\x7f]/.test(value);
export const isDesktopTargetId = value => typeof value === 'string' && TARGET_ID.test(value);
export const isDesktopTarget = target => Boolean(target &&
  typeof target.appId === 'string' && target.appId.length <= 255 && APP_ID.test(target.appId) &&
  isDesktopTargetId(target.windowId) && isDesktopTargetId(target.instanceId));
const validTask = value => Number.isSafeInteger(value) && value > 0;

export class DesktopPolicyError extends Error {
  constructor(code) {
    super(code);
    this.name = 'DesktopPolicyError';
    this.code = code;
  }
}
const deny = code => { throw new DesktopPolicyError(code); };

export function snapshotDesktopGrant({ profileId, taskId, member, allowedTarget,
  allowedActions, durationMs, maxActions } = {}) {
  const target = { appId: allowedTarget?.appId, windowId: allowedTarget?.windowId,
    instanceId: allowedTarget?.instanceId };
  if (typeof profileId !== 'string' || !UUID.test(profileId) || !validTask(taskId) ||
      !validMember(member) || !isDesktopTarget(target) ||
      !validList(allowedActions, action => ACTIONS.has(action), ACTIONS.size) ||
      !Number.isSafeInteger(durationMs) || durationMs < 1 || durationMs > 300000 ||
      !Number.isSafeInteger(maxActions) || maxActions < 1 || maxActions > 100) {
    deny('invalid_grant');
  }
  return Object.freeze({ profileId, taskId, member, allowedTarget: Object.freeze(target),
    allowedActions: Object.freeze(allowedActions.slice()), durationMs, maxActions });
}

export class DesktopSessionPolicy {
  #active = null;
  #clock;

  constructor({ now = () => performance.now() } = {}) {
    this.#clock = now;
  }

  // The host must use a monotonic clock, verify the Hub desktop lock separately,
  // and call this only after explicit local owner approval (never from a model).
  open(grant) {
    this.#refresh();
    if (this.#active) deny('desktop_busy');
    const { profileId, taskId, member, allowedTarget, allowedActions, durationMs, maxActions } =
      snapshotDesktopGrant(grant);
    const session = Object.freeze({});
    this.#active = {
      session, profileId, taskId, member,
      target: allowedTarget, actions: new Set(allowedActions),
      expiresAt: this.#time() + durationMs, remaining: maxActions,
      phase: 'active', pending: null
    };
    return session;
  }

  #time() {
    const now = this.#clock();
    if (!Number.isFinite(now)) deny('invalid_clock');
    return now;
  }

  #close() {
    const state = this.#active;
    if (!state) return;
    if (!state.pending) {
      this.#active = null;
      return;
    }
    state.phase = 'draining';
    // Mark closed before notifying synchronous abort listeners.
    state.pending.controller.abort();
  }

  #refresh() {
    if (this.#active?.phase === 'active' &&
        this.#time() >= this.#active.expiresAt) this.#close();
  }

  // Metadata is provided by the trusted runtime, not by an Agent's self-report.
  // Call immediately before one bounded operation on a verified target window.
  begin(session, { profileId, taskId, member, appId, windowId, instanceId, action } = {}) {
    this.#refresh();
    const state = this.#active;
    if (!state || state.session !== session || state.phase !== 'active') deny('session_inactive');
    if (profileId !== state.profileId || taskId !== state.taskId || member !== state.member)
      deny('binding_mismatch');
    if (state.target.appId !== appId || state.target.windowId !== windowId ||
        state.target.instanceId !== instanceId || !state.actions.has(action)) deny('scope_denied');
    if (state.pending) deny('operation_busy');
    if (state.remaining === 0) deny('action_limit');
    const remainingMs = state.expiresAt - this.#time();
    if (remainingMs <= 0) {
      this.#close();
      deny('session_inactive');
    }
    const ticket = Object.freeze({});
    const controller = new AbortController();
    state.remaining--;
    state.pending = { ticket, controller };
    return Object.freeze({ ticket, signal: controller.signal,
      remainingMs });
  }

  // Trusted backend calls only after the operation is known to have stopped.
  // Cancellation acknowledgement alone does not prove a desktop action ended.
  finish(ticket) {
    this.#refresh();
    const state = this.#active;
    if (!state?.pending || state.pending.ticket !== ticket) deny('stale_ticket');
    state.pending = null;
    if (state.phase === 'draining' || state.remaining === 0) this.#close();
  }

  // Owner stop; do not grant a new session until in-flight work is quiescent.
  stop() {
    this.#close();
  }

  // No IDs, prompts, application content, screenshots or capability tokens.
  status() {
    this.#refresh();
    const state = this.#active;
    return Object.freeze({ phase: state?.phase ?? 'idle',
      inFlight: Boolean(state?.pending), remainingActions: state?.remaining ?? 0 });
  }
}
