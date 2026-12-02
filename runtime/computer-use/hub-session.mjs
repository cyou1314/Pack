import { DesktopPolicyError, DesktopSessionPolicy } from './session-policy.mjs';

// One owner-approved session, supervised by a single trusted host.
// verify is a trusted, bounded authenticated desktop_status call; it captures
// the member's claim token privately. Never expose this class as an Agent tool.
export class DesktopHubSession {
  #policy;
  #session;
  #binding;
  #verify;
  #checking = false;
  #revoked = false;

  constructor({ grant, generation, verify, now } = {}) {
    if (typeof generation !== 'string' || !/^[a-f0-9]{32}$/.test(generation) ||
        typeof verify !== 'function') throw new DesktopPolicyError('invalid_hub_binding');
    this.#policy = new DesktopSessionPolicy({ now });
    this.#session = this.#policy.open(grant);
    this.#binding = Object.freeze({ taskId: grant.taskId, member: grant.member, generation });
    this.#verify = verify;
  }

  async #check() {
    if (this.#revoked || this.#policy.status().phase !== 'active')
      throw new DesktopPolicyError('session_inactive');
    if (this.#checking) throw new DesktopPolicyError('verification_busy');
    this.#checking = true;
    try {
      const b = this.#binding;
      const result = await this.#verify(b);
      if (this.#revoked || this.#policy.status().phase !== 'active')
        throw new DesktopPolicyError('session_inactive');
      if (result?.verified !== true || result.held !== true || result.task_id !== b.taskId ||
          result.holder !== b.member || result.generation !== b.generation)
        throw new DesktopPolicyError('hub_authorization_lost');
    } catch {
      this.stop();
      // Do not propagate transport errors that may contain credentials.
      throw new DesktopPolicyError('hub_authorization_lost');
    } finally {
      this.#checking = false;
    }
  }

  async begin(request) {
    // Snapshot request metadata before the await. No arbitrary payload goes to Hub.
    const input = Object.freeze({ profileId: request?.profileId, taskId: request?.taskId,
      member: request?.member, appId: request?.appId, action: request?.action });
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
  }
  status() {
    return Object.freeze({ ...this.#policy.status(), checking: this.#checking,
      revoked: this.#revoked });
  }
}
