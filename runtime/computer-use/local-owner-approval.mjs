import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { ComputerUseAuthorization } from './authorization.mjs';

export const LOCAL_OWNER_APPROVAL_PROTOCOL = 'pack.computer-use.local-owner-approval.v1';
export const DEFAULT_LOCAL_OWNER_APPROVAL_SOCKET = path.join(
  os.homedir(), '.pack', 'computer-use-owner.sock'
);
const MAX_ACTION_BYTES = 16 * 1024;
const MAX_REQUEST_BYTES = 24 * 1024;
const MAX_RESPONSE_BYTES = 4 * 1024;
const MAX_APPROVAL_MS = 5 * 60 * 1000;

function fault(code) {
  const error = new Error(code);
  error.code = code;
  return error;
}

function hasExactKeys(value, expected) {
  return value !== null && typeof value === 'object' && !Array.isArray(value) &&
    Object.keys(value).sort().join('\0') === [...expected].sort().join('\0');
}

function validIdentifier(value) {
  return typeof value === 'string' && value.length > 0 && value.length <= 256 &&
    value.trim() === value;
}

function validateJson(value, depth = 0) {
  if (depth > 32) throw fault('invalid_local_approval_preview');
  if (value === null || typeof value === 'string' || typeof value === 'boolean') return;
  if (typeof value === 'number' && Number.isFinite(value)) return;
  if (Array.isArray(value)) {
    for (const item of value) validateJson(item, depth + 1);
    return;
  }
  if (!value || typeof value !== 'object') throw fault('invalid_local_approval_preview');
  const prototype = Object.getPrototypeOf(value);
  if (prototype !== Object.prototype && prototype !== null) throw fault('invalid_local_approval_preview');
  for (const key of Object.keys(value)) {
    if (['__proto__', 'constructor', 'prototype'].includes(key)) {
      throw fault('invalid_local_approval_preview');
    }
    validateJson(value[key], depth + 1);
  }
}

function validatePreview(preview, now) {
  if (!hasExactKeys(preview, ['requestId', 'binding', 'target', 'action']) ||
      !validIdentifier(preview.requestId) ||
      !hasExactKeys(preview.binding, [
        'runId', 'profileId', 'policyRevision', 'targetIdentity', 'windowId', 'actionHash', 'expiresAt'
      ]) ||
      !hasExactKeys(preview.target, ['identity', 'windowId'])) {
    throw fault('invalid_local_approval_preview');
  }
  for (const field of ['runId', 'profileId', 'policyRevision', 'targetIdentity', 'windowId']) {
    if (!validIdentifier(preview.binding[field])) throw fault('invalid_local_approval_preview');
  }
  if (!validIdentifier(preview.target.identity) || !validIdentifier(preview.target.windowId) ||
      preview.binding.targetIdentity !== preview.target.identity ||
      preview.binding.windowId !== preview.target.windowId ||
      typeof preview.binding.actionHash !== 'string' || !/^[a-f0-9]{64}$/.test(preview.binding.actionHash) ||
      !Number.isSafeInteger(preview.binding.expiresAt) || preview.binding.expiresAt <= now ||
      preview.binding.expiresAt - now > MAX_APPROVAL_MS ||
      !preview.action || typeof preview.action !== 'object' || Array.isArray(preview.action) ||
      typeof preview.action.kind !== 'string' || !preview.action.kind.trim()) {
    throw fault('invalid_local_approval_preview');
  }
  validateJson(preview.action);
  if (Buffer.byteLength(JSON.stringify(preview.action), 'utf8') > MAX_ACTION_BYTES) {
    throw fault('invalid_local_approval_preview');
  }
}

function parseResponse(buffer, preview) {
  let response;
  try { response = JSON.parse(buffer.toString('utf8')); }
  catch { throw fault('invalid_local_approval_response'); }
  if (!hasExactKeys(response, ['protocol', 'type', 'requestId', 'actionHash', 'approved']) ||
      response.protocol !== LOCAL_OWNER_APPROVAL_PROTOCOL || response.type !== 'approval_decision' ||
      response.requestId !== preview.requestId ||
      response.actionHash !== preview.binding.actionHash || typeof response.approved !== 'boolean') {
    throw fault('invalid_local_approval_response');
  }
  return response.approved;
}

/**
 * Build the owner-review callback used by ComputerUseAuthorization.open().
 * It transports only the exact immutable preview to Pack's same-user Unix
 * socket. Missing UI, malformed replies, disconnects, and timeouts reject by
 * throwing; the authorization gate then fails closed.
 */
export function createPackLocalOwnerApprovalCallback({
  socketPath = DEFAULT_LOCAL_OWNER_APPROVAL_SOCKET,
  connectTimeoutMs = 5_000,
  now = () => Date.now()
} = {}) {
  if (typeof socketPath !== 'string' || !path.isAbsolute(socketPath) ||
      typeof now !== 'function' || !Number.isSafeInteger(connectTimeoutMs) ||
      connectTimeoutMs < 1 || connectTimeoutMs > 30_000) {
    throw fault('invalid_local_approval_configuration');
  }

  return async preview => {
    const currentTime = now();
    if (!Number.isFinite(currentTime)) throw fault('invalid_clock');
    validatePreview(preview, currentTime);

    const request = {
      protocol: LOCAL_OWNER_APPROVAL_PROTOCOL,
      type: 'approval_request',
      requestId: preview.requestId,
      binding: preview.binding,
      target: preview.target,
      action: preview.action
    };
    const encoded = Buffer.from(`${JSON.stringify(request)}\n`, 'utf8');
    if (encoded.length > MAX_REQUEST_BYTES) throw fault('local_approval_request_too_large');

    const remainingMs = preview.binding.expiresAt - currentTime;
    const timeoutMs = Math.min(remainingMs, MAX_APPROVAL_MS);
    return new Promise((resolve, reject) => {
      const socket = net.createConnection({ path: socketPath });
      let settled = false;
      let buffer = Buffer.alloc(0);
      const finish = (error, value) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        socket.destroy();
        if (error) reject(error);
        else resolve(value);
      };
      let timer = setTimeout(() => finish(fault('local_owner_approval_unavailable')), connectTimeoutMs);
      socket.once('connect', () => {
        clearTimeout(timer);
        timer = setTimeout(() => finish(fault('local_owner_approval_timeout')), timeoutMs);
        if (preview.binding.expiresAt <= now()) {
          finish(fault('authorization_expired'));
          return;
        }
        socket.write(encoded);
      });
      socket.on('data', chunk => {
        buffer = Buffer.concat([buffer, chunk]);
        if (buffer.length > MAX_RESPONSE_BYTES) {
          finish(fault('invalid_local_approval_response'));
          return;
        }
        const newline = buffer.indexOf(0x0a);
        if (newline < 0) return;
        if (newline !== buffer.length - 1) {
          finish(fault('invalid_local_approval_response'));
          return;
        }
        try { finish(null, parseResponse(buffer.subarray(0, newline), preview)); }
        catch (error) { finish(error); }
      });
      socket.once('error', () => finish(fault('local_owner_approval_unavailable')));
      socket.once('end', () => {
        if (!settled) finish(fault('local_owner_approval_unavailable'));
      });
    });
  };
}

/**
 * Open the existing authorization gate using Pack's native local approval UI.
 * Backend policy remains enforced by ComputerUseAuthorization; caller-supplied
 * guard strings or method lookalikes cannot authorize an arbitrary backend.
 */
export async function openWithPackLocalOwnerUI({
  backend, policy, profile, now = () => Date.now(), socketPath, connectTimeoutMs = 5_000
}) {
  const requestLocalOwnerApproval = createPackLocalOwnerApprovalCallback({
    ...(socketPath ? { socketPath } : {}), connectTimeoutMs, now
  });
  return ComputerUseAuthorization.open({ backend, policy, profile, now, requestLocalOwnerApproval });
}
