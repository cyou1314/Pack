import { test } from 'node:test';
import assert from 'node:assert/strict';
import { DesktopHubSession } from '../computer-use/hub-session.mjs';
const identity = {profileId:'f178af32-985e-4ca5-947a-89cc4aab21fa',taskId:17,member:'agent-a'};
const target = { appId: 'com.example.Fixture', windowId: 'window-1', instanceId: 'instance-1' };
const grant = {...identity,allowedTarget:target,allowedActions:['readAX'],
  durationMs:1000,maxActions:5};
const generation = 'a'.repeat(32);
const proof = {verified:true,held:true,task_id:17,holder:'agent-a',generation};
const request = {...identity,...target,action:'readAX'};
const make = verify => new DesktopHubSession({grant,generation,verify});

test('fresh proof required before every action', async () => {
  let calls=0;
  const session=make(async binding => {
    calls++;
    assert.deepEqual(binding,{taskId:17,member:'agent-a',generation});
    return proof;
  });
  for(let i=0;i<2;i++) {
    const op=await session.begin(request);
    session.finish(op.ticket);
  }
  assert.equal(calls,2);
});

test('malformed, stale or wrong proofs revoke session without retry', async () => {
  for(const response of [null,{held:true},{...proof,generation:'b'.repeat(32)},
    {...proof,holder:'other'},{...proof,task_id:18}]) {
    let calls=0;
    const session=make(async()=>{calls++;return response;});
    await assert.rejects(session.begin(request),{code:'hub_authorization_lost'});
    await assert.rejects(session.begin(request),{code:'session_inactive'});
    assert.equal(calls,1);
    assert.equal(session.status().revoked,true);
  }
});

test('transport failure while working aborts and drains; no raw error leaks', async () => {
  let fail=false;
  const session=make(async()=>{if(fail)throw Error('private-token');return proof;});
  const op=await session.begin(request);
  fail=true;
  await assert.rejects(session.revalidate(),{message:'hub_authorization_lost'});
  assert.equal(op.signal.aborted,true);
  assert.equal(session.status().phase,'draining');
  session.finish(op.ticket);
  assert.equal(session.status().phase,'idle');
});

test('stop while verification pending never returns a ticket', async () => {
  let resolve;
  const session=make(()=>new Promise(r=>{resolve=r;}));
  const pending=session.begin(request);
  await assert.rejects(session.begin(request),{code:'verification_busy'});
  session.stop();
  await assert.rejects(pending,{code:'hub_authorization_lost'});
  resolve(proof);
  assert.equal(session.status().phase,'idle');
});

test('unresponsive transport times out, aborts, and revokes without retry', async () => {
  let signal, calls = 0;
  const session = new DesktopHubSession({ grant, generation, verificationTimeoutMs: 10,
    verify: (_binding, options) => {
      calls++;
      signal = options.signal;
      return new Promise(() => {});
    } });
  await assert.rejects(session.begin(request), { code: 'hub_authorization_lost' });
  assert.equal(signal.aborted, true);
  assert.equal(session.status().checking, false);
  await assert.rejects(session.begin(request), { code: 'session_inactive' });
  assert.equal(calls, 1);
});

test('supervised binding requires affirmative Hub fence', async () => {
  const legacy = new DesktopHubSession({ grant, generation, requireFence: true,
    verify: async () => proof });
  await assert.rejects(legacy.begin(request), { code: 'hub_authorization_lost' });
  const fenced = new DesktopHubSession({ grant, generation, requireFence: true,
    verify: async () => ({ ...proof, fenced: true }) });
  fenced.finish((await fenced.begin(request)).ticket);
});

test('expiry during verification rejects late proof', async () => {
  let now=0,resolve;
  const session=new DesktopHubSession({grant,generation,now:()=>now,
    verify:()=>new Promise(r=>{resolve=r;})});
  const pending=session.begin(request);
  now=1000;
  resolve(proof);
  await assert.rejects(pending,{code:'hub_authorization_lost'});
});

test('legacy locks without a generation are not accepted', () => {
  assert.throws(()=>new DesktopHubSession({grant,generation:null,verify:async()=>proof}),
    {code:'invalid_hub_binding'});
});
