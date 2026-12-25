import { createHash, randomUUID } from 'node:crypto';
import { SyntheticOpenSkydiveBackend } from './synthetic-open-skydive-mcp.mjs';

export const COMPUTER_USE_EXECUTION_GUARD = 'pack.computer-use.atomic-revalidation.v1';
const OPEN_TOKEN = Symbol('PackComputerUseAuthorization.open');
const MAX_ACTION_BYTES = 16 * 1024;
const MAX_POLICY_APPROVAL_MS = 5 * 60 * 1000;

function fault(code) {
  const error = new Error(code);
  error.code = code;
  return error;
}

function identifier(value, code) {
  if (typeof value !== 'string' || value.trim().length === 0 || value.length > 256) {
    throw fault(code);
  }
  return value;
}

function safeJson(value, depth = 0) {
  if (depth > 32) throw fault('invalid_action');
  if (value === null || typeof value === 'string' || typeof value === 'boolean') return value;
  if (typeof value === 'number' && Number.isFinite(value)) return value;
  if (Array.isArray(value)) return value.map(item => safeJson(item, depth + 1));
  if (typeof value !== 'object') throw fault('invalid_action');
  const prototype = Object.getPrototypeOf(value);
  if (prototype !== Object.prototype && prototype !== null) throw fault('invalid_action');
  const result = Object.create(null);
  for (const key of Object.keys(value).sort()) {
    if (key === '__proto__' || key === 'constructor' || key === 'prototype') {
      throw fault('invalid_action');
    }
    result[key] = safeJson(value[key], depth + 1);
  }
  return result;
}

function canonical(value) {
  if (Array.isArray(value)) return `[${value.map(canonical).join(',')}]`;
  if (value && typeof value === 'object') {
    return `{${Object.keys(value).sort().map(key =>
      `${JSON.stringify(key)}:${canonical(value[key])}`
    ).join(',')}}`;
  }
  return JSON.stringify(value);
}

function deepFreeze(value) {
  if (value && typeof value === 'object' && !Object.isFrozen(value)) {
    for (const item of Object.values(value)) deepFreeze(item);
    Object.freeze(value);
  }
  return value;
}

export function hashComputerUseAction(action) {
  const normalized = safeJson(action);
  const encoded = canonical(normalized);
  if (Buffer.byteLength(encoded, 'utf8') > MAX_ACTION_BYTES) throw fault('action_too_large');
  return createHash('sha256').update(encoded, 'utf8').digest('hex');
}

function normalizeTarget(target) {
  if (!target || typeof target !== 'object' || Array.isArray(target)) throw fault('invalid_target');
  return Object.freeze({
    identity: identifier(target.identity, 'invalid_target'),
    windowId: identifier(target.windowId, 'invalid_target')
  });
}

function normalizePolicy(policy) {
  if (!policy || typeof policy !== 'object' || Array.isArray(policy)) throw fault('invalid_policy');
  const revision = identifier(policy.revision, 'invalid_policy');
  if (!Array.isArray(policy.allowedTargets) || policy.allowedTargets.length < 1 ||
      policy.allowedTargets.length > 128) throw fault('invalid_policy');
  if (!Array.isArray(policy.allowedActionKinds) || policy.allowedActionKinds.length < 1 ||
      policy.allowedActionKinds.length > 64) throw fault('invalid_policy');
  const allowedTargets = policy.allowedTargets.map(normalizeTarget);
  const targetKeys = new Set();
  for (const target of allowedTargets) {
    const key = `${target.identity}\u0000${target.windowId}`;
    if (targetKeys.has(key)) throw fault('invalid_policy');
    targetKeys.add(key);
  }
  const allowedActionKinds = policy.allowedActionKinds.map(value =>
    identifier(value, 'invalid_policy'));
  if (new Set(allowedActionKinds).size !== allowedActionKinds.length) throw fault('invalid_policy');
  const maxApprovalMs = policy.maxApprovalMs;
  if (!Number.isSafeInteger(maxApprovalMs) || maxApprovalMs < 1 ||
      maxApprovalMs > MAX_POLICY_APPROVAL_MS) throw fault('invalid_policy');
  const expiresAt = policy.expiresAt;
  if (!Number.isSafeInteger(expiresAt)) throw fault('invalid_policy');
  const normalized = {
    revision,
    allowedTargets: allowedTargets.map(({ identity, windowId }) => ({ identity, windowId })),
    allowedActionKinds: [...allowedActionKinds].sort(),
    maxApprovalMs,
    expiresAt
  };
  return { value: deepFreeze(normalized), fingerprint: canonical(normalized) };
}

function bindingFor(request) {
  return Object.freeze({
    runId: request.runId,
    profileId: request.profileId,
    policyRevision: request.policyRevision,
    targetIdentity: request.target.identity,
    windowId: request.target.windowId,
    actionHash: request.actionHash,
    expiresAt: request.expiresAt
  });
}

function bindingCopy(binding) {
  return {
    runId: binding.runId,
    profileId: binding.profileId,
    policyRevision: binding.policyRevision,
    targetIdentity: binding.targetIdentity,
    windowId: binding.windowId,
    actionHash: binding.actionHash,
    expiresAt: binding.expiresAt
  };
}

function backendContract(backend) {
  const methods = [
    'openDedicatedSession', 'verifySessionOwnership', 'executeIfCurrent',
    'reconcileAttempt', 'stopOwnedSession', 'releaseExclusiveLease'
  ];
  return backend instanceof SyntheticOpenSkydiveBackend &&
    Object.getPrototypeOf(backend) === SyntheticOpenSkydiveBackend.prototype &&
    backend.executionGuard === COMPUTER_USE_EXECUTION_GUARD &&
    methods.every(method => typeof backend[method] === 'function');
}

/**
 * Pack's per-action local approval boundary. It is deliberately not connected
 * to Hub, provider output, prompts, screenshots, OCR, or accessibility text.
 * Only the isolated in-memory regression backend is accepted here. Its guard
 * contract exercises the required checks but is not proof for a production
 * desktop driver; all non-synthetic backends remain unavailable for writes.
 */
export class ComputerUseAuthorization {
  #backend;
  #policy;
  #policyFingerprint;
  #seenPolicyRevisions = new Set();
  #now;
  #profileId;
  #requestLocalOwnerApproval;
  #sessionId;
  #ownershipProof;
  #ownershipVerified;
  #requests = new Map();
  #uncertain = null;
  #operationInProgress = false;
  #sessionStopped = false;
  #leaseReleased = false;

  constructor(token, { backend, policy, now, profileId, requestLocalOwnerApproval, session, ownershipVerified }) {
    if (token !== OPEN_TOKEN) throw fault('use_open_factory');
    const normalized = normalizePolicy(policy);
    this.#backend = backend;
    this.#policy = normalized.value;
    this.#policyFingerprint = normalized.fingerprint;
    this.#seenPolicyRevisions.add(normalized.value.revision);
    this.#now = now;
    this.#profileId = profileId;
    this.#requestLocalOwnerApproval = requestLocalOwnerApproval;
    this.#sessionId = session.sessionId;
    this.#ownershipProof = session.ownershipProof;
    this.#ownershipVerified = ownershipVerified;
  }

  static async open({ backend, policy, profile, requestLocalOwnerApproval, now = () => Date.now() }) {
    if (typeof now !== 'function') throw fault('invalid_clock');
    const openedAt = now();
    if (!Number.isFinite(openedAt)) throw fault('invalid_clock');
    const normalized = normalizePolicy(policy);
    if (normalized.value.expiresAt <= openedAt) throw fault('policy_expired');
    const profileId = identifier(profile?.id, 'invalid_profile_id');
    const capabilities = profile.enabledCapabilities;
    const computerUseEnabled = capabilities instanceof Set
      ? capabilities.has('computerUse')
      : Array.isArray(capabilities) && capabilities.includes('computerUse');
    if (!computerUseEnabled) throw fault('computer_use_not_enabled');
    if (typeof requestLocalOwnerApproval !== 'function') throw fault('local_owner_approval_unavailable');
    if (!backendContract(backend)) throw fault('backend_read_only');

    // This is the only supported session-creation path: the backend must return
    // an opaque ownership proof, which is kept private in this process.
    const ownershipProof = randomUUID();
    const session = await backend.openDedicatedSession({ profileId, ownershipProof });
    if (!session || typeof session.sessionId !== 'string' || !session.sessionId ||
        session.ownershipProof !== ownershipProof) {
      throw fault('session_ownership_ambiguous');
    }
    let ownershipVerified = false;
    try {
      ownershipVerified = (await backend.verifySessionOwnership({
        sessionId: session.sessionId,
        ownershipProof
      })) === true;
    } catch {
      ownershipVerified = false;
    }
    return new ComputerUseAuthorization(OPEN_TOKEN, {
      backend, policy: normalized.value, now, profileId, requestLocalOwnerApproval,
      session: { sessionId: session.sessionId, ownershipProof }, ownershipVerified
    });
  }

  get state() {
    if (this.#uncertain) return 'outcome_uncertain';
    if (this.#leaseReleased) return 'released';
    if (this.#sessionStopped) return 'stopped';
    if (!this.#ownershipVerified) return 'ownership_ambiguous';
    return 'ready';
  }

  get leaseHeld() {
    return !this.#leaseReleased;
  }

  replacePolicy(policy) {
    if (this.#operationInProgress) throw fault('operation_in_progress');
    const next = normalizePolicy(policy);
    if (next.value.revision === this.#policy.revision) {
      if (next.fingerprint !== this.#policyFingerprint) throw fault('policy_revision_reuse');
      return;
    }
    if (this.#seenPolicyRevisions.has(next.value.revision)) throw fault('policy_revision_reuse');
    this.#seenPolicyRevisions.add(next.value.revision);
    this.#policy = next.value;
    this.#policyFingerprint = next.fingerprint;
  }

  async confirmSessionOwnership() {
    if (this.#uncertain) throw fault('outcome_uncertain');
    if (this.#operationInProgress) throw fault('operation_in_progress');
    if (this.#leaseReleased || this.#sessionStopped) throw fault('session_not_active');
    this.#operationInProgress = true;
    try {
      const owned = await this.#refreshOwnership();
      return Object.freeze({ status: owned ? 'owned' : 'ambiguous' });
    } finally {
      this.#operationInProgress = false;
    }
  }

  prepareAction({ runId, profileId, target, action, expiresAt }) {
    this.#assertReady();
    identifier(runId, 'invalid_run_id');
    identifier(profileId, 'invalid_profile_id');
    if (profileId !== this.#profileId) throw fault('profile_mismatch');
    const normalizedTarget = normalizeTarget(target);
    const normalizedAction = deepFreeze(safeJson(action));
    const actionHash = hashComputerUseAction(normalizedAction);
    if (!normalizedAction || typeof normalizedAction !== 'object' ||
        typeof normalizedAction.kind !== 'string') throw fault('invalid_action');
    const now = this.#time();
    if (this.#policy.expiresAt <= now) throw fault('policy_expired');
    if (!Number.isSafeInteger(expiresAt) || expiresAt <= now ||
        expiresAt - now > this.#policy.maxApprovalMs || expiresAt > this.#policy.expiresAt) {
      throw fault('invalid_expiry');
    }
    if (!this.#policy.allowedTargets.some(item =>
      item.identity === normalizedTarget.identity && item.windowId === normalizedTarget.windowId)) {
      throw fault('target_not_allowed');
    }
    if (!this.#policy.allowedActionKinds.includes(normalizedAction.kind)) {
      throw fault('action_not_allowed');
    }
    if (profileId.trim() !== profileId || runId.trim() !== runId) throw fault('invalid_binding');

    const requestId = randomUUID();
    const request = {
      requestId,
      runId,
      profileId,
      policyRevision: this.#policy.revision,
      target: normalizedTarget,
      action: normalizedAction,
      actionHash,
      expiresAt,
      status: 'pending'
    };
    request.binding = bindingFor(request);
    this.#requests.set(requestId, request);
    return Object.freeze({ requestId, binding: bindingCopy(request.binding) });
  }

  /** Local-owner UI only: render this exact action for the approval decision. */
  getLocalApprovalPreview(requestId) {
    const request = this.#request(requestId);
    if (request.status !== 'pending') throw fault('approval_not_pending');
    return deepFreeze({
      requestId: request.requestId,
      binding: bindingCopy(request.binding),
      target: { identity: request.target.identity, windowId: request.target.windowId },
      action: safeJson(request.action)
    });
  }

  async requestOwnerApproval(requestId) {
    const request = this.#request(requestId);
    if (request.status !== 'pending') throw fault('approval_not_pending');
    this.#assertReady();
    this.#assertCurrentPolicy(request);
    if (request.expiresAt <= this.#time()) {
      request.status = 'expired';
      throw fault('authorization_expired');
    }
    this.#operationInProgress = true;
    try {
      let approved;
      try {
        approved = await this.#requestLocalOwnerApproval(this.getLocalApprovalPreview(requestId));
      } catch {
        throw fault('owner_approval_unavailable');
      }
      if (typeof approved !== 'boolean') throw fault('invalid_owner_approval');
      if (!approved) {
        request.status = 'denied';
        return Object.freeze({ status: 'denied' });
      }
      this.#assertCurrentPolicy(request);
      if (request.expiresAt <= this.#time()) {
        request.status = 'expired';
        throw fault('authorization_expired');
      }
      request.status = 'approved';
      return Object.freeze({ status: 'approved', binding: bindingCopy(request.binding) });
    } finally {
      this.#operationInProgress = false;
    }
  }

  async execute(requestId) {
    this.#assertReady();
    const request = this.#request(requestId);
    if (request.status !== 'approved') throw fault('approval_required_or_consumed');
    this.#assertCurrentPolicy(request);
    if (request.expiresAt <= this.#time()) {
      request.status = 'expired';
      throw fault('authorization_expired');
    }
    request.status = 'attempted';
    this.#operationInProgress = true;
    const attemptId = randomUUID();
    try {
      if (!await this.#refreshOwnership()) {
        request.status = 'rejected';
        return Object.freeze({ status: 'rejected', reason: 'ownership_ambiguous' });
      }
      const result = await this.#backend.executeIfCurrent({
        sessionId: this.#sessionId,
        ownershipProof: this.#ownershipProof,
        attemptId,
        binding: bindingCopy(request.binding),
        action: safeJson(request.action)
      });
      if (result?.attemptId !== attemptId) {
        this.#markUncertain({ attemptId, operation: 'action', requestId });
        return Object.freeze({ status: 'outcome_uncertain' });
      }
      if (result.status === 'executed') {
        request.status = 'executed';
        return Object.freeze({ status: 'executed' });
      }
      if (result.status === 'rejected' && this.#safeRejectReason(result.reason)) {
        request.status = 'rejected';
        return Object.freeze({ status: 'rejected', reason: result.reason });
      }
      if (result.status === 'uncertain') {
        this.#markUncertain({ attemptId, operation: 'action', requestId });
        return Object.freeze({ status: 'outcome_uncertain' });
      }
      this.#markUncertain({ attemptId, operation: 'action', requestId });
      return Object.freeze({ status: 'outcome_uncertain' });
    } catch {
      // A transport/protocol failure may happen after the side effect. Treat all
      // unclassified errors as uncertain; never retry the action automatically.
      this.#markUncertain({ attemptId, operation: 'action', requestId });
      return Object.freeze({ status: 'outcome_uncertain' });
    } finally {
      this.#operationInProgress = false;
    }
  }

  async reconcile() {
    if (!this.#uncertain) throw fault('no_uncertain_outcome');
    if (this.#operationInProgress) throw fault('operation_in_progress');
    const pending = this.#uncertain;
    this.#operationInProgress = true;
    let result;
    try {
      result = await this.#backend.reconcileAttempt({
        sessionId: this.#sessionId,
        ownershipProof: this.#ownershipProof,
        attemptId: pending.attemptId,
        operation: pending.operation
      });
    } catch {
      return Object.freeze({ status: 'outcome_uncertain' });
    } finally {
      this.#operationInProgress = false;
    }
    if (result?.attemptId !== pending.attemptId || result.status === 'pending') {
      return Object.freeze({ status: 'outcome_uncertain' });
    }
    if (result.status !== 'executed' && result.status !== 'not_executed') {
      return Object.freeze({ status: 'outcome_uncertain' });
    }
    if (pending.operation === 'stop' && result.status === 'executed') this.#sessionStopped = true;
    if (pending.operation === 'release' && result.status === 'executed') this.#leaseReleased = true;
    if (pending.operation === 'action') {
      const request = this.#requests.get(pending.requestId);
      if (request) request.status = result.status === 'executed' ? 'executed' : 'not_executed';
    }
    this.#uncertain = null;
    return Object.freeze({ status: 'reconciled', outcome: result.status });
  }

  async stopOwnedSession() {
    this.#assertReady();
    if (this.#sessionStopped) throw fault('session_stopped');
    this.#operationInProgress = true;
    const attemptId = randomUUID();
    try {
      // Stop is never sent unless Pack's launch record and the backend's proof
      // both identify this exact session as Pack-owned.
      if (!await this.#refreshOwnership()) throw fault('session_ownership_ambiguous');
      const result = await this.#backend.stopOwnedSession({
        sessionId: this.#sessionId,
        ownershipProof: this.#ownershipProof,
        attemptId
      });
      if (result?.attemptId !== attemptId) {
        this.#markUncertain({ attemptId, operation: 'stop' });
        return Object.freeze({ status: 'outcome_uncertain' });
      }
      if (result.status === 'stopped') {
        this.#sessionStopped = true;
        return Object.freeze({ status: 'stopped' });
      }
      if (result.status === 'rejected' && this.#safeRejectReason(result.reason)) {
        if (result.reason === 'ownership_ambiguous') this.#ownershipVerified = false;
        return Object.freeze({ status: 'rejected', reason: result.reason });
      }
      this.#markUncertain({ attemptId, operation: 'stop' });
      return Object.freeze({ status: 'outcome_uncertain' });
    } catch (error) {
      if (error?.code === 'session_ownership_ambiguous') throw error;
      this.#markUncertain({ attemptId, operation: 'stop' });
      return Object.freeze({ status: 'outcome_uncertain' });
    } finally {
      this.#operationInProgress = false;
    }
  }

  async releaseExclusiveLease() {
    if (this.#uncertain) throw fault('outcome_uncertain');
    if (this.#operationInProgress) throw fault('operation_in_progress');
    if (this.#leaseReleased) return Object.freeze({ status: 'released' });
    if (!this.#sessionStopped) throw fault('session_must_be_stopped');
    this.#operationInProgress = true;
    const attemptId = randomUUID();
    try {
      if (!await this.#refreshOwnership()) throw fault('session_ownership_ambiguous');
      const result = await this.#backend.releaseExclusiveLease({
        sessionId: this.#sessionId,
        ownershipProof: this.#ownershipProof,
        attemptId
      });
      if (result?.attemptId !== attemptId) {
        this.#markUncertain({ attemptId, operation: 'release' });
        return Object.freeze({ status: 'outcome_uncertain' });
      }
      if (result.status === 'released') {
        this.#leaseReleased = true;
        return Object.freeze({ status: 'released' });
      }
      if (result.status === 'rejected' && this.#safeRejectReason(result.reason)) {
        if (result.reason === 'ownership_ambiguous') this.#ownershipVerified = false;
        return Object.freeze({ status: 'rejected', reason: result.reason });
      }
      this.#markUncertain({ attemptId, operation: 'release' });
      return Object.freeze({ status: 'outcome_uncertain' });
    } catch (error) {
      if (error?.code === 'session_ownership_ambiguous') throw error;
      this.#markUncertain({ attemptId, operation: 'release' });
      return Object.freeze({ status: 'outcome_uncertain' });
    } finally {
      this.#operationInProgress = false;
    }
  }

  transferExclusiveLease() {
    throw fault('lease_transfer_unavailable');
  }

  #assertReady() {
    if (this.#uncertain) throw fault('outcome_uncertain');
    if (this.#operationInProgress) throw fault('operation_in_progress');
    if (this.#leaseReleased) throw fault('lease_released');
    if (this.#sessionStopped) throw fault('session_stopped');
    if (!this.#ownershipVerified) throw fault('session_ownership_ambiguous');
  }

  #assertCurrentPolicy(request) {
    if (this.#policy.expiresAt <= this.#time()) throw fault('policy_expired');
    if (request.policyRevision !== this.#policy.revision) throw fault('policy_changed');
    if (request.actionHash !== hashComputerUseAction(request.action)) throw fault('action_changed');
    if (!this.#policy.allowedTargets.some(target =>
      target.identity === request.target.identity && target.windowId === request.target.windowId)) {
      throw fault('target_not_allowed');
    }
    if (!this.#policy.allowedActionKinds.includes(request.action.kind)) throw fault('action_not_allowed');
  }

  async #refreshOwnership() {
    try {
      this.#ownershipVerified = (await this.#backend.verifySessionOwnership({
        sessionId: this.#sessionId,
        ownershipProof: this.#ownershipProof
      })) === true;
    } catch {
      this.#ownershipVerified = false;
    }
    return this.#ownershipVerified;
  }

  #markUncertain(pending) {
    this.#uncertain = Object.freeze(pending);
  }

  #request(requestId) {
    const request = this.#requests.get(requestId);
    if (!request) throw fault('unknown_authorization');
    return request;
  }

  #time() {
    const value = this.#now();
    if (!Number.isFinite(value)) throw fault('invalid_clock');
    return value;
  }

  #safeRejectReason(reason) {
    return ['target_changed', 'window_changed', 'action_changed', 'policy_changed',
      'profile_changed', 'expired', 'ownership_ambiguous', 'lease_unavailable'].includes(reason);
  }
}
