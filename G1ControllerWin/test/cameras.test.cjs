'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const os = require('node:os');
const { randomBytes } = require('node:crypto');
const { createCalibrationStore } = require('../main/camera-calibration.cjs');
const { hostname, pairing } = require('../main/camera-transport.cjs');

const modelDir = path.resolve(__dirname, '../../G1Controller/Sources/G1Controller/Model');
const bundled = path.join(modelDir, 'FrontCamera');

async function workspace(t) {
  const userData = await fs.mkdtemp(path.join(os.tmpdir(), 'g1-camera-'));
  t.after(() => fs.rm(userData, { recursive: true, force: true }));
  return { userData, store: createCalibrationStore({ modelDir, userData }) };
}

test('the three shipped profiles match Mac camera geometry and exact file digests', async t => {
  const { store, userData } = await workspace(t);
  for (const [key, id, fx, mm] of [
    ['front', '280fd9377c5e1b78', 680, 411.52],
    ['left', '83e3c3472287c855', 713, 62.76],
    ['right', '8e9935f9852bd264', 625, 59.01]
  ]) {
    const { report, isDefault, optics } = store.read(key);
    assert.equal(isDefault, true);
    assert.equal(report.id, id);
    assert.ok(Math.abs(report.originM[2] * 1000 - mm) <= 0.01);
    assert.equal(report.rectifiedFx, fx);
    assert.equal(optics.P[1][1], fx);
    assert.equal(optics.K[0][0], report.fx);
    assert.equal(optics.D.length, 4);
    assert.equal(report.motionValidated, false);
  }
  assert.deepEqual(await fs.readdir(userData), []);
});

test('imports remain independent, preserve original bytes and reject changes without replacing active files', async t => {
  const { store, userData } = await workspace(t);
  const source = path.join(userData, '相机标定 前向与手腕');
  await fs.cp(bundled, source, { recursive: true });
  const load = async key => store.configure(key, await store.load(key, source));
  const left = await load('left');
  const right = await load('right');
  assert.notEqual(left.directory, right.directory);
  assert.equal(store.read('front').isDefault, true);
  assert.equal(store.read('right').isDefault, false);
  assert.deepEqual((await fs.readdir(right.directory)).sort(), ['handeye-extrinsics.json', 'right-1920x1080.json']);
  const lens = path.join(source, 'right-1920x1080.json');
  const bytes = await fs.readFile(lens);
  assert.deepEqual(await fs.readFile(right.intrinsic), bytes);
  await fs.appendFile(lens, '\n');
  await assert.rejects(load('right'), /内外参不匹配/);
  await fs.copyFile(left.intrinsic, lens);
  await assert.rejects(load('right'), /内参无效/);
  const invalid = JSON.parse(bytes);
  invalid.D = [-1, 0, 0, 0];
  await fs.writeFile(lens, JSON.stringify(invalid));
  await assert.rejects(load('right'), /投影/);
  await fs.writeFile(lens, bytes);
  const extrinsic = path.join(source, 'handeye-extrinsics.json');
  const mount = JSON.parse(await fs.readFile(extrinsic));
  mount.mounts.right.T_camera_parent[0][3] += 0.01;
  await fs.writeFile(extrinsic, JSON.stringify(mount));
  await assert.rejects(load('right'), /外参无效/);
  await fs.rm(source, { recursive: true });
  assert.equal(store.read('right').directory, right.directory);
  await fs.appendFile(right.extrinsic, '\n');
  assert.throws(() => store.read('right'), /标定发生变化/);
  store.configure('right');
  assert.equal(store.read('right').isDefault, true);
  assert.equal(store.read('left').directory, left.directory);
  await fs.unlink(left.intrinsic);
  assert.throws(() => store.read('left'), /文件缺失/);
  assert.equal(store.configure('left').isDefault, true);
});

test('display preferences persist per camera and never change the active calibration', async t => {
  const { store, userData } = await workspace(t);
  const { report } = store.read('left');
  assert.deepEqual(store.preference('front'), { fps: 60, quality: 'auto' });
  assert.deepEqual(store.preference('left'), { fps: 30, quality: 'auto' });
  store.saveDisplay('left', 10, 'smooth');
  store.saveDisplay('right', 60, 'detail');
  assert.throws(() => store.saveDisplay('left', 120, 'auto'));
  assert.throws(() => store.saveDisplay('left', 10, 'raw'));
  assert.throws(() => store.read('../front'));
  const reopened = createCalibrationStore({ modelDir, userData });
  assert.deepEqual(reopened.preference('left'), { fps: 10, quality: 'smooth' });
  assert.deepEqual(reopened.preference('right'), { fps: 60, quality: 'detail' });
  assert.deepEqual(reopened.read('left').report, report);
});

test('pairing accepts only one fixed-size token and pin, and host input cannot change the WSS path', async t => {
  const { userData } = await workspace(t);
  const file = path.join(userData, 'usb-cameras.xcconfig');
  const pin = randomBytes(32), token = randomBytes(32).toString('hex');
  const valid = '// USB\r\nG1_USB_PIN = ' + pin.toString('hex').toUpperCase() +
    '\r\nG1_USB_TOKEN[sdk=xros*] = ' + token;
  await fs.writeFile(file, valid, { mode: 0o600 });
  const credentials = await pairing(file);
  assert.ok(credentials.token === token && credentials.pin.equals(pin));
  for (const invalid of [valid.slice(0, -1), valid + '\n' + valid, valid + '\n#include "other"', valid + ' '.repeat(4096)]) {
    await fs.writeFile(file, invalid);
    await assert.rejects(pairing(file), error => !error.message.includes(token) && /配对文件/.test(error.message));
  }
  assert.equal(hostname('  PC2.LAN '), 'pc2.lan');
  assert.equal(hostname('192.168.123.164'), '192.168.123.164');
  for (const host of ['', 'pc2:8102', 'pc2/v1', 'user@pc2', '127.1', '1.02.3.4', 'pc2?fps=10', '0x7f000001']) {
    assert.throws(() => hostname(host));
  }
});
