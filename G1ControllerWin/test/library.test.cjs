'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { randomUUID } = require('node:crypto');
const { id, labels, photo, saveTape, fromDisk, json, lines, metadata } = require('../main/library-fs.cjs');
const { validatePoint } = require('../main/library-import.cjs');
const { total } = require('../main/library-download.cjs');

async function scratch(t) {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'g1-library-format-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  return dir;
}

test('Only UUIDs and checked camera indices derive recording paths', () => {
  const key = randomUUID();
  assert.equal(id(key.toUpperCase()), key);
  for (const value of ['../' + key, key + '\\x', key + ':ads', key + '\0', [key]]) {
    assert.throws(() => id(value));
  }
  assert.equal(photo('front', 1, true), 'colors/000000_color_0.jpg');
  assert.equal(photo('left', 1000001, true), 'colors/1000000_color_1.jpg');
  assert.equal(photo('right', 3, false), 'right/00000003.jpg');
  for (const value of [0, -1, 0.5, 1e8, '1']) assert.throws(() => photo('front', value, true));
  assert.throws(() => photo('..', 1, false));
});

test('PC2 origin, all three frame counts and reference-only fingers are checked', () => {
  const item = {
    id: randomUUID(), kind: 'live', source: 'mac_live', created: 1700000000, duration: 30,
    complete: true, samples: 900, dropped: 0, frames: { front: 1800, left: 1800, right: 1799 },
    missing: [], referenceOnly: ['touchLeft4']
  };
  assert.equal(total(metadata(item)), 5402);
  assert.deepEqual(metadata(item, true).referenceOnly, ['touchLeft4']);
  for (const fields of [{ source: 'mac' }, { samples: -1 }, { duration: Infinity },
    { frames: { front: 2 } }, { referenceOnly: ['touchLeft5'] }]) {
    assert.throws(() => metadata({ ...item, ...fields }, true));
  }
  assert.throws(() => labels({ name: ' ', group: '记录', notes: '' }));
  assert.throws(() => labels({ name: '记录', group: '示教', notes: 'x'.repeat(4097) }));
});

test('Swift date conversion and nanosecond integers survive local file round trips', async t => {
  const dir = await scratch(t);
  const tape = {
    id: randomUUID(), name: '格式检查', group: '未分组', notes: '', created: 1700000000.125,
    source: 'G1 · USB', duration: 0, simulated: false, interrupted: true, cameraCounts: {}
  };
  await saveTape(dir, tape);
  const stored = await json(path.join(dir, 'tape.json'));
  assert.equal(stored.created, tape.created - 978307200);
  assert.equal(fromDisk(stored).created, tape.created);
  const file = path.join(dir, 'samples.jsonl');
  const row = '{"t":0,"touchLeftNs":987654321098765432,"bodySourceUnixNs":1700000000123456789}';
  await fs.writeFile(file, row + '\n{"t":');
  const recovered = [];
  for await (const point of lines(file, true)) recovered.push(JSON.stringify(point));
  assert.deepEqual(recovered, [row]);
  await assert.rejects(async () => {
    for await (const point of lines(file)) validatePoint(point);
  }, SyntaxError);
});

test('Reference channels remain separate from valid force readings', () => {
  const empty = () => Array(5).fill(null);
  const sample = {
    t: 0, dq: Array(14).fill(0), touchUnit: 'raw_count', touchSource: 'stark_get_touch_status.normal_force1',
    touchLeft: empty(), touchStatusLeft: [4, null, null, null, null], touchRawLeft: empty(),
    touchTimeoutLeft: [Array(12).fill(0), null, null, null, null]
  };
  assert.equal(validatePoint(sample), true);
  assert.throws(() => validatePoint({ ...sample, dq: Array(13).fill(0) }));
  assert.throws(() => validatePoint({ ...sample, touchLeft: [0, null, null, null, null] }));
  assert.throws(() => validatePoint({ ...sample, touchStatusLeft: [5, null, null, null, null] }));
});
