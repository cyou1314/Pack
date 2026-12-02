import { DesktopPolicyError, isDesktopTarget, isDesktopTargetId } from './session-policy.mjs';

const OBSERVE = ['readAX', 'captureWindow'];
const CHANGE = ['click', 'typeText', 'pressKey'];
const METHODS = [...OBSERVE, ...CHANGE];
const KEYS = new Set(['Tab', 'Escape', 'ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight']);
const MAX_AX_NODES = 200;
const MAX_AX_DEPTH = 8;
const MAX_SCREEN_BYTES = 2 * 1024 * 1024;

const deny = code => { throw new DesktopPolicyError(code); };
const shortString = (value, limit) => typeof value === 'string' && Buffer.byteLength(value) <= limit;

export function prepareDesktopOperation(action, target, parameters) {
  if (!METHODS.includes(action) || !isDesktopTargetId(target)) deny('invalid_desktop_operation');
  const params = parameters ?? {};
  if (typeof params !== 'object' || Array.isArray(params)) deny('invalid_desktop_operation');
  const keys = Object.keys(params);
  if (action === 'click') {
    if (keys.length !== 2 || !['x', 'y'].every(key => Object.hasOwn(params, key) &&
        Number.isSafeInteger(params[key]) && params[key] >= 0 && params[key] < 4096))
      deny('invalid_desktop_operation');
    return Object.freeze({ x: params.x, y: params.y });
  }
  if (action === 'typeText') {
    if (keys.length !== 1 || !Object.hasOwn(params, 'text') || !shortString(params.text, 4096) ||
        !params.text || /[\x00-\x1f\x7f]/.test(params.text)) deny('invalid_desktop_operation');
    return Object.freeze({ text: params.text });
  }
  if (action === 'pressKey') {
    if (keys.length !== 1 || !Object.hasOwn(params, 'key') || !KEYS.has(params.key))
      deny('invalid_desktop_operation');
    return Object.freeze({ key: params.key });
  }
  if (keys.length) deny('invalid_desktop_operation');
  return Object.freeze({});
}

function targetSnapshot(value) {
  if (!value) return null;
  const { appId, windowId, instanceId, width, height } = value;
  if (!isDesktopTarget({ appId, windowId, instanceId }) ||
      ![width, height].every(size => Number.isSafeInteger(size) && size > 0 && size <= 16384))
    deny('invalid_driver_target');
  return Object.freeze({ appId, windowId, instanceId, width, height });
}

function boundedAX(root) {
  let count = 0;
  function copy(node, depth) {
    if (++count > MAX_AX_NODES || depth > MAX_AX_DEPTH || !node ||
        !shortString(node.role, 64) || !shortString(node.label ?? '', 256) ||
        !Array.isArray(node.children) || node.children.length > MAX_AX_NODES)
      deny('desktop_output_limit');
    return Object.freeze({ role: node.role, label: node.label ?? '',
      children: Object.freeze(Array.from(node.children, child => copy(child, depth + 1))) });
  }
  return copy(root, 1);
}

function boundedCapture(output, target) {
  const { width, height, rgba } = output ?? {};
  if (!Number.isSafeInteger(width) || width < 1 || width > Math.min(target.width, 2048) ||
      !Number.isSafeInteger(height) || height < 1 || height > Math.min(target.height, 2048) ||
      !(rgba instanceof Uint8Array) || rgba.byteLength !== width * height * 4 ||
      rgba.byteLength > MAX_SCREEN_BYTES) deny('desktop_output_limit');
  return Object.freeze({ width, height, rgba: Buffer.from(rgba) });
}

// Trusted adapters implement only named operations. A real adapter must also
// pin the window/process identity at the platform call and own its descendants.
export class ComputerUseDriver {
  #backend;
  #capabilities;
  #operation = null;

  constructor(backend) {
    const actions = backend?.capabilities;
    if (backend?.kind !== 'simulated' || !Array.isArray(actions) || !actions.length ||
        actions.length > METHODS.length || new Set(actions).size !== actions.length ||
        !Array.from(actions).every(action => METHODS.includes(action) &&
          typeof backend[action] === 'function') ||
        !['health', 'start', 'resolveTarget', 'stop'].every(method => typeof backend[method] === 'function'))
      deny('desktop_driver_disabled');
    this.#backend = backend;
    this.#capabilities = Object.freeze({
      observe: Object.freeze(OBSERVE.filter(action => actions.includes(action))),
      change: Object.freeze(CHANGE.filter(action => actions.includes(action))),
    });
  }

  capabilities() { return this.#capabilities; }
  health(options) { return this.#backend.health(options); }
  start(options) { return this.#backend.start(options); }

  async resolveTarget(selector, options) {
    if (!isDesktopTargetId(selector) || options.signal.aborted) return null;
    const actual = targetSnapshot(await this.#backend.resolveTarget(selector, options));
    return actual?.windowId === selector ? actual : null;
  }

  async execute(request) {
    const { action, target, assertCurrent } = request;
    const supported = this.#capabilities.observe.includes(action) || this.#capabilities.change.includes(action);
    if (!supported || this.#operation) deny('desktop_driver_operation_denied');
    const parameters = prepareDesktopOperation(action, target.windowId, request.parameters);
    const controller = new AbortController();
    const signal = AbortSignal.any([controller.signal, request.signal]);
    this.#operation = controller;
    try {
      const actual = await this.resolveTarget(target.windowId, { signal });
      if (!actual || actual.appId !== target.appId || actual.instanceId !== target.instanceId ||
          actual.width !== target.width || actual.height !== target.height ||
          (action === 'click' && (parameters.x >= actual.width || parameters.y >= actual.height)))
        deny('desktop_target_changed');
      const beforeEffect = () => {
        if (signal.aborted) deny('session_inactive');
        assertCurrent();
      };
      beforeEffect();
      const result = await this.#backend[action](Object.freeze({ ...request,
        target: actual, signal, parameters, assertCurrent: beforeEffect }));
      beforeEffect();
      const current = await this.resolveTarget(target.windowId, { signal });
      beforeEffect();
      if (!current || current.appId !== target.appId || current.instanceId !== target.instanceId)
        deny('desktop_target_changed');
      if (action === 'readAX') return boundedAX(result);
      if (action === 'captureWindow') return boundedCapture(result, actual);
      if (result !== true) deny('desktop_action_unconfirmed');
      return Object.freeze({ applied: true });
    } finally {
      this.#operation = null;
    }
  }

  cancel() { this.#operation?.abort(); }
  stop(options) {
    this.cancel();
    return this.#backend.stop(options);
  }
}
