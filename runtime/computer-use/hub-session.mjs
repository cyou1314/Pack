import { DesktopPolicyError, DesktopSessionPolicy } from './session-policy.mjs';

// One owner-approved session, supervised by a single trusted host.
// verify is an authenticated desktop_status call that captures the member's
// claim token privately and should cancel transport work when signalled.
export class DesktopHubSession {
  #policy;
  #session;
  #binding;
  #verify;
  #verification = null;
  #revoked = false;
  #verificationTimeoutMs;
  #requireFence;

  constructor({ grant, generation, verify, now, verificationTimeoutMs = 2000,
    requireFence = false } = {}) {
    if (typeof generation !== 'string' || !/^[a-f0-9]{32}$/.test(generation) ||
        typeof verify !== 'function' || typeof requireFence !== 'boolean' ||
        !Number.isSafeInteger(verificationTimeoutMs) || verificationTimeoutMs < 1 ||
        verificationTimeoutMs > 5000) throw new DesktopPolicyError('invalid_hub_binding');
    this.#policy = new DesktopSessionPolicy({ now });
    this.#session = this.#policy.open(grant);
    this.#binding = Object.freeze({ taskId: grant.taskId, member: grant.member, generation });
    this.#verify = verify;
    this.#verificationTimeoutMs = verificationTimeoutMs;
    this.#requireFence = requireFence;
  }

  async #check() {
    if (this.#revoked || this.#policy.status().phase !== 'active')
      throw new DesktopPolicyError('session_inactive');
    if (this.#verification) throw new DesktopPolicyError('verification_busy');
    const controller = new AbortController();
    this.#verification = controller;
    const deadline = performance.now() + this.#verificationTimeoutMs;
    const timer = setTimeout(() => controller.abort(), this.#verificationTimeoutMs);
    try {
      const b = this.#binding;
      const result = await new Promise((resolve, reject) => {
        controller.signal.addEventListener('abort', () => reject(
          new DesktopPolicyError('hub_authorization_lost')), { once: true });
        Promise.resolve(this.#verify(b, { signal: controller.signal })).then(resolve, reject);
      });
      if (this.#revoked || performance.now() >= deadline ||
          this.#policy.status().phase !== 'active')
        throw new DesktopPolicyError('session_inactive');
      if (result?.verified !== true || result.held !== true || result.task_id !== b.taskId ||
          result.holder !== b.member || result.generation !== b.generation ||
          (this.#requireFence && result.fenced !== true))
        throw new DesktopPolicyError('hub_authorization_lost');
    } catch {
      this.stop();
      // Do not propagate transport errors that may contain credentials.
      throw new DesktopPolicyError('hub_authorization_lost');
    } finally {
      clearTimeout(timer);
      this.#verification = null;
    }
  }

  async begin(request) {
    // Snapshot request metadata before the await. No arbitrary payload goes to Hub.
    const input = Object.freeze({ profileId: request?.profileId, taskId: request?.taskId,
      member: request?.member, appId: request?.appId, windowId: request?.windowId,
      instanceId: request?.instanceId, action: request?.action });
    await this.#check();
    // stop may run after the proof resolves but before this continuation.
    if (this.#revoked) throw new DesktopPolicyError('session_inactive');
    return this.#policy.begin(this.#session, input);
  }

  // Host calls during long operations; failed proof aborts and drains locally.
  async revalidate() { await this.#check(); }

  finish(ticket) { this.#policy.finish(ticket); }
  stop() {
    this.#revoked = true;
    this.#policy.stop();
    this.#verification?.abort();
  }
  status() {
    return Object.freeze({ ...this.#policy.status(), checking: Boolean(this.#verification),
      revoked: this.#revoked });
  }
}
