'use strict';

const fs = require('node:fs/promises');
const { Worker, isMainThread, parentPort, workerData } = require('node:worker_threads');
const path = require('node:path');
const { randomUUID, createHash } = require('node:crypto');
const { isDeepStrictEqual } = require('node:util');
const { MB, cameras, check, count, time, exists, folder, space, openFile, read, json, lines, photo, metadata,
  fromDisk, saveTape } = require('./library-fs.cjs');

function validatePoint(point) {
  check(time(point.t));
  // Early USB tapes stored velocities for the 14 arm motors alone.
  for (const [name, length] of [['joints', 29], ['dq', point.dq?.length === 14 ? 14 : 29], ['rpy', 3], ['handLeft', 6], ['handRight', 6],
    ['handLeftDQ', 6], ['handRightDQ', 6]]) {
    const vector = point[name];
    check(vector == null || (Array.isArray(vector) && vector.length === length && vector.every(Number.isFinite)));
  }
  for (const side of ['Left', 'Right']) {
    const values = point['touch' + side], status = point['touchStatus' + side];
    const raw = point['touchRaw' + side], reference = point['touchTimeout' + side];
    for (const row of [values, status, raw, reference]) check(row == null || (Array.isArray(row) && row.length === 5));
    check(values == null || values.every(x => x == null || Number.isFinite(x)));
    check(status == null || status.every(x => x == null || count(x, 65535)));
    check(raw == null || raw.every(x => x == null || (Array.isArray(x) && x.length <= 12 && x.every(Number.isFinite))));
    if (reference) {
      const source = String(point.touchSource || '').trim();
      const sides = source.includes('=') ? source.split(',').map(pair => pair.split('=').map(s => s.trim()))
        .filter(([name]) => name === side.toLowerCase()).map(([, sourceName]) => sourceName) : [source];
      check(status && raw && values && point.touchUnit === 'raw_count' && sides.length === 1 &&
        sides[0] === 'stark_get_touch_status.normal_force1');
      for (const [i, value] of reference.entries()) {
        if (value == null) continue;
        check((status[i] & 255) === 4 && raw[i] == null && values[i] == null &&
          Array.isArray(value) && value.length === 12 && value.every((n, j) => count(n, j < 9 ? 65535 : 4294967295)));
      }
    }
  }
  return true;
}
function countSample(tape, point) {
  validatePoint(point);
  tape.sampleCount++;
  if (point.joints) tape.jointCount++;
  if (point.handLeft || point.handRight) tape.handCount++;
  for (const [name, key] of [['touch', 'touchCount'], ['touchStatus', 'touchStatusCount'], ['touchTimeout', 'touchReferenceCount']]) {
    if (['Left', 'Right'].some(side => point[name + side]?.some(x => x != null))) tape[key]++;
  }
  tape.duration = Math.max(tape.duration, point.t);
}
function reset(tape) {
  return { ...tape, cameraCounts: {}, sampleCount: 0, jointCount: 0, handCount: 0, touchCount: 0,
    touchStatusCount: 0, touchReferenceCount: 0 };
}
async function recover(dir, tape, signal) {
  const result = reset(tape);
  for await (const point of lines(path.join(dir, 'samples.jsonl'), true)) {
    signal.throwIfAborted();
    countSample(result, point);
  }
  for await (const frame of lines(path.join(dir, 'frames.jsonl'), true)) {
    signal.throwIfAborted();
    photo(frame.camera, frame.index, frame.robotOriginal);
    check(time(frame.t));
    result.duration = Math.max(result.duration, frame.t);
    result.cameraCounts[frame.camera] = (result.cameraCounts[frame.camera] ?? 0) + 1;
  }
  return result;
}

async function copyOriginal(source, dest, limit, signal) {
  const input = await openFile(source, limit);
  const digest = createHash('sha256');
  try {
    const output = await fs.open(dest, 'wx', 0o600);
    try {
      for await (const chunk of input.createReadStream({ autoClose: false })) {
        signal?.throwIfAborted();
        digest.update(chunk);
        await output.writeFile(chunk);
      }
    } finally { await output.close(); }
  } finally { await input.close(); }
  const stored = await openFile(dest, limit);
  const observed = createHash('sha256');
  try {
    for await (const chunk of stored.createReadStream({ autoClose: false })) {
      signal?.throwIfAborted();
      observed.update(chunk);
    }
  } finally { await stored.close(); }
  check(digest.digest('hex') === observed.digest('hex'), '原始索引复制后未通过哈希校验。');
}

// Private staging folders keep interrupted imports out of the visible library.
// The destination is always a UUID. User titles are metadata only.
async function stage(root, tape, signal, load) {
  await folder(root);
  await space(root);
  const dest = path.join(root, tape.id);
  check(!await exists(dest), '已在资料库或目标目录中。');
  const dir = await fs.mkdtemp(path.join(root, '.import-'));
  let budget = 0;
  async function reserve(amount) {
    budget += amount;
    if (budget >= 16 * MB) { await space(dir); budget = 0; }
  }
  try {
    const samples = await fs.open(path.join(dir, 'samples.jsonl'), 'wx', 0o600);
    try {
      const frames = await fs.open(path.join(dir, 'frames.jsonl'), 'wx', 0o600);
      try {
        async function sample(point) {
          signal?.throwIfAborted();
          countSample(tape, point);
          const line = JSON.stringify(point) + '\n';
          await reserve(Buffer.byteLength(line));
          await samples.writeFile(line);
        }
        async function frame(t, camera, source) {
          signal?.throwIfAborted();
          check(time(t) && cameras.includes(camera));
          const index = (tape.cameraCounts[camera] ?? 0) + 1;
          const file = path.join(dir, photo(camera, index, tape.robot));
          if (index === 1) await folder(path.dirname(file), true);
          const data = await read(source, 16 * MB);
          check(data[0] === 0xff && data[1] === 0xd8, '图像文件不是有效的 JPEG。');
          await reserve(data.length);
          await fs.writeFile(file, data, { flag: 'wx', mode: 0o600 });
          await frames.writeFile(JSON.stringify({ t, camera, index, robotOriginal: tape.robot ? true : undefined }) + '\n');
          tape.cameraCounts[camera] = index;
          tape.duration = Math.max(tape.duration, t);
        }
        await load({ dir, sample, frame });
        await samples.sync();
        await frames.sync();
      } finally { await frames.close(); }
    } finally { await samples.close(); }
    check(tape.sampleCount || Object.keys(tape.cameraCounts).length, '没有可用的图像或传感器数据。');
    await saveTape(dir, tape);
    signal?.throwIfAborted();
    check(!await exists(dest), '目标目录已存在。');
    await fs.rename(dir, dest);
    return tape;
  } catch (e) {
    await fs.rm(dir, { recursive: true, force: true }).catch(() => {});
    throw e;
  }
}

async function robot(source, root, signal, edited, expected) {
  const item = metadata(await json(path.join(source, 'ready.json')), true);
  if (expected) check(isDeepStrictEqual(metadata(item), expected), '机载录制信息已变化，请刷新清单。');
  if (edited) check(isDeepStrictEqual(item, edited.robot));
  const origin = ['vision', 'vision_estop', 'headset'].includes(item.source) ? 'Vision Pro'
    : ['mac', 'mac_estop', 'mac_live'].includes(item.source) ? 'Mac' : 'PC2';
  const tape = reset({ id: item.id, robot: item, created: item.created, duration: item.duration, simulated: false,
    source: origin === 'PC2' ? origin : 'PC2 · ' + origin, interrupted: item.interrupted, dropped: item.dropped,
    name: edited?.name ?? (origin + ' · ' + new Date(item.created * 1000).toLocaleString('zh-CN')),
    group: edited?.group ?? ({ manual: '机载录制', emergency: '急停保存', live: '30sLive保存' })[item.kind],
    notes: edited?.notes ?? '' });
  return stage(root, tape, signal, async ({ dir, sample, frame }) => {
    for (const name of ['ready.json', 'sensors.jsonl', 'images.jsonl']) {
      await copyOriginal(path.join(source, name), path.join(dir, name), name === 'ready.json' ? MB : 512 * MB, signal);
    }
    check(isDeepStrictEqual(metadata(await json(path.join(dir, 'ready.json')), true), item));
    for await (const row of lines(path.join(dir, 'sensors.jsonl'))) {
      check(time(row.t) && row.t <= item.duration + 0.001 && tape.sampleCount < item.samples);
      check(row.telemetry != null ? row.telemetry.t === row.t : item.missing.includes('telemetry'));
      await sample(row.telemetry ?? { t: row.t });
    }
    check(tape.sampleCount === item.samples);
    if (cameras.some(c => item.frames[c])) await folder(path.join(source, 'colors'));
    for await (const row of lines(path.join(dir, 'images.jsonl'))) {
      check(cameras.includes(row.camera) && time(row.t) && row.t <= item.duration + 0.001);
      const i = (tape.cameraCounts[row.camera] ?? 0) + 1;
      const file = photo(row.camera, i, true);
      check(i <= item.frames[row.camera] && row.path === file);
      await frame(row.t, row.camera, path.join(source, file));
    }
    check(cameras.every(c => item.frames[c] === (tape.cameraCounts[c] ?? 0)));
  });
}

async function ingest(source, root, existing = [], signal, expected) {
  await folder(source);
  if (expected) return robot(source, root, signal, null, expected);
  if (await exists(path.join(source, 'tape.json'))) {
    const old = fromDisk(await json(path.join(source, 'tape.json')));
    if (old.robot) return robot(source, root, signal, old);
    const tape = reset(old);
    return stage(root, tape, signal, async ({ sample, frame }) => {
      for await (const point of lines(path.join(source, 'samples.jsonl'), old.interrupted)) await sample(point);
      for await (const row of lines(path.join(source, 'frames.jsonl'), old.interrupted)) {
        const file = photo(row.camera, row.index, row.robotOriginal === true);
        await folder(path.join(source, path.dirname(file)));
        await frame(row.t, row.camera, path.join(source, file));
      }
    });
  }
  if (await exists(path.join(source, 'ready.json'))) return robot(source, root, signal);
  return legacy(source, root, existing, signal);
}

async function legacy(source, root, existing, signal) {
  const rows = { body: [], left: [], right: [] }, fallback = [], photos = [];
  const motors = path.join(source, 'robot');
  let zero;
  function add(row) {
    if (!Object.hasOwn(rows, row.source) || !Number.isFinite(row.t) || !Array.isArray(row.q)) return;
    if (row.q.length !== (row.source === 'body' ? 29 : 6) || !row.q.every(Number.isFinite)) return;
    rows[row.source].push(row);
  }
  if (await exists(motors)) await folder(motors);
  if (await exists(path.join(motors, 'body'))) await folder(path.join(motors, 'body'));
  if (await exists(path.join(motors, 'body', 'index.jsonl'))) {
    for (const [name, channel] of [['body', 'body'], ['left_hand', 'left'], ['right_hand', 'right']]) {
      const dir = path.join(motors, name);
      if (!await exists(dir)) continue;
      await folder(dir);
      for await (const row of lines(path.join(dir, 'index.jsonl'))) {
        signal?.throwIfAborted();
        const t = row.robot_monotonic_ns / 1e9;
        zero ??= row.robot_unix_ns / 1e9 - t;
        const values = row.motors.slice(0, channel === 'body' ? 29 : 6);
        const q = values.map(x => x.q), dq = values.map(x => x.dq);
        add({ source: channel, t, q, dq: dq.every(Number.isFinite) ? dq : undefined, rpy: row.imu?.rpy, tick: row.tick });
      }
    }
  } else {
    const feedback = path.join(source, 'feedback.jsonl');
    if (await exists(feedback)) {
      for await (const group of lines(feedback)) {
        signal?.throwIfAborted();
        check(Array.isArray(group));
        group.forEach(add);
      }
    }
    for (const name of (await fs.readdir(source)).filter(n => n.startsWith('pair-')).sort()) {
      signal?.throwIfAborted();
      const dir = await folder(path.join(source, name));
      const row = await json(path.join(dir, 'state.json'));
      check(Number.isFinite(row.t) && Number.isFinite(row.epoch));
      zero ??= row.epoch - row.t;
      if (row.q?.length === 29) fallback.push({ t: row.t, q: row.q, tick: row.tick });
      for (const camera of cameras) {
        const jpeg = path.join(dir, camera + '.jpg');
        if (await exists(jpeg)) photos.push({ camera, jpeg, t: row.t + (row.offset_ms?.[camera] ?? 0) / 1000 });
      }
    }
  }
  if (!rows.body.length) rows.body = fallback;
  for (const list of [...Object.values(rows), photos]) list.sort((a, b) => a.t - b.t);
  const start = Math.min(rows.body[0]?.t ?? Infinity, photos[0]?.t ?? Infinity);
  check(Number.isFinite(start), '未找到可识别的示教录制或电机记录。');
  const created = zero == null ? (await fs.stat(source)).mtimeMs / 1000 : zero + start;
  check(Number.isFinite(created) && created >= 0 && created < 1e11);
  const name = path.basename(source);
  check(!existing.some(t => t.source === name && Math.abs(t.created - created) < 0.01), '已在资料库中。');
  const group = name.startsWith('static-usb-') ? '静态标定' : name.startsWith('touch-') ? '桌面标定' : '历史示教';
  const tape = reset({ id: randomUUID(), name: [...name].slice(0, 80).join(''), group, source: name, notes: '',
    created, duration: 0, simulated: false, interrupted: false, dropped: 0 });
  const cursor = { left: 0, right: 0 };
  function nearby(side, t) {
    const list = rows[side];
    let i = cursor[side];
    while (list[i + 1] && list[i + 1].t <= t) i++;
    cursor[side] = i;
    const best = list[i + 1] && Math.abs(list[i + 1].t - t) < Math.abs(list[i].t - t) ? list[i + 1] : list[i];
    return best && Math.abs(best.t - t) < 0.1 ? best : undefined;
  }
  return stage(root, tape, signal, async ({ sample, frame }) => {
    for (const row of rows.body) {
      const a = nearby('left', row.t), b = nearby('right', row.t);
      const ages = [a, b].filter(Boolean).map(x => Math.abs(x.t - row.t) * 1000);
      await sample({ t: row.t - start, joints: row.q, dq: row.dq, rpy: row.rpy, tick: row.tick,
        handLeft: a?.q, handLeftDQ: a?.dq, handRight: b?.q, handRightDQ: b?.dq,
        handAgeMs: ages.length ? Math.max(...ages) : undefined });
    }
    for (const row of photos) await frame(row.t - start, row.camera, row.jpeg);
  });
}
// Large motor logs require sorting, and sensor JSON can exceed hundreds of MiB.
// Keep both operations off the Electron thread that services the robot heartbeat.
if (!isMainThread && workerData?.purpose === 'library-import') {
  const controller = new AbortController();
  parentPort.once('message', () => controller.abort());
  const { task, source, root, rows, expected, tape } = workerData;
  const work = task === 'recover' ? recover(source, tape, controller.signal)
    : ingest(source, root, rows, controller.signal, expected);
  work.then(result => parentPort.postMessage({ result }), error => {
    const message = error instanceof SyntaxError || error instanceof TypeError
      ? '录制索引无法解析。' : error.message;
    parentPort.postMessage({ message, code: error.code });
  }).finally(() => parentPort.close());
}
function background(data, signal) {
  signal?.throwIfAborted();
  return new Promise((resolve, reject) => {
    const worker = new Worker(__filename, { workerData: { purpose: 'library-import', ...data } });
    const abort = () => worker.postMessage('cancel');
    const release = () => signal?.removeEventListener('abort', abort);
    signal?.addEventListener('abort', abort, { once: true });
    worker.once('message', ({ result, message, code }) => {
      release();
      if (result) resolve(result);
      else reject(Object.assign(new Error(message), { code }));
    });
    worker.once('error', () => { release(); reject(new Error('录制处理线程发生错误。')); });
    worker.once('exit', () => { release(); reject(new Error('录制处理线程已退出。')); });
  });
}
module.exports = {
  validatePoint,
  recover: (source, tape, signal) => background({ task: 'recover', source, tape }, signal),
  ingest: (source, root, existing, signal, expected) => background({ task: 'ingest', source, root, expected,
    rows: existing.map(({ source, created }) => ({ source, created })) }, signal)
};
