import { createRectifier } from './camera-rectify.js'
import { createTactile } from './hands.js'

const cameraNames = { front: '头部广角', left: '左腕', right: '右腕' }
const fingers = ['拇指', '食指', '中指', '无名指', '小指']
const motorNames = ['拇指弯曲', '拇指辅助', ...fingers.slice(1)]
const modeNames = new Map(Object.entries({
  hold: '原位保持', vision: 'Vision Pro', api: 'VLA / API', manual: '手动关节控制', stopped: '已停止接收动作'
}))
const finite = Number.isFinite
const age = value => finite(value) && value >= 0 ? Math.round(value) + ' ms' : '—'
const pad = n => String(n).padStart(2, '0')

function stamp(time) {
  if (!finite(time) || time < 0) return '—'
  const ms = Math.round(time * 1000)
  const h = Math.floor(ms / 3600000)
  return (h ? h + ':' : '') + pad(Math.floor(ms / 60000) % 60) + ':' +
    pad(Math.floor(ms / 1000) % 60) + '.' + String(ms % 1000).padStart(3, '0')
}

function add(parent, tag, className = '', text = '') {
  const node = document.createElement(tag)
  node.className = className
  if (text !== '') node.textContent = text
  parent.append(node)
  return node
}

function update(el, value) {
  if (el.textContent !== value) el.textContent = value
}

let limitsPromise
function jointLimits() {
  limitsPromise ??= fetch('./Model/g1.json').then(res => res.json()).then(parts => {
    const limits = []
    for (const part of parts) if (part.index != null) limits[part.index] = part.limits
    return limits
  }).catch(() => [])
  return limitsPromise
}

function jointReadings(root, limits, tape) {
  const panel = add(root, 'div', 'card pb-block')
  const head = add(panel, 'div', 'row')
  add(head, 'strong', '', '关节角')
  const status = add(head, 'span', 'grow small muted')
  const units = add(head, 'div', 'segmented')
  const degrees = add(units, 'button', '', '度')
  const radians = add(units, 'button', '', '弧度')
  const body = add(panel, 'div', 'pb-pairs')
  const cells = []
  const axis = (row, i) => {
    const cell = add(row, 'span', 'pb-angle')
    const rail = add(cell, 'span', 'pb-rail')
    const mark = add(rail, 'span')
    const label = add(cell, 'span')
    cells[i] = { cell, rail, mark, label }
  }
  function pairs(title, offset, names) {
    const col = add(body, 'div', 'pb-table')
    for (const text of [title, '左', '右']) add(col, 'span', 'muted', text)
    names.forEach((name, i) => {
      add(col, 'span', '', name)
      axis(col, offset + i)
      axis(col, offset + names.length + i)
    })
  }
  pairs('双臂', 15, ['肩俯仰', '肩侧摆', '肩旋转', '肘关节', '腕滚转', '腕俯仰', '腕偏航'])
  pairs('双腿', 0, ['髋俯仰', '髋侧摆', '髋旋转', '膝关节', '踝俯仰', '踝侧摆'])
  const waist = add(panel, 'div', 'pb-waist')
  for (const [i, name] of ['腰部偏航', '腰部滚转', '腰部俯仰'].entries()) {
    add(waist, 'span', 'muted', name)
    axis(waist, 12 + i)
  }
  let rad = localStorage.getItem('g1.library.radians') === '1'
  let sample
  function render(point) {
    sample = point
    const joints = Array.isArray(point?.joints) && point.joints.length === 29 ? point.joints : null
    update(status, joints ? joints.filter(finite).length + ' 轴 · 采样 ' + stamp(point.t) :
      tape.jointCount ? '此时无关节采样' : '未录制关节角')
    cells.forEach(({ cell, rail, mark, label }, i) => {
      const value = joints?.[i]
      const text = !finite(value) ? '—' : rad ? value.toFixed(3) : (value * 180 / Math.PI).toFixed(1) + '°'
      const [lo, hi] = limits[i] ?? []
      const fraction = finite(value) && hi > lo ? (value - lo) / (hi - lo) : NaN
      const outside = fraction < 0 || fraction > 1
      rail.hidden = !finite(fraction)
      if (finite(fraction)) mark.style.left = Math.min(1, Math.max(0, fraction)) * 100 + '%'
      cell.classList.toggle('warn', outside)
      cell.title = 'SDK 关节 ' + i + ' · ' + text + (rad ? ' rad' : '') + (outside ? ' · 超出模型行程' : '')
      update(label, text)
    })
  }
  function setUnits(useRadians) {
    rad = useRadians
    for (const [button, active] of [[degrees, !rad], [radians, rad]]) {
      button.classList.toggle('active', active)
      button.setAttribute('aria-pressed', String(active))
    }
    render(sample)
  }
  degrees.onclick = radians.onclick = event => {
    setUnits(event.currentTarget === radians)
    localStorage.setItem('g1.library.radians', rad ? '1' : '0')
  }
  setUnits(rad)
  return render
}

function sensors(root, tape, limits) {
  const panel = add(root, 'div', 'card pb-block')
  const head = add(panel, 'div', 'row')
  add(head, 'strong', '', '灵巧手电机')
  const status = add(head, 'span', 'muted small')
  const table = add(panel, 'div', 'pb-motors')
  for (const text of ['', ...motorNames]) add(table, 'span', 'muted', text)
  const rows = ['左手', '右手'].map(side => {
    add(table, 'span', 'muted', side)
    return motorNames.map(() => add(table, 'span'))
  })
  const renderJoints = jointReadings(root, limits, tape)
  const renderTouch = createTactile(add(root, 'div'), true)
  const extras = add(root, 'details', 'card pb-extras')
  add(extras, 'summary', '', '采样信息')
  const sampleStatus = add(extras, 'div', 'muted small')
  const delays = add(extras, 'div', 'muted small')
  const orientation = add(extras, 'div', 'muted small')
  return point => {
    const handAge = point?.handAgeMs
    const fresh = handAge == null || finite(handAge) && handAge >= 0 && handAge < 250
    const valid = [point?.handLeft, point?.handRight].map((values, side) => {
      const present = fresh && Array.isArray(values) && values.length === 6 &&
        values.every(v => finite(v) && v >= 0 && v <= 1)
      rows[side].forEach((cell, i) => update(cell, present ? values[i].toFixed(3) : '—'))
      return present
    })
    update(status, valid.every(Boolean) ? '归一化位置 0–1' :
      valid.some(Boolean) ? '位置 0–1 · ' + (valid[0] ? '右' : '左') + '手无数据' :
        tape.handCount ? '此时无有效电机采样' : '未录制电机位置')
    renderJoints(point)
    renderTouch({ ...point, simulated: tape.simulated, recorded: tape.touchCount > 0 || tape.touchStatusCount > 0 })
    const mode = typeof point?.mode === 'string' ? modeNames.get(point.mode) ?? point.mode : '—'
    update(sampleStatus, point ? '采样时间 ' + stamp(point.t) + ' · 模式 ' + mode +
      ' · 设备计数 ' + (finite(point.tick) ? point.tick : '—') : '当前时间点没有传感器采样。')
    update(delays, point ? '反馈延迟 ' + age(point.feedbackAgeMs) + ' · 手部 ' + age(point.handAgeMs) +
      ' · 触觉 ' + age(point.touchAgeMs) : '')
    const rpy = point?.rpy
    update(orientation, Array.isArray(rpy) && rpy.length === 3 && rpy.every(finite) ?
      ['横滚', '俯仰', '偏航'].map((name, i) => name + ' ' + (rpy[i] * 180 / Math.PI).toFixed(1) + '°').join(' · ') : '')
  }
}

function summary(root, tape, info, corrected) {
  const panel = add(root, 'div', 'card pb-summary muted small')
  const line = (text, warn = false) => add(panel, 'div', warn ? 'warn' : '', text)
  const meta = tape.robot
  if (meta) {
    const source = ['vision', 'vision_estop', 'headset'].includes(meta.source) ? 'Vision Pro' :
      ['mac', 'mac_estop', 'mac_live'].includes(meta.source) ? 'Mac' :
        ['win', 'windows', 'win_live', 'win_estop'].includes(meta.source) ? 'Windows' : 'PC2'
    if (meta.kind === 'emergency') line(source + ' 触发急停，保留了急停前 ' + stamp(meta.duration) + ' 的数据。')
    if (meta.kind === 'live') line(source + ' 手动保存，保留了点击前 ' + stamp(meta.duration) + ' 的缓存数据。')
    if (meta.referenceOnly?.length) {
      const names = meta.referenceOnly.map(key => (key.startsWith('touchLeft') ? '左' : '右') + fingers[Number(key.at(-1))])
      line(names.join('、') + '触觉异常。原始包已保存，异常值仅供参考。', true)
    }
    if (meta.missing?.length) {
      const labels = new Map(Object.entries({ ...cameraNames, telemetry: '传感器', sensors: '传感器',
        body: '关节', joints: '关节', handLeft: '左手', handRight: '右手', touchLeft: '左手触觉',
        touchRight: '右手触觉', interrupted: '录制中断' }))
      line('缺失或中断的通道有' + meta.missing.map(key => labels.get(key) || key).join('、') + '。', true)
    }
    line('原始传感器、动作及触觉包保存在 sensors.jsonl。原图保留在 colors 文件夹。')
  }
  if (info.cameras.length) {
    line(info.cameras.map(({ id, count }) => cameraNames[id] + ' ' + count + ' 帧').join('  ·  '))
    if (corrected) line('画面按打开录制时的本机标定参数校正。')
    line('源帧率按相邻帧时间差的中位数计算，回放不插帧。')
  }
  line('传感器采样 ' + info.samples + '  ·  关节 ' + tape.jointCount + '  ·  手指电机 ' +
    tape.handCount + '  ·  触觉 ' + tape.touchCount)
  if (tape.touchStatusCount) line('含指尖状态字的采样 ' + tape.touchStatusCount + ' 条，触觉读数与状态分开统计。')
  if (tape.touchReferenceCount) line('含持续触发参考值的采样 ' + tape.touchReferenceCount + ' 条，参考通道不计入有效触觉。')
  line('画面取最近 330 ms 内的帧，传感器取最近 280 ms 内的采样。超出范围留空。')
}

function cameraTiles(root, cameras, settings, corrected) {
  const grid = add(root, 'div', 'pb-grid')
  grid.hidden = !cameras.length
  grid.style.setProperty('--pb-count', String(cameras.length || 1))
  const tiles = new Map()
  let focus = null
  for (const { id, rate } of cameras) {
    const tile = add(grid, cameras.length > 1 ? 'button' : 'div', 'pb-tile')
    const view = add(tile, 'span', 'pb-view')
    const canvas = add(view, 'canvas')
    canvas.hidden = true
    const message = add(view, 'span', 'pb-missing', '读取中…')
    if (rate) {
      const fps = rate < 0.1 ? '<0.1' : rate.toFixed(Math.abs(Math.round(rate) - rate) < 0.05 ? 0 : 1)
      add(view, 'span', 'pb-rate', '源 ' + fps + ' fps').title = '源帧率不随回放倍速变化'
    }
    const caption = add(tile, 'span', 'pb-caption')
    add(caption, 'span', '', cameraNames[id])
    const time = add(caption, 'span', 'mono')
    const zoom = add(caption, 'span')
    const optics = corrected ? settings?.[id]?.optics : null
    let renderer
    let lastKey
    function paint(picture, image) {
      update(time, picture ? stamp(picture.t) : '—')
      const key = picture?.key ?? null
      if (lastKey === key) return
      lastKey = key
      let error = corrected && !optics ? '请检查相机标定' : !picture ? '此时无帧' : !image ? '文件不可读' : ''
      if (!error) {
        try {
          renderer ??= createRectifier(canvas)
          renderer.draw(image, optics)
        } catch (e) { error = e.message }
      }
      canvas.hidden = !!error
      message.hidden = !error
      update(message, error)
    }
    tiles.set(id, { tile, zoom, paint, dispose: () => renderer?.dispose() })
    if (cameras.length > 1) tile.onclick = () => {
      focus = focus === id ? null : id
      layout()
    }
  }
  function layout() {
    if (tiles.size === 1) return
    grid.classList.toggle('pb-focus', !!focus)
    for (const [id, { tile, zoom }] of tiles) {
      tile.classList.toggle('pb-large', focus === id)
      tile.title = focus === id ? '恢复并排' : '放大' + cameraNames[id] + '画面'
      tile.setAttribute('aria-pressed', String(focus === id))
      update(zoom, focus === id ? '↙' : '↗')
    }
  }
  layout()

  // Failed decodes are cached too. Eviction happens after the entire group
  // has been drawn, so one image cannot close another still in use.
  const cache = new Map()
  let bytes = 0
  let disposed = false
  async function decode(pictures) {
    await Promise.all(pictures.map(async ({ key, bytes: data }) => {
      if (cache.has(key)) {
        const image = cache.get(key)
        cache.delete(key)
        cache.set(key, image)
        return
      }
      let image = null
      if (data?.byteLength) {
        try {
          image = await createImageBitmap(new Blob([data], { type: 'image/jpeg' }))
        } catch { /* Show the gap without suppressing other channels. */ }
      }
      if (disposed) { image?.close(); return }
      if (image) bytes += image.width * image.height * 4
      cache.set(key, image)
    }))
  }
  function trim() {
    while (cache.size > 30 || bytes > 48 * 1024 * 1024) {
      const [key, image] = cache.entries().next().value
      if (image) {
        bytes -= image.width * image.height * 4
        image.close()
      }
      cache.delete(key)
    }
  }
  return {
    keys: () => [...cache.keys()],
    decode,
    trim,
    show(pictures) {
      for (const [id, tile] of tiles) {
        const picture = pictures.find(p => p.id === id)
        tile.paint(picture, cache.get(picture?.key))
      }
    },
    dispose() {
      disposed = true
      for (const tile of tiles.values()) tile.dispose()
      for (const image of cache.values()) image?.close()
      cache.clear()
    }
  }
}

function player(root, ctx, key, tape, info, limits, fail) {
  const corrected = !tape.simulated && (!!tape.robot || tape.source === 'G1 · USB')
  const panel = add(root, 'div', 'card pb-block pb-player')
  const tiles = cameraTiles(panel, info.cameras, ctx.state.cameras?.settings, corrected)
  const track = add(panel, 'input', 'pb-track')
  track.type = 'range'
  track.min = '0'
  track.max = String(info.duration)
  track.step = 'any'
  track.value = String(info.start)
  track.disabled = !info.duration
  track.setAttribute('aria-label', '回放时间轴')
  track.title = '拖动时间轴或用左右方向键逐点查看画面和传感器'
  const controls = add(panel, 'div', 'row pb-controls')
  const previous = add(controls, 'button', '', '⏮')
  const toggle = add(controls, 'button', 'primary', '▶')
  const next = add(controls, 'button', '', '⏭')
  previous.title = '上一个采样点'
  next.title = '下一个采样点'
  previous.setAttribute('aria-label', previous.title)
  next.setAttribute('aria-label', next.title)
  const clock = add(controls, 'div', 'mono grow')
  const position = add(clock, 'span', '', stamp(info.start))
  add(clock, 'span', 'muted', ' / ' + stamp(info.duration))
  const rate = add(controls, 'select')
  rate.setAttribute('aria-label', '播放速度')
  for (const speed of [0.25, 0.5, 1, 1.5, 2]) add(rate, 'option', '', speed + '×').value = speed
  rate.value = '1'
  const readouts = sensors(root, tape, limits)
  summary(root, tape, info, corrected)

  let closed = false, playing = false, resume = false, busy = false
  let queued = null, frame = null, base = info.start, start = 0, cursor = info.start
  let presented = null, version = 0, lastTick = 0

  function refresh() {
    toggle.disabled = !info.duration || !presented
    toggle.title = playing ? '暂停回放' : '播放录制'
    toggle.setAttribute('aria-label', toggle.title)
    update(toggle, playing ? 'Ⅱ' : '▶')
    previous.disabled = presented?.previous == null
    next.disabled = presented?.next == null
  }
  function anchor() {
    start = performance.now()
    base = cursor
  }
  function pause() {
    playing = resume = false
    cancelAnimationFrame(frame)
    refresh()
  }
  function play() {
    if (!info.duration || playing || closed) return
    if (cursor >= info.duration) seek(0)
    playing = true
    anchor()
    frame = requestAnimationFrame(tick)
    refresh()
  }
  function tick(now) {
    if (!playing || closed) return
    frame = requestAnimationFrame(tick)
    if (busy || now - lastTick < 32) return
    lastTick = now
    const target = Math.min(info.duration, base + Math.max(0, now - start) * Number(rate.value) / 1000)
    resolve(target, false)
  }
  // One request in flight. Explicit seeks coalesce while disk or JPEG decode
  // is busy. A late autoplay result must never overwrite an explicit pause.
  async function resolve(time, explicit) {
    const rev = version
    busy = true
    try {
      const group = await ctx.call('playback.seek', key, time, tiles.keys())
      if (closed || rev !== version || (!explicit && !playing)) return
      await tiles.decode(group.pictures)
      if (closed || rev !== version || (!explicit && !playing)) return
      tiles.show(group.pictures)
      if (!presented || presented.sample?.t !== group.sample?.t) readouts(group.sample)
      presented = group
      presented.pictures = [] // Do not retain compressed frames after decoding.
      cursor = group.time
      track.value = String(cursor)
      update(position, stamp(cursor))
      track.setAttribute('aria-valuetext', stamp(cursor))
      if (explicit) anchor()
      if (cursor >= info.duration) pause()
      refresh()
    } catch (err) {
      if (!closed) fail(err)
    } finally {
      tiles.trim()
      busy = false
      if (queued != null && !closed) {
        const target = queued
        queued = null
        resolve(target, true)
      }
    }
  }
  function seek(time) {
    version++
    cursor = Math.max(0, Math.min(time, info.duration))
    track.value = String(cursor)
    if (busy) queued = cursor
    else resolve(cursor, true)
  }
  function step(direction) {
    const target = presented?.[direction]
    if (target != null) { pause(); seek(target) }
  }

  previous.onclick = () => step('previous')
  next.onclick = () => step('next')
  toggle.onclick = () => playing ? pause() : play()
  rate.onchange = anchor
  track.oninput = () => {
    if (playing) { pause(); resume = true }
    seek(track.valueAsNumber)
  }
  track.onchange = () => {
    if (resume && cursor < info.duration) play()
    resume = false
  }
  track.onkeydown = e => {
    if (['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown'].includes(e.key)) {
      e.preventDefault()
      step(e.key === 'ArrowRight' || e.key === 'ArrowUp' ? 'next' : 'previous')
    }
  }
  const hide = () => { if (document.hidden) pause() }
  window.addEventListener('blur', pause)
  document.addEventListener('visibilitychange', hide)
  refresh()
  seek(info.start)
  return {
    pause,
    dispose() {
      closed = true
      pause()
      window.removeEventListener('blur', pause)
      document.removeEventListener('visibilitychange', hide)
      tiles.dispose()
    }
  }
}

// A unique handle per mount prevents late cleanup from closing a newer take.
export function mountPlayback(root, ctx, tape) {
  let active = true, key, controller
  const view = add(root, 'div', 'stack pb-root')
  function stop() {
    controller?.dispose()
    controller = null
    if (key) ctx.call('playback.close', key).catch(() => {})
    key = null
  }
  function fail(error) {
    if (!active) return
    stop()
    view.replaceChildren()
    const notice = add(view, 'div', 'card row')
    add(notice, 'span', 'grow warn', error.message || '无法打开录制。')
    add(notice, 'button', '', '重试').onclick = open
  }
  async function open() {
    view.replaceChildren()
    add(view, 'div', 'card muted', '正在读取时间索引…')
    key = crypto.randomUUID()
    try {
      const [info, limits] = await Promise.all([ctx.call('playback.open', tape.id, key), jointLimits()])
      if (!active) return
      view.replaceChildren()
      controller = player(view, ctx, key, tape, info, limits, fail)
    } catch (err) { fail(err) }
  }
  open()
  const cleanup = () => {
    active = false
    stop()
    view.remove()
  }
  cleanup.pause = () => controller?.pause()
  return cleanup
}
