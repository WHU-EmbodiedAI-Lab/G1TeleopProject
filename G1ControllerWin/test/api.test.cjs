'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const os = require('node:os');
const {randomBytes, timingSafeEqual} = require('node:crypto');
const {createApi, parseHeaders, validObject, loadCredential} = require('../main/api.cjs');

// Exercise the HTTP parser directly. No listening port, PC2 or SSH required.
const credential = Buffer.from('Bearer ' + randomBytes(32).toString('hex'));
const base = 'Host: 127.0.0.1:18796\r\nAuthorization: ' + credential.toString('ascii');
const get = 'GET /v1/manual/status HTTP/1.1\r\n' + base;
const post = 'POST /v1/manual/joint HTTP/1.1\r\n' + base +
  '\r\nContent-Type: application/json; charset=UTF-8\r\nContent-Length: 2';
const parse = raw => parseHeaders(Buffer.from(raw), credential);

test('manual API accepts the same 12 routes and body policy as G1Controller', () => {
  assert.deepEqual(parse(get), {action:'status', method:'GET', target:'/v1/manual/status', length:0});
  for (const action of ['mode', 'retake', 'joint', 'vla', 'pose', 'hold', 'move', 'jog', 'keepalive', 'stop', 'estop']) {
    assert.equal(parse(post.replace('joint', action)).action, action);
    const empty = parse('POST /v1/manual/' + action + ' HTTP/1.1\r\n' + base);
    if (action === 'stop' || action === 'estop') assert.equal(empty.length, 0);
    else assert.equal(empty, null);
  }
  for (const invalid of [
    get.replace('GET', 'POST'), get.replace('status', 'estop'), get.replace('status', 'status?token=a'),
    get.replace('status', 'other'), get.replace('/manual/', '/mac/'), get.replace('HTTP/1.1', 'HTTP/1.0'),
    get.replace('127.0.0.1', 'localhost'), get + '\r\nContent-Length: 2'
  ]) assert.equal(parse(invalid), null);
});

test('manual API requires its own bearer and rejects duplicate, browser and proxy headers', () => {
  assert.equal(parse(get.replace('Bearer', 'bearer')).denied, true);
  assert.equal(parse(get.replace(/Authorization:.+/, 'Accept: application/json')).denied, true);
  for (const name of ['Origin', 'SEC-FETCH-Mode', 'X-Forwarded-For', 'Forwarded', 'Transfer-Encoding',
    'Referer', 'Content-Encoding', 'Upgrade', 'Expect', 'Trailer', 'host', 'AUTHORIZATION', 'Bad Name']) {
    assert.equal(parse(get + '\r\n' + name + ': value'), null);
  }
  assert.equal(parse(post + '\r\nContent-Length: 2'), null);
});

test('manual API requires bounded UTF-8 JSON objects', () => {
  for (const value of ['2e0', '+2', '02', '-1', '4097', '1.0']) {
    assert.equal(parse(post.replace('Length: 2', 'Length: ' + value)), null);
  }
  assert.equal(parse(post.replace('Length: 2', 'Length: 4096')).length, 4096);
  assert.equal(parse(post.replace('application/json', 'text/plain')), null);
  assert.equal(validObject(Buffer.from('{"标签":"手腕"}')), true);
  for (const invalid of ['null', '1', '[]', 'true', '{}{}', '{']) {
    assert.equal(validObject(Buffer.from(invalid)), false);
  }
  assert.equal(validObject(Buffer.from([123, 34, 255, 34, 58, 49, 125])), false);
});

test('credential is persistent, private and rejects invalid files and hard links', async t => {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), 'g1controller-api-'));
  const folder = path.join(root, 'credentials');
  const file = path.join(folder, 'manual-api.token');
  const link = path.join(root, 'link');
  t.after(async () => {
    await fs.unlink(file).catch(() => {});
    await fs.unlink(link).catch(() => {});
    await fs.rmdir(folder);
    await fs.rmdir(root);
  });
  const signal = new AbortController().signal;
  const load = () => loadCredential(folder, signal);
  const expected = await load();
  assert.equal(expected.length, 71);
  assert.ok(timingSafeEqual(expected, await load()));
  assert.equal((await fs.stat(file)).size, 65);
  if (process.platform !== 'win32') {
    assert.equal((await fs.stat(file)).mode & 0o777, 0o600);
    await fs.chmod(file, 0o644);
    await assert.rejects(load());
    await fs.chmod(file, 0o600);
  }
  await fs.link(file, link);
  await assert.rejects(load());
  await fs.unlink(link);
  await fs.writeFile(file, 'x'.repeat(64) + '\n');
  await assert.rejects(load());
  if (process.platform !== 'win32') {
    await fs.rename(file, link);
    await fs.symlink(link, file);
    await assert.rejects(load());
  }
});

test('manual API is inactive until a real controller connection is available', async () => {
  const state = {connected:false, status:null};
  const api = createApi({userData:os.tmpdir(), getState:()=>state, patch:()=>assert.fail('unexpected start')});
  api.onState(state);
  await api.start();
  api.onDisconnect();
  api.dispose();
});
