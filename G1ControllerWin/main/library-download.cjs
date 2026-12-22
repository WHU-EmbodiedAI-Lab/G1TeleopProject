'use strict';

const fs = require('node:fs/promises');
const path = require('node:path');
const { createHash } = require('node:crypto');
const { setTimeout: delay } = require('node:timers/promises');
const { MB, cameras, check, id, count, exists, folder, space, openFile, json, save, photo, metadata } = require('./library-fs.cjs');

const total = item => 3 + cameras.reduce((n, c) => n + item.frames[c], 0);
const limit = file => (file === 0 ? 1 : file < 3 ? 512 : 16) * MB;
const error = '机载分块或索引与所选录制不一致，已停止下载。';
function filename(item, file) {
  check(count(file, total(item) - 1), error);
  if (file < 3) return ['ready.json', 'sensors.jsonl', 'images.jsonl'][file];
  let n = file - 3;
  for (const camera of cameras) {
    if (n < item.frames[camera]) return photo(camera, n + 1, true);
    n -= item.frames[camera];
  }
  throw new Error(error);
}
async function catalog(fetch) {
  const rows = new Map();
  for (let page = 0; page < 2500; page++) {
    const { items, more } = await fetch('list', { page });
    check(Array.isArray(items) && items.length <= 40 && typeof more === 'boolean' && (!more || items.length > 0));
    for (const raw of items) {
      const item = metadata(raw);
      rows.set(item.id, item);
    }
    if (!more) return [...rows.values()].sort((a, b) => b.created - a.created);
    await delay(20);
  }
  throw new Error('机载录制清单过大。');
}
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const header = (hash, index, size) => hash.update(index + ':' + size + ':');

// The wire protocol has no server hash. Bind local checkpoints to the ordered
// list of file sizes and the exact bytes received over the authenticated tunnel.
async function verify(dir, item, cursor, signal) {
  const hash = createHash('sha256');
  let bytes = 0;
  for (let n = 0; n < cursor.file + Number(cursor.offset > 0); n++) {
    signal.throwIfAborted();
    const handle = await openFile(path.join(dir, filename(item, n)), limit(n));
    try {
      const actual = (await handle.stat()).size;
      const partial = n === cursor.file;
      const length = partial ? cursor.offset : actual;
      check(actual >= length);
      header(hash, n, partial ? cursor.size : actual);
      if (length) {
        for await (const chunk of handle.createReadStream({ end: length - 1, autoClose: false })) {
          signal.throwIfAborted();
          hash.update(chunk);
          bytes += chunk.length;
        }
      }
    } finally { await handle.close(); }
  }
  check(bytes === cursor.bytes && hash.copy().digest('hex') === cursor.sha256, '下载缓存校验不通过。');
  return hash;
}

async function writeBlock(file, index, offset, bytes) {
  const handle = await exists(file) ? await openFile(file, limit(index), true) : await fs.open(file, 'wx', 0o600);
  try {
    // A crash can leave one uncommitted response at the end of the file.
    check((await handle.stat()).size >= offset, error);
    await handle.truncate(offset);
    let written = 0;
    while (written < bytes.length) {
      const result = await handle.write(bytes, written, bytes.length - written, offset + written);
      check(result.bytesWritten > 0);
      written += result.bytesWritten;
    }
  } finally { await handle.close(); }
}

async function download(cache, item, signal, fetch, progress) {
  await folder(cache, true);
  const dir = await folder(path.join(cache, id(item.id)), true);
  await folder(path.join(dir, 'colors'), true);
  const state = path.join(dir, 'cursor.json');
  await space(dir);
  let cursor = { file: 0, offset: 0, size: 0, bytes: 0, item };
  let hash = createHash('sha256');
  if (await exists(state)) {
    try {
      const saved = await json(state);
      check(same(saved.item, item) && count(saved.file, total(item)) && count(saved.bytes, Number.MAX_SAFE_INTEGER));
      check(count(saved.offset, limit(saved.file)) && count(saved.size, limit(saved.file)) &&
        (saved.offset === 0 ? saved.size === 0 : saved.file < total(item) && saved.offset < saved.size));
      hash = await verify(dir, item, saved, signal);
      cursor = saved;
    } catch {
      signal.throwIfAborted();
      // Never publish or trust bytes from a damaged checkpoint.
      await fs.unlink(state);
    }
  }
  let checkedAt = cursor.bytes;
  progress(cursor.file, cursor.bytes);
  while (cursor.file < total(item)) {
    const block = await fetch('read', { id: item.id, file: cursor.file, offset: cursor.offset });
    check(id(block.id) === item.id && Array.isArray(block.parts) && block.parts.length > 0 && block.parts.length <= 64, error);
    await folder(dir);
    await folder(path.join(dir, 'colors'));
    let batch = 0;
    for (const part of block.parts) {
      signal.throwIfAborted();
      const { file, offset, size, data } = part;
      const name = filename(item, cursor.file);
      check(file === cursor.file && offset === cursor.offset && part.path === name &&
        count(size, limit(file)) && (!offset || cursor.size === size) && typeof data === 'string' && data.length <= MB, error);
      const bytes = Buffer.from(data, 'base64');
      batch += bytes.length;
      check(bytes.toString('base64') === data && batch <= MB / 2 && offset + bytes.length <= size &&
        (bytes.length > 0 || (size === 0 && (file === 1 || file === 2))), error);
      await writeBlock(path.join(dir, name), file, offset, bytes);
      if (offset === 0) header(hash, file, size);
      hash.update(bytes);
      cursor.bytes += bytes.length;
      cursor.offset += bytes.length;
      cursor.size = size;
      if (cursor.offset === size) {
        cursor.file++;
        cursor.offset = cursor.size = 0;
      }
    }
    check(cursor.file === block.next_file && cursor.offset === block.next_offset && block.done === (cursor.file === total(item)), error);
    cursor.sha256 = hash.copy().digest('hex');
    await save(state, cursor, false);
    if (cursor.bytes - checkedAt >= 16 * MB) {
      await space(dir);
      checkedAt = cursor.bytes;
    }
    progress(cursor.file, cursor.bytes);
    // Leave time for control and status exchanges on the same SSH connection.
    if (!block.done) await delay(24, undefined, { signal });
  }
  check(same(metadata(await json(path.join(dir, 'ready.json'))), item), error);
  await verify(dir, item, cursor, signal);
  return dir;
}

module.exports = { catalog, download, total };
