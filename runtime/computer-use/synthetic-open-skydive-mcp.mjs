import { randomUUID } from 'node:crypto';
import {
  COMPUTER_USE_EXECUTION_GUARD,
  hashComputerUseAction
} from './authorization.mjs';

const TOOL_PREFIX = 'pack.synthetic.open_skydive.';
const TOOL_NAMES = [
  'open_owned_session',
  'verify_session_ownership',
  'execute_if_current',
  'reconcile_attempt',
  'stop_owned_session',
  'release_exclusive_lease'
];

function jsonCopy(value) {
  return JSON.parse(JSON.stringify(value));
}

function sameTarget(left, right) {
  return left?.identity === right?.identity && left?.windowId === right?.windowId;
}

/**
 * In-memory MCP test double only. Tool names and schemas are synthetic Pack
 * regression fixtures, not claims about an upstream Open Skydive API.
 * Calls retain method/tool names only; arguments and action content are never
 * logged, persisted, or included in its test counters.
 */
export class SyntheticOpenSkydiveMCP {
  #now;
  #target;
  #policy;
  #profileId = null;
  #ownership = true;
  #sessionId = null;
  #ownershipProof = null;
  #leaseHeld = false;
  #sessionStopped = false;
  #initialized = false;
  #calls = [];
  #attempts = new Map();
  #uncertainAttemptId = null;
  #nextLostAck = null;
  #nextActionOverride = null;
  #executionCount = 0;
  #stopCount = 0;
  #releaseCount = 0;

  constructor({ target, policy, now = () => Date.now() }) {
    if (typeof now !== 'function') throw Error('invalid_clock');
    this.#target = jsonCopy(target);
    this.#policy = jsonCopy(policy);
    this.#now = now;
    Object.freeze(this);
  }

  async request(message) {
    const method = message?.method;
    this.#calls.push(Object.freeze({ method: typeof method === 'string' ? method : 'invalid' }));
    if (!message || message.jsonrpc !== '2.0' || typeof method !== 'string') {
      return { jsonrpc: '2.0', id: message?.id ?? null, error: { code: -32600, message: 'invalid_request' } };
    }
    if (method === 'initialize') {
      return {
        jsonrpc: '2.0', id: message.id,
        result: {
          protocolVersion: message.params?.protocolVersion ?? '2025-03-26',
          capabilities: { tools: {} },
          serverInfo: { name: 'synthetic-open-skydive-pack-harness', version: '0.0-test' }
        }
      };
    }
    if (method === 'notifications/initialized') {
      this.#initialized = true;
      return null;
    }
    if (!this.#initialized) {
      return { jsonrpc: '2.0', id: message.id, error: { code: -32002, message: 'not_initialized' } };
    }
    if (method === 'tools/list') {
      return { jsonrpc: '2.0', id: message.id, result: { tools: this.#toolDefinitions() } };
    }
    if (method !== 'tools/call') {
      return { jsonrpc: '2.0', id: message.id, error: { code: -32601, message: 'method_not_found' } };
    }
    const name = message.params?.name;
    const args = message.params?.arguments ?? {};
    try {
      const structuredContent = this.#dispatch(name, args);
      return {
        jsonrpc: '2.0', id: message.id,
        result: {
          content: [{ type: 'text', text: JSON.stringify(structuredContent) }],
          structuredContent
        }
      };
    } catch {
      return {
        jsonrpc: '2.0', id: message.id,
        result: { isError: true, content: [{ type: 'text', text: 'synthetic_tool_error' }] }
      };
    }
  }

  setTarget(target) { this.#target = jsonCopy(target); }
  setPolicy(policy) { this.#policy = jsonCopy(policy); }
  setOwnership(value) {
    if (![true, false, 'ambiguous'].includes(value)) throw Error('invalid_ownership_state');
    this.#ownership = value;
  }
  loseNextAcknowledgement({ pendingReconciliations = 1 } = {}) {
    if (!Number.isSafeInteger(pendingReconciliations) || pendingReconciliations < 0 ||
        pendingReconciliations > 100) throw Error('invalid_reconciliation_delay');
    this.#nextLostAck = pendingReconciliations;
  }
  changeNextAction(action) { this.#nextActionOverride = jsonCopy(action); }

  get callNames() { return this.#calls.map(call => call.method); }

  get counts() {
    return Object.freeze({
      executions: this.#executionCount,
      stops: this.#stopCount,
      releases: this.#releaseCount,
      leaseHeld: this.#leaseHeld,
      sessionStopped: this.#sessionStopped,
      uncertainAttempt: this.#uncertainAttemptId !== null
    });
  }

  #toolDefinitions() {
    return TOOL_NAMES.map(name => ({
      name: `${TOOL_PREFIX}${name}`,
      description: 'Synthetic local regression fixture; not a production desktop tool.',
      inputSchema: { type: 'object', additionalProperties: true }
    }));
  }

  #dispatch(name, args) {
    if (typeof name !== 'string' || !name.startsWith(TOOL_PREFIX)) throw Error('unknown_tool');
    switch (name.slice(TOOL_PREFIX.length)) {
      case 'open_owned_session': return this.#open(args);
      case 'verify_session_ownership': return this.#verify(args);
      case 'execute_if_current': return this.#execute(args);
      case 'reconcile_attempt': return this.#reconcile(args);
      case 'stop_owned_session': return this.#stop(args);
      case 'release_exclusive_lease': return this.#release(args);
      default: throw Error('unknown_tool');
    }
  }

  #open(args) {
    if (this.#sessionId || !args.profileId || typeof args.profileId !== 'string' ||
        typeof args.ownershipProof !== 'string' || !args.ownershipProof) throw Error('session_unavailable');
    this.#sessionId = `synthetic-session-${randomUUID()}`;
    this.#profileId = args.profileId;
    this.#ownershipProof = args.ownershipProof;
    this.#leaseHeld = true;
    return { sessionId: this.#sessionId, ownershipProof: this.#ownershipProof };
  }

  #validSession(args) {
    return args.sessionId === this.#sessionId &&
      args.ownershipProof === this.#ownershipProof &&
      this.#ownership === true;
  }

  #verify(args) {
    return { owned: this.#validSession(args) };
  }

  #execute(args) {
    const { attemptId, binding, sessionId, ownershipProof } = args;
    if (!this.#validSession({ sessionId, ownershipProof })) {
      return { status: 'rejected', reason: 'ownership_ambiguous', attemptId };
    }
    if (!this.#leaseHeld || this.#sessionStopped) {
      return { status: 'rejected', reason: 'lease_unavailable', attemptId };
    }
    if (this.#uncertainAttemptId) return { status: 'rejected', reason: 'lease_unavailable', attemptId };
    if (typeof attemptId !== 'string' || this.#attempts.has(attemptId)) {
      return { status: 'rejected', reason: 'action_changed', attemptId };
    }

    // Compare and side-effect are synchronous in this synthetic endpoint. This
    // represents the atomic contract Pack requires from any future real driver.
    const actualAction = this.#nextActionOverride ?? args.action;
    this.#nextActionOverride = null;
    if (!binding || binding.policyRevision !== this.#policy.revision) {
      return { status: 'rejected', reason: 'policy_changed', attemptId };
    }
    if (binding.profileId !== this.#profileId || typeof binding.runId !== 'string' || !binding.runId) {
      return { status: 'rejected', reason: 'profile_changed', attemptId };
    }
    if (this.#policy.expiresAt <= this.#now() || binding.expiresAt <= this.#now() ||
        binding.expiresAt > this.#policy.expiresAt) {
      return { status: 'rejected', reason: 'expired', attemptId };
    }
    if (this.#target?.identity !== binding.targetIdentity) {
      return { status: 'rejected', reason: 'target_changed', attemptId };
    }
    if (this.#target?.windowId !== binding.windowId) {
      return { status: 'rejected', reason: 'window_changed', attemptId };
    }
    if (hashComputerUseAction(actualAction) !== binding.actionHash) {
      return { status: 'rejected', reason: 'action_changed', attemptId };
    }
    if (!Array.isArray(this.#policy.allowedTargets) ||
        !this.#policy.allowedTargets.some(target => sameTarget(target, this.#target)) ||
        !Array.isArray(this.#policy.allowedActionKinds) ||
        !this.#policy.allowedActionKinds.includes(actualAction?.kind)) {
      return { status: 'rejected', reason: 'policy_changed', attemptId };
    }

    this.#executionCount += 1;
    let pendingReconciliations = null;
    if (this.#nextLostAck !== null) {
      pendingReconciliations = this.#nextLostAck;
      this.#nextLostAck = null;
      this.#uncertainAttemptId = attemptId;
    }
    this.#attempts.set(attemptId, {
      operation: 'action', outcome: 'executed', pendingReconciliations
    });
    if (pendingReconciliations !== null) return { status: 'uncertain', attemptId };
    return { status: 'executed', attemptId };
  }

  #reconcile(args) {
    const entry = this.#attempts.get(args.attemptId);
    if (!entry || entry.operation !== args.operation) return { status: 'pending', attemptId: args.attemptId };
    if (entry.pendingReconciliations !== null && entry.pendingReconciliations > 0) {
      entry.pendingReconciliations -= 1;
      return { status: 'pending', attemptId: args.attemptId };
    }
    entry.pendingReconciliations = null;
    if (this.#uncertainAttemptId === args.attemptId) this.#uncertainAttemptId = null;
    if (entry.operation === 'stop' && entry.outcome === 'executed') this.#sessionStopped = true;
    if (entry.operation === 'release' && entry.outcome === 'executed') this.#leaseHeld = false;
    return { status: entry.outcome, attemptId: args.attemptId };
  }

  #stop(args) {
    if (!this.#validSession(args)) return { status: 'rejected', reason: 'ownership_ambiguous', attemptId: args.attemptId };
    if (this.#uncertainAttemptId) return { status: 'rejected', reason: 'lease_unavailable', attemptId: args.attemptId };
    if (!this.#leaseHeld || this.#sessionStopped) return { status: 'rejected', reason: 'lease_unavailable', attemptId: args.attemptId };
    this.#stopCount += 1;
    this.#sessionStopped = true;
    this.#attempts.set(args.attemptId, { operation: 'stop', outcome: 'executed', pendingReconciliations: null });
    return { status: 'stopped', attemptId: args.attemptId };
  }

  #release(args) {
    if (!this.#validSession(args)) return { status: 'rejected', reason: 'ownership_ambiguous', attemptId: args.attemptId };
    if (this.#uncertainAttemptId) return { status: 'rejected', reason: 'lease_unavailable', attemptId: args.attemptId };
    if (!this.#sessionStopped || !this.#leaseHeld) return { status: 'rejected', reason: 'lease_unavailable', attemptId: args.attemptId };
    this.#releaseCount += 1;
    this.#leaseHeld = false;
    this.#attempts.set(args.attemptId, { operation: 'release', outcome: 'executed', pendingReconciliations: null });
    return { status: 'released', attemptId: args.attemptId };
  }
}

/** Adapter used by Pack's authorization gate; all calls use MCP tools/call. */
export class SyntheticOpenSkydiveBackend {
  #mcp;
  #requestId = 0;
  #ready = false;
  executionGuard = COMPUTER_USE_EXECUTION_GUARD;

  constructor(mcp) {
    if (!mcp || Object.getPrototypeOf(mcp) !== SyntheticOpenSkydiveMCP.prototype) {
      throw Error('invalid_synthetic_mcp');
    }
    this.#mcp = mcp;
    Object.freeze(this);
  }

  async listTools() {
    await this.#initialize();
    const response = await this.#mcp.request({ jsonrpc: '2.0', id: ++this.#requestId, method: 'tools/list', params: {} });
    if (response.error) throw Error('synthetic_mcp_error');
    return response.result?.tools ?? [];
  }

  async openDedicatedSession({ profileId, ownershipProof }) {
    return this.#call('open_owned_session', { profileId, ownershipProof });
  }

  async verifySessionOwnership(binding) {
    const result = await this.#call('verify_session_ownership', binding);
    return result.owned === true;
  }

  async executeIfCurrent(request) {
    return this.#call('execute_if_current', request);
  }

  async reconcileAttempt(request) {
    return this.#call('reconcile_attempt', request);
  }

  async stopOwnedSession(request) {
    const result = await this.#call('stop_owned_session', request);
    if (result.status === 'stopped' || result.status === 'rejected') return result;
    return { status: 'uncertain', attemptId: request.attemptId };
  }

  async releaseExclusiveLease(request) {
    const result = await this.#call('release_exclusive_lease', request);
    if (result.status === 'released' || result.status === 'rejected') return result;
    return { status: 'uncertain', attemptId: request.attemptId };
  }

  async #call(tool, args) {
    await this.#initialize();
    const response = await this.#mcp.request({
      jsonrpc: '2.0', id: ++this.#requestId, method: 'tools/call',
      params: { name: `${TOOL_PREFIX}${tool}`, arguments: args }
    });
    if (response.error || response.result?.isError) throw Error('synthetic_mcp_tool_failed');
    const result = response.result?.structuredContent;
    if (result && typeof result === 'object') return result;
    const text = response.result?.content?.find(item => item.type === 'text')?.text;
    if (typeof text !== 'string') throw Error('synthetic_mcp_invalid_result');
    return JSON.parse(text);
  }

  async #initialize() {
    if (this.#ready) return;
    const response = await this.#mcp.request({
      jsonrpc: '2.0', id: ++this.#requestId, method: 'initialize',
      params: {
        protocolVersion: '2025-03-26', capabilities: {},
        clientInfo: { name: 'pack-computer-use-regression', version: '1' }
      }
    });
    if (response.error) throw Error('synthetic_mcp_initialize_failed');
    await this.#mcp.request({ jsonrpc: '2.0', method: 'notifications/initialized', params: {} });
    this.#ready = true;
  }
}

Object.freeze(SyntheticOpenSkydiveMCP.prototype);
Object.freeze(SyntheticOpenSkydiveBackend.prototype);
