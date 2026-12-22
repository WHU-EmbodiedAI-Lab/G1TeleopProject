'use strict'

const fs = require('node:fs/promises')
const path = require('node:path')
const { randomUUID } = require('node:crypto')
const { MB: MiB, space, photo, saveTape } = require('./library-fs.cjs')

const CAPACITIVE = 'stark_get_touch_status.normal_force1'
const PRESSURE = 'PressureDetailedItem.peak9'
const sides = ['left', 'right']
const hasLength = (a, n) => Array.isArray(a) && a.length === n
const validVector = (a, n) => hasLength(a, n) && a.every(Number.isFinite)
const fresh = ms => Number.isFinite(ms) && ms >= 0 && ms < 250
const unsigned = (v, max) => Number.isInteger(v) && v >= 0 && v <= max
const age = (v, elapsed) => Number.isFinite(v) && v >= 0 ? v + elapsed : undefined
const hasValue = a => a?.some(v => v != null)

function sourceForSide(source, side) {
  if (typeof source !== 'string') return
  if (!source.includes('=')) return source.trim()
  const matches = source.split(',').map(pair => pair.split('=').map(s => s.trim()))
    .filter(parts => parts.length === 2 && parts[0] === side)
  if (matches.length === 1) return matches[0][1]
}

function validChannels(row, capacitive, value) {
  return hasLength(row, capacitive ? 12 : 9)
    && row.every((v, i) => unsigned(v, i < 9 ? 65535 : 4294967295))
    && value === (capacitive ? row[0] : Math.max(...row))
}

// Each side has a separate acquisition clock. A timeout reference is not a
// measurement, and a missing finger is distinct from a measured zero.
function readTouch(point, s, side, elapsed) {
  const suffix = side === 'left' ? 'Left' : 'Right'
  const sideAge = s[`touch_${side}_age_ms`]
  const ms = age(sideAge ?? s.touch_age_ms, elapsed)
  const values = s[`touch_${side}`]
  if (!fresh(ms) || !hasLength(values, 5)) return

  const source = sourceForSide(s.touch_source, side)
  const capacitive = source === CAPACITIVE
  const raw = s[`touch_raw_${side}`]
  const timeout = s[`touch_timeout_${side}`]
  const words = capacitive ? s[`touch_status_${side}`] : null
  if (s.simulation) {
    if (source !== 'simulation' || s.touch_unit !== '%') return
  } else {
    if ((!capacitive && source !== PRESSURE) || s.touch_unit !== 'raw_count' || !hasLength(raw, 5)) return
    if (words != null && !hasLength(words, 5)) return
  }

  const summary = Array(5).fill(null)
  const rows = Array(5).fill(null)
  const references = Array(5).fill(null)
  const status = words?.map(v => unsigned(v, 65535) ? v : null)
  for (let i = 0; i < 5; i++) {
    if (s.simulation) {
      if (Number.isFinite(values[i]) && values[i] >= 0 && values[i] <= 100) summary[i] = values[i]
    } else if (status && (status[i] == null || (status[i] & 255) !== 0)) {
      if ((status[i] & 255) === 4 && values[i] == null && raw[i] == null && hasLength(timeout, 5)
          && validChannels(timeout[i], true, timeout[i]?.[0])) references[i] = timeout[i]
    } else if (validChannels(raw[i], capacitive, values[i])) {
      summary[i] = values[i]
      rows[i] = raw[i]
    }
  }
  if (!hasValue(summary) && !hasValue(status)) return
  point['touch' + suffix] = summary
  if (!s.simulation) point['touchRaw' + suffix] = rows
  if (status) point['touchStatus' + suffix] = status
  if (hasValue(references)) point['touchTimeout' + suffix] = references
  point.touchAgeMs = Math.max(point.touchAgeMs ?? 0, ms)
  if (sideAge != null) point['touch' + suffix + 'AgeMs'] = ms
  const ns = s[`touch_${side}_ns`]
  if (Number.isSafeInteger(ns)) point['touch' + suffix + 'Ns'] = ns
  // The bridge keeps nanosecond clocks as decimal strings past 2^53. Swift
  // expects an Int64 JSON number, so do not round it through a JS Number.
  else if (typeof ns === 'string' && /^[1-9]\d{15,18}$/.test(ns) && BigInt(ns) <= 9223372036854775807n) {
    point['touch' + suffix + 'Ns'] = JSON.rawJSON(ns)
  }
  point.touchUnit = s.touch_unit
  point.touchSource = s.touch_source
}

function samplePoint(s, t, elapsed) {
  const handAgeMs = age(s.hand_age_ms, elapsed)
  const hand = a => fresh(handAgeMs) && validVector(a, 6) && a.every(v => v >= 0 && v <= 1) ? a : undefined
  const p = {
    t, mode: s.mode, sample: s.sample, epoch: s.epoch,
    joints: s.ready && validVector(s.joints, 29) ? s.joints : undefined,
    rpy: s.ready && validVector(s.rpy, 3) ? s.rpy : undefined,
    dq: s.ready && (validVector(s.dq, 14) || validVector(s.dq, 29)) ? s.dq : undefined,
    feedbackAgeMs: age(s.feedback_age_ms, 0),
    battery: Number.isFinite(s.battery) ? s.battery : undefined,
    visionBattery: unsigned(s.vision_battery, 100) && Number.isFinite(s.vision_power_age_ms)
      && s.vision_power_age_ms >= 0 && s.vision_power_age_ms < 3000 ? s.vision_battery : undefined,
    handLeft: hand(s.hand_left), handRight: hand(s.hand_right), handAgeMs
  }
  for (const side of sides) readTouch(p, s, side, elapsed)
  return p
}

function indicators(p) {
  const count = (a, b) => [a, b].flat().filter(v => v != null).length
  const flags = [p.touchStatusLeft, p.touchStatusRight].flat().filter(v => v != null).map(v => v & 255)
  return {
    joints: p.joints?.length ?? 0,
    motors: count(p.handLeft, p.handRight),
    touches: count(p.touchLeft, p.touchRight),
    statuses: flags.length,
    faults: flags.filter(v => v !== 0 && v !== 4).length,
    timeouts: flags.filter(v => v === 4).length,
    references: count(p.touchTimeoutLeft, p.touchTimeoutRight)
  }
}

// Repeated HTTP reads of one body sample can still contain new finger packets.
function identity(p) {
  return JSON.stringify(p, (key, value) =>
    key === 't' || key.endsWith('AgeMs') || key === 'battery' || key === 'visionBattery' ? undefined : value)
}

function writeFailure(error) {
  if (error.code === 'EFBIG') return '已达到单个录制索引的大小上限，请分段录制。'
  if (error.code === 'ENOSPC' || error.message?.startsWith('剩余磁盘空间不足')) return '剩余磁盘空间不足，请留出至少 256 MiB。'
  return '本机写入失败，请检查磁盘和目录权限。'
}

async function openWriter(library, id, video, simulated) {
  await library.ensureRoot()
  await space(library.root)
  const folder = path.join(library.root, id)
  const now = new Date()
  const label = now.toLocaleString('zh-CN', { month: '2-digit', day: '2-digit', hour: '2-digit',
    minute: '2-digit', second: '2-digit', hour12: false })
  const tape = {
    id, name: (simulated ? '模拟录制 ' : '录制 ') + label, group: simulated ? '模拟录制' : '未分组', notes: '',
    created: now.getTime() / 1000,
    duration: 0, simulated, source: simulated ? '离线演示' : video ? 'G1 · USB' : 'G1 · 传感器',
    cameraCounts: {}, sampleCount: 0, jointCount: 0, handCount: 0,
    touchCount: 0, touchReferenceCount: 0, touchStatusCount: 0, interrupted: true, dropped: 0
  }
  let samples, frames, budget = 0
  await fs.mkdir(folder, { mode: 0o700 })
  try {
    samples = await fs.open(path.join(folder, 'samples.jsonl'), 'wx', 0o600)
    frames = await fs.open(path.join(folder, 'frames.jsonl'), 'wx', 0o600)
    if (video) await fs.mkdir(path.join(folder, 'front'), { mode: 0o700 })
    // An unclosed recording is recoverable by replaying the two indexes.
    await saveTape(folder, tape)
  } catch (error) {
    await Promise.allSettled([samples?.close(), frames?.close()])
    await fs.rm(folder, { recursive: true, force: true })
    throw error
  }

  const sizes = new Map([[samples, 0], [frames, 0]])
  async function append(file, row, bytes = 0) {
    const line = JSON.stringify(row) + '\n'
    const length = Buffer.byteLength(line)
    const next = sizes.get(file) + length
    // Both desktop players cap each index at 512 MiB.
    if (next > 512 * MiB) throw Object.assign(new Error('录制索引过大。'), { code: 'EFBIG' })
    await file.writeFile(line)
    sizes.set(file, next)
    tape.duration = Math.max(tape.duration, row.t)
    budget += length + bytes
  }
  async function checkSpace() {
    if (budget >= 16 * MiB) {
      await space(folder)
      budget = 0
    }
  }
  async function sample(p) {
    await append(samples, p)
    tape.sampleCount++
    if (p.joints) tape.jointCount++
    if (p.handLeft || p.handRight) tape.handCount++
    if (hasValue(p.touchLeft) || hasValue(p.touchRight)) tape.touchCount++
    if (hasValue(p.touchStatusLeft) || hasValue(p.touchStatusRight)) tape.touchStatusCount++
    if (hasValue(p.touchTimeoutLeft) || hasValue(p.touchTimeoutRight)) tape.touchReferenceCount++
    await checkSpace()
  }
  async function frame(jpeg, t) {
    const index = (tape.cameraCounts.front ?? 0) + 1
    const file = path.join(folder, photo('front', index, false))
    await fs.writeFile(file, jpeg, { flag: 'wx', mode: 0o600 })
    await append(frames, { t, camera: 'front', index }, jpeg.length)
    tape.cameraCounts.front = index
    await checkSpace()
  }
  async function close(duration, interrupted, dropped) {
    const results = await Promise.allSettled([samples, frames].map(async file => {
      try { await file.sync() } finally { await file.close() }
    }))
    for (const result of results) if (result.status === 'rejected') throw result.reason
    if (!tape.sampleCount && !tape.cameraCounts.front) {
      await fs.rm(folder, { recursive: true, force: true })
      return null
    }
    tape.duration = Math.max(duration, tape.duration)
    tape.interrupted = interrupted
    tape.dropped = dropped
    await saveTape(folder, tape)
    return tape
  }
  return { sample, frame, close }
}

function savedNotice(tape, video, reason) {
  let detail = reason ? reason + '已保存可用记录。' : '已保存到本机录制资料库。'
  if (!video) detail += '仅录传感器。'
  else if (!tape.cameraCounts.front) detail += '未录到前向画面。'
  if (!tape.handCount) detail += '未收到灵巧手电机数据。'
  if (tape.touchReferenceCount) detail += '持续触发期间的参考值已单独保存。'
  else if (!tape.touchCount) detail += tape.touchStatusCount ? '仅收到触觉状态。' : '未收到指尖触觉。'
  if (tape.dropped) detail += `写入队列丢弃 ${tape.dropped} 条记录。`
  return detail
}

// The app owns one status poller. Changing panels must never cancel or fork it.
function createCapture(env) {
  let session, disposed = false, lastRead = 0
  let notice = '', savedId = null, previousState = ''
  let gauges = indicators({})
  function publish() {
    const capture = {
      phase: session?.phase ?? 'idle', includeVideo: session?.video ?? false,
      startedAt: session?.startedAt, dropped: session?.dropped ?? 0,
      frontLive: !!env.cameras.frontLive, notice, savedId, ...gauges
    }
    const key = JSON.stringify(capture)
    if (key === previousState) return
    previousState = key
    env.patch({ capture })
  }

  function enqueue(current, size, write) {
    if (current.pending >= 48 || current.queuedBytes + size > 32 * MiB) {
      current.dropped++
      return false
    }
    current.pending++
    current.queuedBytes += size
    current.tail = current.tail.then(async () => {
      try {
        if (!current.failure) await write()
      } catch (error) {
        current.failure = writeFailure(error)
        void finish(current.failure)
      } finally {
        current.pending--
        current.queuedBytes -= size
      }
    })
    return true
  }

  function onSample(status, rttMs = 0) {
    if (disposed || !status) return
    lastRead = performance.now()
    const elapsed = Number.isFinite(rttMs) ? Math.max(0, rttMs) : 0
    const current = session?.phase === 'recording' ? session : null
    const p = samplePoint(status, current ? (lastRead - current.start) / 1000 : 0, elapsed)
    gauges = indicators(p)
    if (current) {
      if (!!status.simulation !== current.simulated || current.host !== env.transport.host ||
          (current.runtime != null && status.runtime_id !== current.runtime)) {
        void finish('控制服务已改变，录制中断。')
        return
      }
      const key = identity(p)
      if ((current.simulated || key !== current.last) && enqueue(current, 0, () => current.writer.sample(p))) {
        current.last = key
      }
    }
    publish()
  }

  function checkStart(video) {
    const { connected, status } = env.getState()
    if (!connected || !status?.ready || !validVector(status.joints, 29)) {
      throw new Error('请先连接 G1，等待完整关节反馈。')
    }
    if (status.restart_pending) throw new Error('遥操服务正在重启，暂不能录制。')
    if (video) {
      if (!env.cameras.running || !env.cameras.frontLive) throw new Error('请先连接头部广角相机。')
      if (env.cameras.host?.toLowerCase() !== env.transport.host.toLowerCase()) {
        throw new Error('相机与控制桥的 PC2 地址不同，请核对设备后再录制。')
      }
    }
    return status
  }

  function receiveFrame(current, jpeg, now) {
    if (session !== current || current.phase !== 'recording' || !Number.isFinite(now) || now < current.start) return
    if (!Buffer.isBuffer(jpeg) || jpeg.length > 16 * MiB || jpeg[0] !== 255 || jpeg[1] !== 216) {
      current.dropped++
      return
    }
    enqueue(current, jpeg.length, () => current.writer.frame(jpeg, (now - current.start) / 1000))
  }

  function monitor(current) {
    if (current !== session || current.phase !== 'recording') return
    const now = performance.now()
    if (now - lastRead > 250) gauges = indicators({})
    if (now - Math.max(current.start, lastRead) > 1500) return void finish('关节状态持续不可用，录制中断。')
    if (current.video && !env.cameras.running) return void finish('相机连接已关闭，录制中断。')
    if (current.video && now - current.start > 1500 && !env.cameras.frontLive) current.gap = true
    publish()
  }

  async function start(video) {
    if (disposed || session) throw new Error('正在录制或保存，请稍候。')
    if (typeof video !== 'boolean') throw new Error('录制选项无效。')
    const status = checkStart(video)
    const current = {
      id: randomUUID(), video, phase: 'starting', simulated: !!status.simulation,
      host: env.transport.host, runtime: status.runtime_id, dropped: 0,
      tail: Promise.resolve(), pending: 0, queuedBytes: 0
    }
    session = current
    notice = ''
    savedId = null
    current.open = openWriter(env.library, current.id, video, current.simulated)
    publish()
    try {
      current.writer = await current.open
    } catch (error) {
      const message = writeFailure(error)
      if (current.phase === 'starting') {
        session = null
        notice = message
        publish()
      }
      throw new Error(message)
    }
    if (current.phase !== 'starting') return
    try {
      checkStart(video)
      current.start = performance.now()
      current.startedAt = Date.now()
      current.phase = 'recording'
      if (video) {
        env.cameras.setRecording(true)
        current.unsubscribe = env.cameras.onFrame((jpeg, now) => receiveFrame(current, jpeg, now))
      }
      current.timer = setInterval(() => monitor(current), 250)
      publish()
    } catch (error) {
      await finish('录制初始化中断。')
      throw error
    }
  }

  async function flush(current, duration, reason) {
    try {
      const writer = await current.open
      await current.tail
      const issue = current.failure || reason || (current.gap ? '相机画面曾中断。' : '')
      const tape = await writer.close(duration, !!issue, current.dropped)
      savedId = tape?.id ?? null
      notice = tape ? savedNotice(tape, current.video, issue) : (issue || '') + '未录到可用数据。'
    } catch (error) {
      notice = writeFailure(error) + '请在资料库检查是否有可恢复的数据。'
    }
    session = null
    publish()
    env.emit('library.changed', savedId)
    env.log(notice, savedId ? 'info' : 'error')
  }

  function finish(reason = '') {
    const current = session
    if (!current) return Promise.resolve()
    if (current.done) return current.done
    const duration = current.start == null ? 0 : (performance.now() - current.start) / 1000
    current.phase = 'saving'
    clearInterval(current.timer)
    current.unsubscribe?.()
    if (current.video) env.cameras.setRecording(false)
    current.done = flush(current, duration, reason)
    publish()
    return current.done
  }

  return {
    handlers: {
      'capture.start': start,
      'capture.stop': () => finish(),
      'capture.dismiss': () => { notice = ''; savedId = null; publish() }
    },
    get activeId() { return session?.id },
    get recording() { return session?.phase === 'recording' },
    onSample,
    onDisconnect() {
      gauges = indicators({})
      lastRead = 0
      const task = finish('设备连接已断开，录制中断。')
      publish()
      return task
    },
    dispose() { disposed = true; return finish() }
  }
}

module.exports = { createCapture }
