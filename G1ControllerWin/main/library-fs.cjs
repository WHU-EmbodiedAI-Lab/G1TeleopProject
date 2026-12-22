'use strict';

const fs = require('node:fs/promises');
const { constants } = require('node:fs');
const path = require('node:path');
const { randomUUID } = require('node:crypto');

const MB = 1 << 20;
const cameras = ['front', 'left', 'right'];
const epoch = 978307200; // Swift Date uses 2001-01-01 UTC in tape.json.
const uuid = /^[a-f\d]{8}-(?:[a-f\d]{4}-){3}[a-f\d]{12}$/i;
function check(ok, message = '录制格式无效，或文件不完整。') {
  if (!ok) throw new Error(message);
}
function id(value) {
  check(typeof value === 'string' && uuid.test(value), '无效的录制编号。');
  return value.toLowerCase();
}
const count = (n, max = 99999999) => Number.isSafeInteger(n) && n >= 0 && n <= max;
const time = n => Number.isFinite(n) && n >= 0 && n < 1e8;
const validText = (s, max) => typeof s === 'string' && s.length <= max * 2 && [...s].length <= max;
const exists = file => fs.lstat(file).then(() => true, error => {
  if (error.code === 'ENOENT') return false;
  throw error;
});
async function folder(dir, create = false) {
  if (create) await fs.mkdir(dir, { recursive: true, mode: 0o700 });
  const s = await fs.lstat(dir);
  check(s.isDirectory() && !s.isSymbolicLink(), '录制目录无效或包含链接。');
  return dir;
}
async function space(dir) {
  const s = await fs.statfs(dir);
  if (s.bavail * s.bsize < 256 * MB) {
    throw Object.assign(new Error('剩余磁盘空间不足，请留出至少 256 MiB。'), { code: 'ENOSPC' });
  }
}
// Reject links, devices, and files replaced between the directory lookup and open.
async function openFile(file, limit, writable = false) {
  const s = await fs.lstat(file);
  check(s.isFile() && !s.isSymbolicLink() && s.nlink === 1 && s.size <= limit);
  const f = await fs.open(file, (writable ? constants.O_RDWR : constants.O_RDONLY) | (constants.O_NOFOLLOW || 0));
  try {
    const actual = await f.stat();
    check(actual.isFile() && actual.nlink === 1 && actual.ino === s.ino && actual.dev === s.dev && actual.size === s.size);
    return f;
  } catch (e) {
    await f.close();
    throw e;
  }
}
async function read(file, limit = MB) {
  const f = await openFile(file, limit);
  try {
    const data = await f.readFile();
    check(data.length <= limit);
    return data;
  } finally { await f.close(); }
}
async function json(file) {
  return JSON.parse((await read(file)).toString('utf8'));
}
async function save(file, value, flush = true) {
  const scratch = path.join(path.dirname(file), '.' + randomUUID() + '.tmp');
  const text = JSON.stringify(value);
  check(Buffer.byteLength(text) <= MB);
  await fs.writeFile(scratch, text, { flag: 'wx', mode: 0o600, flush });
  try { await fs.rename(scratch, file); }
  catch (e) { await fs.unlink(scratch).catch(() => {}); throw e; }
}
// JSON retains integer nanoseconds on disk even when a JS Number would lose precision.
function parseLine(line) {
  if (!JSON.rawJSON || !/"(?:touchLeftNs|touchRightNs|bodySourceUnixNs|sourceUnixNs)"\s*:\s*-?\d{16}/.test(line)) {
    return JSON.parse(line);
  }
  return JSON.parse(line, (key, value, context) => {
    if (key.endsWith('Ns') && typeof value === 'number' && !Number.isSafeInteger(value) &&
        /^-?\d{16,20}$/.test(context?.source)) return JSON.rawJSON(context.source);
    return value;
  });
}
// Stream indexes without retaining a complete recording in main-process memory.
async function* lines(file, recover = false) {
  const handle = await openFile(file, 512 * MB);
  try {
    let rest = '';
    for await (const chunk of handle.createReadStream({ encoding: 'utf8', autoClose: false })) {
      const all = (rest + chunk).split('\n');
      rest = all.pop();
      check(rest.length <= 2 * MB, '录制索引行过大。');
      for (const line of all) {
        check(Buffer.byteLength(line) <= 2 * MB, '录制索引行过大。');
        if (line.trim()) yield parseLine(line);
      }
    }
    if (rest.trim()) {
      check(Buffer.byteLength(rest) <= 2 * MB);
      try { yield parseLine(rest); } catch (e) { if (!recover) throw e; }
    }
  } finally { await handle.close(); }
}
function photo(camera, index, robot) {
  check(cameras.includes(camera) && count(index) && index > 0);
  return robot ? 'colors/' + String(index - 1).padStart(6, '0') + '_color_' + cameras.indexOf(camera) + '.jpg'
    : camera + '/' + String(index).padStart(8, '0') + '.jpg';
}
function metadata(raw, full = false) {
  const { kind, created, source, duration, samples, complete, frames } = raw;
  check(['manual', 'emergency', 'live'].includes(kind) && (kind !== 'live' || source === 'mac_live'));
  check(validText(source, 128) && Number.isFinite(created) && created >= 0 && created < 1e11 &&
    time(duration) && count(samples, 1e8) && typeof complete === 'boolean');
  check(Object.keys(frames).length === 3 && cameras.every(c => count(frames[c])));
  const item = { id: id(raw.id), kind, created, source, duration, samples, complete,
    frames: { front: frames.front, left: frames.left, right: frames.right } };
  if (full) {
    const { dropped, missing, interrupted = false, referenceOnly = [] } = raw;
    check(count(dropped, Number.MAX_SAFE_INTEGER) && typeof interrupted === 'boolean');
    check(Array.isArray(missing) && missing.length <= 128 && missing.every(x => validText(x, 128)));
    check(Array.isArray(referenceOnly) && referenceOnly.length <= 10 &&
      referenceOnly.every(x => typeof x === 'string' && /^touch(Left|Right)[0-4]$/.test(x)));
    Object.assign(item, { dropped, missing, interrupted, referenceOnly });
  }
  return item;
}
function labels({ name, group, notes }) {
  check(validText(name, 80) && name.trim() && validText(group, 48) && group.trim() &&
    validText(notes, 4096), '名称限 1 至 80 字，分组限 1 至 48 字，备注最多 4096 字。');
  return { name: name.trim(), group: group.trim(), notes };
}
function fromDisk(raw) {
  const tape = { ...labels(raw), id: id(raw.id), created: raw.created + epoch,
    source: raw.source, duration: raw.duration, simulated: raw.simulated, interrupted: raw.interrupted,
    cameraCounts: {} };
  check(Number.isFinite(tape.created) && tape.created >= 0 && tape.created < 1e11 && validText(tape.source, 256));
  check(time(tape.duration) && typeof tape.simulated === 'boolean' && typeof tape.interrupted === 'boolean');
  for (const [key, value] of Object.entries(raw.cameraCounts)) {
    check(cameras.includes(key) && count(value));
    if (value) tape.cameraCounts[key] = value;
  }
  for (const k of ['dropped', 'sampleCount', 'jointCount', 'handCount', 'touchCount', 'touchStatusCount', 'touchReferenceCount']) {
    check(count(raw[k] ?? 0, Number.MAX_SAFE_INTEGER));
    tape[k] = raw[k] ?? 0;
  }
  if (raw.robot) {
    tape.robot = metadata(raw.robot, true);
    check(tape.id === tape.robot.id);
  }
  return tape;
}
const saveTape = (dir, tape) => save(path.join(dir, 'tape.json'), { ...tape, created: tape.created - epoch });
module.exports = { MB, cameras, check, uuid, id, count, time, validText, exists, folder, space, openFile,
  read, json, save, lines, photo, metadata, labels, fromDisk, saveTape };
