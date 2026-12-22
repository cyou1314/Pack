import { DesktopPolicyError } from './session-policy.mjs';

const deny = () => { throw new DesktopPolicyError('hub_authorization_lost'); };
const generationOK = value => typeof value === 'string' && /^[a-f0-9]{32}$/.test(value);
const tokenOK = value => typeof value === 'string' && /^pk-mem-[A-Za-z0-9_-]{9,505}$/.test(value);
const MAX_REPLY_BYTES = 64 * 1024;

// Mirror PackHubURLPolicy: a fixed local endpoint or the existing HTTPS
// discovery domain. No discovery, redirects, query, userinfo or alternate path.
export function isDesktopHubURL(raw) {
  if (typeof raw !== 'string' || raw !== raw.trim() ||
      !/^https?:\/\/[^/?#]+\/mcp$/.test(raw) || /[\\\s@]/.test(raw)) return false;
  try {
    const u = new URL(raw);
    if (u.username || u.password || u.pathname !== '/mcp' || u.search || u.hash) return false;
    return (u.protocol === 'http:' && ['127.0.0.1', 'localhost', '[::1]'].includes(u.hostname)
      && u.port === '8794') || (u.protocol === 'https:' && u.hostname.endsWith('.pinggy-free.link')
      && u.hostname !== '.pinggy-free.link' && !u.port);
  } catch { return false; }
}

async function responseBytes(response, signal) {
  if (!response.body) deny();
  const reader = response.body.getReader();
  const chunks = [];
  let bytes = 0;
  try {
    for (;;) {
      signal.throwIfAborted();
      const { done, value } = await reader.read();
      if (done) break;
      bytes += value.byteLength;
      if (bytes > MAX_REPLY_BYTES) deny();
      chunks.push(Buffer.from(value));
    }
    signal.throwIfAborted();
    return Buffer.concat(chunks, bytes).toString('utf8');
  } finally {
    // Do not wait on a remote peer to acknowledge cancellation.
    void reader.cancel().catch(() => {});
    reader.releaseLock();
  }
}

function rpcReply(text, id, contentType) {
  let messages;
  if (contentType.includes('text/event-stream')) {
    messages = text.split(/\r?\n\r?\n/).flatMap(event => {
      const lines = event.split(/\r?\n/).filter(line => line.startsWith('data:'));
      return lines.length ? [JSON.parse(lines.map(line => line.slice(5).trimStart()).join('\n'))] : [];
    });
  } else if (contentType.includes('application/json')) {
    messages = [JSON.parse(text)];
  } else deny();
  const replies = messages.filter(message => message?.jsonrpc === '2.0' && message.id === id);
  if (replies.length !== 1 || replies[0].error || !replies[0].result ||
      typeof replies[0].result !== 'object') deny();
  return replies[0].result;
}

function toolResult(result) {
  if (result.isError === true) deny();
  const object = result.structuredContent ??
    (Array.isArray(result.content) && result.content.length === 1 &&
      result.content[0]?.type === 'text' ? JSON.parse(result.content[0].text) : null);
  if (!object || typeof object !== 'object' || Array.isArray(object)) deny();
  return object;
}

// Trusted local caller supplies the existing member credential and exact task
// claim. No task claim is created here. No provider or Agent gets this closure.
// Each tool request is sent at most once; transport failure never retries it.
export function createDesktopHubTransport({ hubURL, memberToken, taskId, claimToken,
  timeoutMs = 2000, fetchImpl = fetch } = {}) {
  if (!isDesktopHubURL(hubURL) || !tokenOK(memberToken) ||
      !Number.isSafeInteger(taskId) || taskId < 1 ||
      typeof claimToken !== 'string' || !/^[A-Za-z0-9_-]{1,128}$/.test(claimToken) ||
      !Number.isSafeInteger(timeoutMs) || timeoutMs < 1 || timeoutMs > 5000 ||
      typeof fetchImpl !== 'function') deny();
  const endpoint = new URL(hubURL).href;
  let sessionId, protocolVersion, initialized = false, busy = false, id = 0;

  async function post(body, signal, notification = false) {
    signal.throwIfAborted();
    const response = await fetchImpl(endpoint, { method: 'POST', redirect: 'error',
      cache: 'no-store', signal, headers: {
        Authorization: 'Bearer ' + memberToken,
        'Content-Type': 'application/json', Accept: 'application/json, text/event-stream',
        ...(sessionId ? { 'Mcp-Session-Id': sessionId } : {}),
        ...(protocolVersion ? { 'MCP-Protocol-Version': protocolVersion } : {}),
      }, body: JSON.stringify(body) });
    signal.throwIfAborted();
    if (response.status !== (notification ? 202 : 200)) {
      void response.body?.cancel().catch(() => {});
      deny();
    }
    const sid = response.headers.get('mcp-session-id');
    if (sid !== null && (!/^[A-Za-z0-9_-]{1,256}$/.test(sid) ||
        (sessionId && sid !== sessionId))) {
      void response.body?.cancel().catch(() => {});
      deny();
    }
    if (sid !== null) sessionId = sid;
    if (notification) {
      void response.body?.cancel().catch(() => {});
      return;
    }
    return rpcReply(await responseBytes(response, signal), body.id,
      response.headers.get('content-type') ?? '');
  }

  return async function callHub(method, args, { signal } = {}) {
    if (busy || !(signal instanceof AbortSignal) || signal.aborted ||
        !args || args.task_id !== taskId || args.claim_token !== claimToken) deny();
    const acquiring = method === 'desktop_acquire';
    const verifying = method === 'desktop_status';
    if ((!acquiring && !verifying && method !== 'desktop_release') ||
        Object.keys(args).sort().join(',') !== (acquiring ? 'claim_token,fenced,task_id' :
          'claim_token,generation,task_id') ||
        (acquiring ? args.fenced !== true : !generationOK(args.generation))) deny();
    const request = acquiring ? { task_id: taskId, claim_token: claimToken, fenced: true } :
      { task_id: taskId, claim_token: claimToken, generation: args.generation };
    busy = true;
    const deadline = performance.now() + timeoutMs;
    const combined = AbortSignal.any([signal, AbortSignal.timeout(timeoutMs)]);
    try {
      if (!initialized) {
        const hello = await post({ jsonrpc: '2.0', id: ++id, method: 'initialize',
          params: { protocolVersion: '2025-03-26', capabilities: {},
            clientInfo: { name: 'pack-desktop', version: '1.0' } } }, combined);
        if (!['2025-03-26', '2025-06-18', '2025-11-25'].includes(hello.protocolVersion)) deny();
        protocolVersion = hello.protocolVersion;
        await post({ jsonrpc: '2.0', method: 'notifications/initialized' }, combined, true);
        initialized = true;
      }
      const wire = await post({ jsonrpc: '2.0', id: ++id, method: 'tools/call',
        params: { name: method, arguments: request } }, combined);
      if (combined.aborted || performance.now() >= deadline) deny();
      const result = toolResult(wire);
      // Return only coordination metadata, not arbitrary content or error text.
      if (acquiring) {
        if (result.held !== true || result.fenced !== true || result.task_id !== taskId ||
            !generationOK(result.generation)) deny();
        return Object.freeze({ held: true, fenced: true, task_id: taskId,
          generation: result.generation, idempotent: result.idempotent === true });
      }
      if (verifying) {
        if (result.held !== true || result.verified !== true || result.fenced !== true ||
            result.task_id !== taskId || result.generation !== request.generation ||
            typeof result.holder !== 'string' || !result.holder || result.holder.length > 128) deny();
        return Object.freeze({ held: true, verified: true, fenced: true, task_id: taskId,
          holder: result.holder, generation: result.generation });
      }
      if (result.held !== false || typeof result.released !== 'boolean' ||
          (result.released && result.was_task_id !== taskId)) deny();
      return Object.freeze({ held: false, released: result.released,
        ...(result.released ? { was_task_id: taskId } : {}) });
    } catch {
      // No raw URL, token, claim, response or transport diagnostic escapes.
      deny();
    } finally {
      busy = false;
    }
  };
}
