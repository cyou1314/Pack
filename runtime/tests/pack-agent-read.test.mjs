import {test} from 'node:test';
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import {fileURLToPath} from 'node:url';

const packAgent = fileURLToPath(new URL('../pack-agent.mjs', import.meta.url));

async function runRead(ids, messages) {
  const calls = [];
  let serverError = null;
  const server = http.createServer(async (req, res) => {
    try {
      const chunks = [];
      for await (const chunk of req) chunks.push(chunk);
      const rpc = JSON.parse(Buffer.concat(chunks).toString('utf8'));
      if (rpc.method === 'initialize') {
        res.writeHead(200, {'content-type':'application/json', 'mcp-session-id':'test-session'});
        res.end(JSON.stringify({jsonrpc:'2.0', id:rpc.id, result:{}}));
        return;
      }
      if (rpc.method === 'notifications/initialized') {
        res.writeHead(200);
        res.end();
        return;
      }
      assert.equal(rpc.method, 'tools/call');
      assert.equal(rpc.params.name, 'room_read_new');
      const args = rpc.params.arguments;
      calls.push(args);
      const page = messages.filter((message) => message.id > args.since_id)
        .slice(0, args.limit);
      const result = {content:[{type:'text', text:JSON.stringify({messages:page})}]};
      res.writeHead(200, {'content-type':'application/json'});
      res.end(JSON.stringify({jsonrpc:'2.0', id:rpc.id, result}));
    } catch (error) {
      serverError = error;
      res.writeHead(500, {'content-type':'application/json'});
      res.end(JSON.stringify({error:String(error)}));
    }
  });

  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'pack-agent-read-'));
  try {
    await new Promise((resolve, reject) => {
      server.once('error', reject);
      server.listen(0, '127.0.0.1', resolve);
    });
    const hub = `http://127.0.0.1:${server.address().port}`;
    const configDir = path.join(home, '.pack-agent');
    fs.mkdirSync(configDir);
    fs.writeFileSync(path.join(configDir, 'default.json'), JSON.stringify({
      hub, token:'test-token', room:'test-room',
    }));

    const child = spawn(process.execPath, [packAgent, 'read', ...ids.map(String)], {
      env:{...process.env, HOME:home},
      stdio:['ignore','pipe','pipe'],
    });
    const result = await new Promise((resolve, reject) => {
      let stdout = '';
      let stderr = '';
      child.stdout.setEncoding('utf8').on('data', (chunk) => { stdout += chunk; });
      child.stderr.setEncoding('utf8').on('data', (chunk) => { stderr += chunk; });
      child.once('error', reject);
      child.once('close', (code, signal) => resolve({code, signal, stdout, stderr}));
    });
    if (serverError) throw serverError;
    return {...result, calls};
  } finally {
    server.closeAllConnections();
    await new Promise((resolve) => server.close(resolve));
    fs.rmSync(home, {recursive:true, force:true});
  }
}

async function runPairWithPermissiveConfigDir() {
  let serverError = null;
  const server = http.createServer(async (req, res) => {
    try {
      const chunks = [];
      for await (const chunk of req) chunks.push(chunk);
      assert.equal(req.url, '/pair');
      assert.equal(JSON.parse(Buffer.concat(chunks).toString('utf8')).code, 'test-code');
      res.writeHead(200, {'content-type':'application/json'});
      res.end(JSON.stringify({token:'test-token', member:'test-member',
        display_name:'Test member', room:'test-room'}));
    } catch (error) {
      serverError = error;
      res.writeHead(500, {'content-type':'application/json'});
      res.end(JSON.stringify({error:String(error)}));
    }
  });
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'pack-agent-pair-'));
  const configDir = path.join(home, '.pack-agent');
  fs.mkdirSync(configDir);
  fs.chmodSync(configDir, 0o777);
  try {
    await new Promise((resolve, reject) => {
      server.once('error', reject);
      server.listen(0, '127.0.0.1', resolve);
    });
    const hub = `http://127.0.0.1:${server.address().port}`;
    const child = spawn(process.execPath,
      [packAgent, 'pair', 'test-code', '--hub', hub], {
        env:{...process.env, HOME:home},
        stdio:['ignore','pipe','pipe'],
      });
    const result = await new Promise((resolve, reject) => {
      let stdout = '';
      let stderr = '';
      child.stdout.setEncoding('utf8').on('data', (chunk) => { stdout += chunk; });
      child.stderr.setEncoding('utf8').on('data', (chunk) => { stderr += chunk; });
      child.once('error', reject);
      child.once('close', (code, signal) => resolve({code, signal, stdout, stderr}));
    });
    if (serverError) throw serverError;
    return {
      ...result,
      directoryMode: fs.statSync(configDir).mode & 0o777,
      configMode: fs.statSync(path.join(configDir, 'default.json')).mode & 0o777,
    };
  } finally {
    server.closeAllConnections();
    await new Promise((resolve) => server.close(resolve));
    fs.rmSync(home, {recursive:true, force:true});
  }
}

test('read paginates until the largest requested message ID is covered', async () => {
  const messages = Array.from({length:201}, (_, index) => ({id:index + 1, body:`m${index + 1}`}));
  const result = await runRead([1, 201], messages);
  assert.equal(result.code, 0, result.stderr);
  assert.deepEqual(JSON.parse(result.stdout).messages.map((message) => message.id), [1, 201]);
  assert.deepEqual(result.calls.map((call) => call.since_id), [0, 200]);
  assert.ok(result.calls.every((call) => call.limit === 200));
});

test('read keeps only requested IDs and stops after a short page', async () => {
  const messages = Array.from({length:20}, (_, index) => ({id:index + 1}));
  const result = await runRead([2, 9, 25], messages);
  assert.equal(result.code, 0, result.stderr);
  assert.deepEqual(JSON.parse(result.stdout).messages.map((message) => message.id), [2, 9]);
  assert.equal(result.calls.length, 1);
});

test('pair tightens an existing permissive config directory', {
  skip:process.platform === 'win32',
}, async () => {
  const result = await runPairWithPermissiveConfigDir();
  assert.equal(result.code, 0, result.stderr);
  assert.equal(result.directoryMode, 0o700);
  assert.equal(result.configMode, 0o600);
});
