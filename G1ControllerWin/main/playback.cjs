'use strict'

// Playback has no connection to robot control. Indexing, JSON parsing and disk
// reads run on a separate thread so a long take cannot delay the main timers.
const { Worker, isMainThread, parentPort, workerData } = require('node:worker_threads')
const fs = require('node:fs')
const path = require('node:path')
const { cameras, photo: framePath, uuid } = require('./library-fs.cjs')
const { validatePoint } = require('./library-import.cjs')

const MiB = 1024 * 1024
const invalid = '录制格式无效或文件不完整。'

function createPlayback(_env, resolveTape) {
  let current = null

  function close(session, reason = '回放已关闭。') {
    if (!session || session !== current) return
    current = null
    session.reject?.(new Error(reason))
    session.worker?.terminate().catch(() => {})
  }

  async function open(id, key) {
    if (typeof key !== 'string' || !uuid.test(key)) throw new Error('回放标识无效。')
    close(current)
    const session = { key }
    current = session
    try {
      const { dir, tape } = await resolveTape(id)
      if (current !== session) throw new Error('回放已关闭。')
      const worker = new Worker(__filename, {
        workerData: { purpose: 'playback', dir, duration: tape.duration, recover: !!tape.interrupted }
      })
      session.worker = worker
      worker.on('error', () => close(session, '启动回放线程失败。'))
      worker.on('exit', () => close(session, '回放线程已退出。'))
      worker.on('message', ({ error, data }) => {
        if (error) return close(session, error)
        const resolve = session.resolve
        session.resolve = session.reject = null
        resolve?.(data)
      })
      return await new Promise((resolve, reject) => Object.assign(session, { resolve, reject }))
    } catch (error) {
      close(session)
      throw error
    }
  }

  async function seek(key, time, cached) {
    const session = current
    if (!session || session.key !== key || !session.worker) throw new Error('回放已关闭。')
    if (session.resolve) throw new Error('上一组画面尚未读取完成。')
    if (!Number.isFinite(time) || time < 0 || time > 1e8 ||
        !Array.isArray(cached) || cached.length > 30 ||
        !cached.every(item => typeof item === 'string' && item.length < 40)) throw new Error('回放参数无效。')
    return new Promise((resolve, reject) => {
      Object.assign(session, { resolve, reject })
      session.worker.postMessage({ time, cached })
    })
  }

  return {
    handlers: {
      'playback.open': open,
      'playback.seek': seek,
      'playback.close': key => { if (current?.key === key) close(current) }
    },
    dispose: () => close(current)
  }
}

function checkFolder(dir) {
  const stat = fs.lstatSync(dir)
  if (stat.isSymbolicLink() || !stat.isDirectory()) throw new Error(invalid)
}

// Names come exclusively from validated camera/index pairs and fixed constants.
// Reject junctions, aliases and hard links even if the directory was modified
// outside the app after the library view opened.
function withFile(file, maxBytes, read) {
  const stat = fs.lstatSync(file)
  if (!stat.isFile() || stat.isSymbolicLink() || stat.nlink !== 1) throw new Error(invalid)
  if (stat.size > maxBytes) throw new Error('录制文件过大，请分段导入。')
  const fd = fs.openSync(file, fs.constants.O_RDONLY | (fs.constants.O_NOFOLLOW || 0))
  try {
    const actual = fs.fstatSync(fd)
    if (!actual.isFile() || actual.nlink !== 1 || actual.dev !== stat.dev ||
        actual.ino !== stat.ino || actual.size !== stat.size) throw new Error(invalid)
    return read(fd, stat.size)
  } finally {
    fs.closeSync(fd)
  }
}

function readBytes(fd, offset, size) {
  const data = Buffer.allocUnsafeSlow(size)
  for (let done = 0; done < size;) {
    const count = fs.readSync(fd, data, done, size - done, offset + done)
    if (!count) throw new Error(invalid)
    done += count
  }
  return data
}

function scan(file, recover, consume) {
  withFile(file, 512 * MiB, (fd, size) => {
    let tail = Buffer.alloc(0)
    for (let offset = 0; offset < size;) {
      const start = offset - tail.length
      const chunk = readBytes(fd, offset, Math.min(256 * 1024, size - offset))
      offset += chunk.length
      const block = tail.length ? Buffer.concat([tail, chunk]) : chunk
      let pos = 0
      while (pos < block.length) {
        const newline = block.indexOf(10, pos)
        if (newline < 0 && offset < size) break
        const end = newline < 0 ? block.length : newline
        if (end - pos > 2 * MiB) throw new Error(invalid)
        if (end > pos && !(end === pos + 1 && block[pos] === 13)) {
          let row
          try { row = JSON.parse(block.toString('utf8', pos, end)) }
          catch {
            if (recover && newline < 0) return
            throw new Error(invalid)
          }
          if (!Number.isFinite(row?.t) || row.t < 0 || row.t >= 1e8) throw new Error(invalid)
          consume(row, start + pos, end - pos)
        }
        pos = end + 1
      }
      tail = block.subarray(pos)
      if (tail.length > 2 * MiB) throw new Error(invalid)
    }
  })
}

function frameRate(rows) {
  const gaps = []
  for (let i = 1; i < rows.length; i++) {
    const gap = rows[i].t - rows[i - 1].t
    if (gap > 0) gaps.push(gap)
  }
  if (!gaps.length) return null
  gaps.sort((a, b) => a - b)
  const median = (gaps[Math.floor((gaps.length - 1) / 2)] + gaps[Math.floor(gaps.length / 2)]) / 2
  return Number.isFinite(1 / median) ? 1 / median : null
}

function firstGroup(streams) {
  if (!streams.length) return 0
  const indices = streams.map(() => 0)
  const times = streams.map(rows => rows[0].t)
  const fallback = Math.min(...times)
  for (;;) {
    const low = Math.min(...times), high = Math.max(...times)
    if (high - low <= 0.33) return high
    if (high - low < 0.66) return (low + high) / 2
    const i = times.indexOf(low)
    if (++indices[i] === streams[i].length) return fallback
    times[i] = streams[i][indices[i]].t
  }
}

function bound(rows, t, upper) {
  let lo = 0, hi = rows.length
  while (lo < hi) {
    const mid = Math.floor((lo + hi) / 2)
    if (rows[mid].t < t || (upper && rows[mid].t === t)) lo = mid + 1
    else hi = mid
  }
  return lo
}

// Find adjacent *distinct* timestamps for stepping, independently of the
// maximum gap used to select a measurement. Ties prefer the later sample.
function nearest(rows, time, tolerance, result) {
  const i = bound(rows, time, false)
  const left = rows[i - 1], right = rows[i]
  const next = right?.t === time ? rows[bound(rows, time, true)] : right
  if (left && (result.previous == null || left.t > result.previous)) result.previous = left.t
  if (next && (result.next == null || next.t < result.next)) result.next = next.t
  const best = !right || (left && time - left.t < right.t - time) ? left : right
  return best && Math.abs(time - best.t) <= tolerance ? best : null
}

function photo(dir, camera, row) {
  const filename = path.join(dir, framePath(camera, row.index, row.original))
  try {
    checkFolder(path.dirname(filename))
    return withFile(filename, 16 * MiB, (fd, size) => {
      const bytes = readBytes(fd, 0, size)
      return bytes[0] === 0xff && bytes[1] === 0xd8 ? bytes : null
    })
  } catch { return null } // A missing image leaves a gap on this channel only.
}

function exactClock(key, value, context) {
  if ((key === 'touchLeftNs' || key === 'touchRightNs') && typeof value === 'number' &&
      !Number.isSafeInteger(value) && /^\d{1,20}$/.test(context?.source)) return context.source
  return value
}

function runWorker({ dir, duration, recover }) {
  checkFolder(dir)
  const samplePath = path.join(dir, 'samples.jsonl')
  const samples = []
  const frames = new Map(cameras.map(id => [id, []]))
  // The index stores byte ranges, never the full array of telemetry payloads.
  scan(samplePath, recover, (point, offset, size) => {
    validatePoint(point)
    samples.push({ t: point.t, offset, size })
  })
  scan(path.join(dir, 'frames.jsonl'), recover, ({ t, camera, index, robotOriginal }) => {
    if (!frames.has(camera) || !Number.isInteger(index) || index <= 0 || index >= 1e8) throw new Error(invalid)
    frames.get(camera).push({ t, index, original: robotOriginal === true })
  })
  for (const [id, rows] of frames) if (!rows.length) frames.delete(id)
  if (!samples.length && !frames.size) throw new Error('此录制没有有效的画面或传感器采样。')
  let end = Number.isFinite(duration) && duration >= 0 && duration < 1e8 ? duration : 0
  for (const rows of [samples, ...frames.values()]) {
    rows.sort((a, b) => a.t - b.t)
    end = Math.max(end, rows.at(-1)?.t ?? 0)
  }
  parentPort.postMessage({ data: {
    duration: end, start: firstGroup([...frames.values()]), samples: samples.length,
    cameras: [...frames].map(([id, rows]) => ({ id, count: rows.length, rate: frameRate(rows) }))
  } })

  parentPort.on('message', ({ time, cached }) => {
    try {
      checkFolder(dir)
      const data = { time, previous: null, next: null, sample: null, pictures: [] }
      const slot = nearest(samples, time, 0.28, data)
      if (slot) {
        data.sample = withFile(samplePath, 512 * MiB, (fd, size) => {
          if (slot.offset + slot.size > size) throw new Error(invalid)
          const sample = JSON.parse(readBytes(fd, slot.offset, slot.size).toString('utf8'), exactClock)
          if (sample.t !== slot.t) throw new Error(invalid)
          validatePoint(sample)
          return sample
        })
      }
      const buffers = []
      for (const [id, rows] of frames) {
        const row = nearest(rows, time, 0.33, data)
        if (!row) continue
        const key = id + (row.original ? '-pc2-' : '-') + row.index
        const picture = { id, key, t: row.t }
        if (!cached.includes(key)) {
          picture.bytes = photo(dir, id, row)
          if (picture.bytes) buffers.push(picture.bytes.buffer)
        }
        data.pictures.push(picture)
      }
      parentPort.postMessage({ data }, buffers)
    } catch {
      parentPort.postMessage({ error: '读取录制数据失败，请检查原始文件后重试。' })
    }
  })
}

if (!isMainThread && workerData?.purpose === 'playback') {
  try { runWorker(workerData) }
  catch (error) { parentPort.postMessage({ error: error.code ? '无法访问录制文件。' : error.message }) }
}

module.exports = { createPlayback }
