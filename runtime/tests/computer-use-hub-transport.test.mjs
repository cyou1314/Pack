import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createDesktopHubTransport, isDesktopHubURL } from '../computer-use/hub-transport.mjs';

const memberToken = 'pk-mem-synthetic_test_token';
const claimToken = 'synthetic_claim';
const taskId = 19;
const generation = 'a'.repeat(32);
const acquire = { task_id: taskId, claim_token: claimToken, fenced: true };
const proof = { task_id: taskId, claim_token: claimToken, generation };
const options = () => ({ signal: new AbortController().signal });
function fixture(reply, overrides = {}) {
  const requests = [];
  const call = createDesktopHubTransport({ hubURL: 'http://127.0.0.1:8794/mcp',
    memberToken, taskId, claimToken, ...overrides,
    fetchImpl: async (url, init) => {
      assert.equal(url, 'http://127.0.0.1:8794/mcp');
      assert.equal(init.redirect, 'error');
      assert.equal(init.headers.Authorization, 'Bearer ' + memberToken);
      const request = JSON.parse(init.body);
      requests.push(request);
      if (request.method === 'initialize') return Response.json({
        jsonrpc: '2.0', id: request.id, result: { protocolVersion: '2025-03-26' },
      }, { headers: { 'Mcp-Session-Id': 'fixture-session' } });
      assert.equal(init.headers['Mcp-Session-Id'], 'fixture-session');
      if (request.method === 'notifications/initialized') return new Response(null, { status: 202 });
      return reply(request, init);
    } });
  return { call, requests };
}
const rpc = (request, result) => Response.json({ jsonrpc: '2.0', id: request.id,
  result: { structuredContent: result } });

test('desktop transport accepts only Pack Hub endpoint shape', () => {
  for (const url of ['http://127.0.0.1:8794/mcp', 'http://localhost:8794/mcp',
    'http://[::1]:8794/mcp', 'https://fixture.pinggy-free.link/mcp']) assert.ok(isDesktopHubURL(url));
  for (const url of ['http://127.0.0.1:9000/mcp','https://pinggy-free.link/mcp',
    'https://fixture.pinggy-free.link.evil.test/mcp','https://a@fixture.pinggy-free.link/mcp',
    'https://fixture.pinggy-free.link/mcp?token=x','http://127.0.0.1:8794/a/../mcp',
    'http://127.0.0.1:8794/mcp#']) assert.equal(isDesktopHubURL(url), false, url);
});

test('only exact scoped coordination requests are sent; replies are metadata only', async () => {
  const { call, requests } = fixture(req => rpc(req, req.params.name === 'desktop_release'
    ? { held: false, released: true, was_task_id: taskId, private: 'never-return' }
    : { held: true, fenced: true, verified: true, task_id: taskId, holder: 'agent',
      generation, private: 'never-return' }));
  await assert.rejects(call('room_post', acquire, options()), { code: 'hub_authorization_lost' });
  await assert.rejects(call('desktop_acquire', {...acquire, task_id: 20}, options()), { code: 'hub_authorization_lost' });
  await assert.rejects(call('desktop_acquire', {...acquire, body: 'private'}, options()), { code: 'hub_authorization_lost' });
  assert.equal(requests.length, 0);
  assert.deepEqual(await call('desktop_acquire', acquire, options()), {
    held: true, fenced: true, task_id: taskId, generation, idempotent: false });
  assert.deepEqual(await call('desktop_status', proof, options()), {
    held: true, verified: true, fenced: true, task_id: taskId, holder: 'agent', generation });
  assert.deepEqual(await call('desktop_release', proof, options()), {
    held: false, released: true, was_task_id: taskId });
  assert.deepEqual(requests.filter(x => x.method === 'tools/call').map(x => x.params.name),
    ['desktop_acquire','desktop_status','desktop_release']);
});

test('SSE replies are matched by exact JSON-RPC id', async () => {
  const { call } = fixture(req => new Response('event: message\ndata: ' + JSON.stringify({
    jsonrpc: '2.0', id: req.id, result: { content: [{ type: 'text', text: JSON.stringify({
      held: true, fenced: true, task_id: taskId, generation }) }] } }) + '\n\n',
    { headers: { 'Content-Type': 'text/event-stream' } }));
  assert.equal((await call('desktop_acquire', acquire, options())).generation, generation);
});

test('ambiguous failure, wrong RPC id and oversized response never retry or leak', async () => {
  for (const reply of [
    () => { throw Error('private-token'); },
    req => Response.json({ jsonrpc: '2.0', id: req.id + 1, result: {} }),
    () => new Response('x'.repeat(65537), { headers: {'Content-Type':'application/json'} }),
    req => rpc(req, { held: true, fenced: true, task_id: taskId + 1, generation }),
  ]) {
    const { call, requests } = fixture(reply);
    await assert.rejects(call('desktop_acquire', acquire, options()), { message: 'hub_authorization_lost' });
    assert.equal(requests.filter(x => x.method === 'tools/call').length, 1);
  }
});

test('stop cancels the active transport and forbids concurrent tool calls', async () => {
  let entered;
  const started = new Promise(resolve => { entered = resolve; });
  const { call, requests } = fixture((_req, { signal }) => new Promise((_, reject) => {
    entered();
    signal.addEventListener('abort', () => reject(Error('private')), { once: true });
  }));
  const controller = new AbortController();
  const pending = call('desktop_acquire', acquire, { signal: controller.signal });
  await started;
  await assert.rejects(call('desktop_status', proof, options()), { code: 'hub_authorization_lost' });
  controller.abort();
  await assert.rejects(pending, { code: 'hub_authorization_lost' });
  assert.equal(requests.filter(x => x.method === 'tools/call').length, 1);
});

test('transport deadline aborts a hanging request without automatic resend', async () => {
  const { call, requests } = fixture((_req, { signal }) => new Promise((_, reject) => {
    signal.addEventListener('abort', () => reject(Error('private')), { once: true });
  }), { timeoutMs: 100 });
  // Keep the test process alive while the unref'd AbortSignal timer runs.
  const keep = setInterval(() => {}, 1000);
  try { await assert.rejects(call('desktop_acquire', acquire, options()), { code: 'hub_authorization_lost' }); }
  finally { clearInterval(keep); }
  assert.equal(requests.filter(x => x.method === 'tools/call').length, 1);
});
