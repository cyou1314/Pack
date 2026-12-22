import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Muse, createIdempotencyKey } from '../bridge.mjs';

// Property tests for the one rule that keeps a lost create from being billed
// twice: a paid POST /v1/jobs is keyed by (task, attempt, fence). The bridge
// retries a lost create inside the same persisted attempt and fence, so the
// key repeats and the provider returns the job it already created. A new
// attempt or fence is a deliberate rerun and must not be swallowed.
//
// No network, no real account, no payment: the provider below is a model that
// dedupes on Idempotency-Key and counts what it would have billed.

// Deterministic generator, so a failure is reproducible.
function rng(seed) {
  let s = seed >>> 0;
  return () => {
    s = (s + 0x6d2b79f5) >>> 0;
    let t = s;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function sample(rand) {
  return {
    taskId: 1 + Math.floor(rand() * 1e9),
    attempt: 1 + Math.floor(rand() * 64),
    fence: 1 + Math.floor(rand() * 4096),
  };
}

const CREATE = { kind: 'chat', prompt: 'task content that must never reach the key', account: 'absent' };

function makeProvider() {
  const byKey = new Map();
  const state = { billed: 0, creates: 0, keys: [], drop: new Map() };
  state.fetch = async (url, opt = {}) => {
    assert.match(String(url), /\/v1\/jobs$/);
    assert.equal(opt.method, 'POST');
    const key = opt.headers?.['idempotency-key'];
    assert.ok(key, 'a paid create must carry an idempotency key');
    state.creates++;
    state.keys.push(key);
    if (!byKey.has(key)) { byKey.set(key, `job-${byKey.size}`); state.billed++; }
    // The job exists and was billed, but the answer is lost in transit.
    if ((state.drop.get(key) || 0) > 0) { state.drop.set(key, state.drop.get(key) - 1); throw new TypeError('fetch failed'); }
    return new Response(JSON.stringify({ jobs: [{ id: byKey.get(key) }] }), { status: 200, headers: { 'content-type': 'application/json' } });
  };
  return state;
}

// The bridge retries the create in the same phase, with the same persisted
// attempt and fence, until it gets an answer; the key is derived again on
// every attempt, exactly as the bridge derives it. recovery.test.mjs drives
// that real loop; this file pins the request and the key.
async function createWithRetry(muse, t, retries) {
  let failure;
  for (let i = 0; i < retries; i++) {
    try { return await muse.request('/v1/jobs', 'POST', CREATE, createIdempotencyKey(t.taskId, t.attempt, t.fence)); }
    catch (e) { failure = e; }
  }
  throw failure;
}

async function withProvider(provider, body) {
  const original = globalThis.fetch;
  globalThis.fetch = provider.fetch;
  try { return await body(new Muse('fake-key')); }
  finally { globalThis.fetch = original; }
}

test('every retry of one create carries the same derived key and is billed once', async () => {
  const rand = rng(20261222);
  for (let i = 0; i < 500; i++) {
    const t = sample(rand);
    const key = createIdempotencyKey(t.taskId, t.attempt, t.fence);
    const provider = makeProvider();
    const lost = Math.floor(rand() * 4); // 0..3 lost answers for the same create
    provider.drop.set(key, lost);

    const result = await withProvider(provider, muse => createWithRetry(muse, t, 8));

    assert.equal(result.jobs[0].id, 'job-0');
    assert.equal(provider.billed, 1, 'a retry inside one attempt and fence must not bill twice');
    assert.equal(provider.creates, lost + 1);
    assert.ok(provider.keys.every(seen => seen === key), 'every retry must repeat the key');
  }
});

test('a new attempt, a new fence or another task is a deliberate rerun, not a duplicate', async () => {
  const rand = rng(7);
  for (let i = 0; i < 500; i++) {
    const t = sample(rand);
    const provider = makeProvider();

    await withProvider(provider, async muse => {
      const first = await muse.request('/v1/jobs', 'POST', CREATE, createIdempotencyKey(t.taskId, t.attempt, t.fence));
      const retry = await muse.request('/v1/jobs', 'POST', CREATE, createIdempotencyKey(t.taskId, t.attempt, t.fence));
      const nextAttempt = await muse.request('/v1/jobs', 'POST', CREATE, createIdempotencyKey(t.taskId, t.attempt + 1, t.fence));
      const nextFence = await muse.request('/v1/jobs', 'POST', CREATE, createIdempotencyKey(t.taskId, t.attempt, t.fence + 1));
      const otherTask = await muse.request('/v1/jobs', 'POST', CREATE, createIdempotencyKey(t.taskId + 1, t.attempt, t.fence));
      assert.equal(retry.jobs[0].id, first.jobs[0].id);
      assert.notEqual(nextAttempt.jobs[0].id, first.jobs[0].id);
      assert.notEqual(nextFence.jobs[0].id, first.jobs[0].id);
      assert.notEqual(otherTask.jobs[0].id, first.jobs[0].id);
    });

    assert.equal(provider.billed, 4, 'only the reruns are billed');
  }
});

test('the key is a pure function of task, attempt and fence', () => {
  const rand = rng(1);
  const seen = new Map();
  for (let i = 0; i < 5000; i++) {
    const t = sample(rand);
    const key = createIdempotencyKey(t.taskId, t.attempt, t.fence);
    assert.equal(key, createIdempotencyKey(t.taskId, t.attempt, t.fence), 'a retry must derive the same key');
    assert.match(key, /^pack-task-\d+-attempt-\d+-fence-\d+$/);
    assert.ok(!key.includes(CREATE.prompt) && !key.includes(CREATE.account), 'the key must carry ids only');

    const triple = `${t.taskId}|${t.attempt}|${t.fence}`;
    const previous = seen.get(key);
    assert.ok(previous === undefined || previous === triple, 'distinct triples must not share a key');
    seen.set(key, triple);

    assert.notEqual(createIdempotencyKey(t.taskId + 1, t.attempt, t.fence), key);
    assert.notEqual(createIdempotencyKey(t.taskId, t.attempt + 1, t.fence), key);
    assert.notEqual(createIdempotencyKey(t.taskId, t.attempt, t.fence + 1), key);
  }
});

test('the key format is locked, so an in-flight retry is never mistaken for a new create', () => {
  assert.equal(createIdempotencyKey(9876, 1, 1), 'pack-task-9876-attempt-1-fence-1');
});

test('a status read carries no idempotency key', async () => {
  const calls = [];
  const original = globalThis.fetch;
  globalThis.fetch = async (url, opt = {}) => {
    calls.push({ url: String(url), headers: opt.headers || {} });
    return new Response(JSON.stringify({ key: { scope: 'generate' } }), { status: 200, headers: { 'content-type': 'application/json' } });
  };
  try {
    const status = await new Muse('fake-key').request('/v1/status');
    assert.equal(status.key.scope, 'generate');
  } finally { globalThis.fetch = original; }
  assert.equal(calls.length, 1);
  assert.equal(calls[0].headers['idempotency-key'], undefined);
});
