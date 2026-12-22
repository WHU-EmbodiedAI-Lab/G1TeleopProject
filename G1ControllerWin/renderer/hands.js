// Live PC2 snapshots and recorded TapePoints use the same sensor interpretation.
const SIDES = [{ key: 'left', title: '左手', first: 29 }, { key: 'right', title: '右手', first: 35 }]
const MOTORS = ['拇指弯曲', '拇指辅助旋转', '食指', '中指', '无名指', '小指']
const FINGERS = ['拇指', '食指', '中指', '无名指', '小指']
const CAPACITIVE = 'stark_get_touch_status.normal_force1'
const PRESSURE = 'PressureDetailedItem.peak9'
const CAP_GROUPS = [['法向力', 0, 3], ['切向力', 3, 6], ['切向方向', 6, 9], ['自接近', 9, 11], ['互接近', 11, 12]]
const PRESSURE_GROUPS = [['压力 1–3', 0, 3], ['压力 4–6', 3, 6], ['压力 7–9', 6, 9]]
const EXPIRES = 250
const arrayOf = (input, count) => Array.isArray(input) && input.length === count
const uint = (n, max = 65535) => Number.isInteger(n) && n >= 0 && n <= max
const hex = (n, width) => '0x' + n.toString(16).toUpperCase().padStart(width, '0')

function add(parent, tag, classes, label) {
  const node = document.createElement(tag)
  if (classes) node.className = classes
  if (label != null) node.textContent = label
  parent.append(node)
  return node
}

function setText(node, label) {
  if (node.textContent !== label) node.textContent = label
}

function ageOf(age, elapsed) {
  return Number.isFinite(age) && age >= 0 ? age + elapsed : null
}

function ageText(age) {
  if (!Number.isFinite(age)) return '时效未知'
  return age >= 249.95 && age < EXPIRES ? '<250 ms' : age.toFixed(1) + ' ms'
}

function sourceOf(value, key) {
  if (typeof value !== 'string') return ''
  if (!value.includes('=')) return value.trim()
  const pairs = value.split(',').map(pair => pair.split('=')).filter(pair => pair[0].trim() === key)
  return pairs.length === 1 && pairs[0].length === 2 ? pairs[0][1].trim() : ''
}

function reason(flags) {
  const issues = []
  if (flags & 1) issues.push('原始值异常')
  if (flags & 2) issues.push('原始数据未更新')
  if (flags & 4) issues.push('单通道持续触发超过 10 秒')
  if (flags & 0xf8) issues.push('未知标志 ' + hex(flags & 0xf8, 2))
  return issues.join('、') || '正常'
}

function validRow(row, capacitive, summary) {
  return arrayOf(row, capacitive ? 12 : 9) &&
    row.every((n, i) => uint(n, i < 9 ? 65535 : 4294967295)) &&
    (capacitive ? row[0] : Math.max(...row)) === summary
}

// Missing status within a supplied array denotes an absent finger. The high
// byte is only a packet number. Only an isolated 0x04 may have reference data.
function readFinger(value, raw, word, timeout, kind, historical) {
  if (word !== undefined && !uint(word)) return {}
  const flags = word == null ? 0 : word & 0xff
  const finger = { word, flags }
  if (flags === 4) {
    if (value == null && raw == null && validRow(timeout, true, timeout?.[0])) {
      finger.reference = timeout
      // Tangential direction (6–8) isn't a pressure or proximity signal.
      finger.signal = timeout.some((n, i) => (i < 6 || i > 8) && n !== 0)
    }
    return finger
  }
  if (flags || value == null) return finger
  if (!Number.isFinite(value)) return { ...finger, invalid: true }
  if (kind === 'simulation') {
    if (value >= 0 && value <= 100) finger.value = value
  } else if (kind === 'legacy') {
    finger.value = value
  } else if (uint(value) && ((historical && raw === undefined) || validRow(raw, kind === CAPACITIVE, value))) {
    finger.value = value
    finger.raw = raw
  } else {
    finger.invalid = true
  }
  return finger
}

function readSide(point, side, historical, elapsed) {
  // PC2 uses snake_case, while macOS recording files use camelCase.
  const get = key => !historical || Object.hasOwn(point, key)
    ? point[key] : point[key.replace(/_(.)/g, (_, c) => c.toUpperCase())]
  const key = side.key
  const values = get('touch_' + key)
  const raw = get('touch_raw_' + key)
  const words = get('touch_status_' + key)
  const timeout = get('touch_timeout_' + key)
  const result = { ...side, fingers: [], message: historical ? '此侧无记录' : '未收到数据' }
  if (values == null && raw == null && words == null) return result
  const ownAge = get('touch_' + key + '_age_ms')
  const sampleAge = ownAge ?? get('touch_age_ms')
  const age = ageOf(sampleAge, elapsed)
  result.age = age
  result.aggregate = ownAge == null && age != null
  result.stamp = get('touch_' + key + '_ns')
  if (age >= EXPIRES) return { ...result, message: '已过期' }
  result.message = '数据无效'
  if ((age == null && (!historical || sampleAge != null)) ||
      (values != null && !arrayOf(values, 5))) return result

  const source = sourceOf(get('touch_source'), key)
  const unit = get('touch_unit')
  const simulated = point.simulation === true || point.simulated === true
  const hardware = source === CAPACITIVE || source === PRESSURE
  const status = source === CAPACITIVE ? words : null
  let kind = source
  if (hardware) {
    if (simulated || unit !== 'raw_count' || (status != null && !arrayOf(status, 5))) return result
    if (!arrayOf(raw, 5) && !(raw == null && (historical || status != null))) return result
  } else if (source === 'simulation') {
    if (!simulated || unit !== '%') return result
  } else {
    if (!historical || words != null) return result
    kind = 'legacy'
  }
  const fingers = FINGERS.map((_, i) => readFinger(values?.[i], raw?.[i],
    status == null ? undefined : status[i] ?? null, arrayOf(timeout, 5) ? timeout[i] : null, kind, historical))
  if (!fingers.some(f => f.word != null || f.value != null || f.invalid)) return result
  const meaning = kind === CAPACITIVE ? '电容型 · 法向力 1' :
    kind === PRESSURE ? '压力型 · 九点最大值' : kind === 'simulation' ? '模拟百分比' : '历史摘要 · 来源未核实'
  return { ...result, message: '', kind, hardware, source, meaning, fingers }
}

function tactileSummary(sides, historical, recorded) {
  const fingers = sides.flatMap(s => s.fingers)
  const count = fingers.filter(f => f.value != null).length
  const faults = fingers.filter(f => f.flags && f.flags !== 4).length
  const sustained = fingers.filter(f => f.flags === 4).length
  const refs = fingers.filter(f => f.reference).length
  const missing = sustained - refs
  if (sides.some(s => s.hardware)) {
    return '有效 ' + count + '/10 · 参考 ' + refs + ' · 其他异常 ' + faults + (missing ? ' · 仅状态 ' + missing : '')
  }
  if (count) return (sides.some(s => s.kind === 'simulation') ? '模拟百分比' : '历史摘要') + ' · ' + count + '/10 有值'
  if (sides.some(s => s.message === '已过期')) return '触觉数据已过期'
  if (sides.some(s => s.message === '数据无效')) return '未收到有效触觉数据'
  if (historical) return recorded ? '此时无触觉采样' : '未录制触觉'
  return '未收到触觉数据'
}

function warnings(sides) {
  const lines = []
  for (const side of sides) {
    const groups = new Map()
    side.fingers.forEach((f, i) => {
      let issue
      if (f.flags === 4) {
        issue = '持续触发超过 10 秒，'
        if (!f.reference) issue += '仅有状态字，无可用参考读数。'
        else if (f.signal) issue += '参考通道有压力或接近信号，请检查是否受压或被遮挡。'
        else issue += '压力和接近通道均为零，请检查传感器基线。'
      } else if (f.flags) issue = reason(f.flags)
      else if (f.invalid) issue = '原始通道与摘要不匹配或超出范围'
      else return
      if (!groups.has(issue)) groups.set(issue, [])
      groups.get(issue).push(FINGERS[i])
    })
    for (const [issue, names] of groups) lines.push(side.title + names.join('、') + ' · ' + issue)
  }
  return lines.join('\n')
}

function renderValue(node, side, i) {
  const f = side.fingers[i] || {}
  let label = '—'
  if (f.reference) label = '参考 ' + f.reference[0]
  else if (f.flags === 4) label = '持续触发'
  else if (f.flags || f.invalid) label = '异常'
  else if (f.value != null) label = side.kind === 'simulation' ? f.value.toFixed(1) + '%' : String(f.value)
  setText(node, label)
  node.classList.toggle('warn', !!(f.flags || f.invalid))
  node.classList.toggle('muted', label === '—')
  const ratio = Math.min((f.value || 0) / 100, 1)
  const tint = ratio < 0.34 ? 'rgba(32,178,104,' + (0.14 + 0.3 * ratio / 0.34) + ')' :
    ratio < 0.67 ? 'rgba(245,186,21,' + (0.18 + 0.32 * (ratio - 0.34) / 0.33) + ')' :
      'rgba(237,76,65,' + (0.22 + 0.36 * (ratio - 0.67) / 0.33) + ')'
  node.style.backgroundColor = ratio > 0 ? tint : ''
  return f.flags && !f.reference ? reason(f.flags) : label === '—' ? '无数据' : label
}

function detailPanel(parent, side) {
  const panel = add(parent, 'section', 'gh-detail gh-' + side.key)
  const head = add(panel, 'div', 'row')
  add(head, 'strong', 'gh-side-name grow', side.title)
  const age = add(head, 'span', 'small muted')
  const meaning = add(panel, 'div', 'gh-meaning')
  const source = add(panel, 'div', 'small mono muted gh-source')
  const packet = add(panel, 'div', 'small')
  const hint = add(panel, 'div', 'small')
  const grid = add(panel, 'div', 'gh-channels')
  const rows = CAP_GROUPS.map(() => {
    const line = add(grid, 'div', 'gh-channel')
    return { line, title: add(line, 'span', 'muted'), cells: Array.from({ length: 3 }, () => add(line, 'span')) }
  })
  return (data, i) => {
    const f = data.fingers[i] || {}
    setText(age, data.message && data.age == null ? '' : (data.aggregate ? '合并最大 ' : '') + ageText(data.age))
    age.title = Number.isSafeInteger(data.stamp) ? '机载单调时钟 ' + data.stamp + ' ns' : '未记录机载采样时刻'
    setText(meaning, data.message || data.meaning)
    meaning.classList.toggle('muted', !!data.message)
    setText(source, data.source || '')
    setText(packet, f.word == null ? '' : '状态 ' + hex(f.word, 4) + ' · 包序号 ' + (f.word >> 8) + ' · ' +
      (f.flags === 4 ? '持续触发' : f.flags ? '异常' : '正常'))
    packet.classList.toggle('warn', !!f.flags)
    packet.title = f.word == null ? '' : reason(f.flags)
    const channels = f.raw ?? f.reference
    let notice = ''
    if (f.reference) notice = '持续触发 · 仅参考 ' + f.reference[0]
    else if (f.flags === 4) notice = '此指未记录可用的参考通道'
    else if (f.flags) notice = '异常指无有效通道读数'
    else if (f.invalid) notice = '该指通道无效'
    else if (!channels && data.hardware) notice = f.value == null ? '该指无数据' : '此采样仅有摘要'
    setText(hint, notice)
    hint.classList.toggle('warn', !!(f.flags || f.invalid))
    grid.hidden = !channels
    if (!channels) return
    const groups = data.kind === PRESSURE ? PRESSURE_GROUPS : CAP_GROUPS
    rows.forEach(({ line, title, cells }, j) => {
      const group = groups[j]
      line.hidden = !group
      if (!group) return
      const [name, start, end] = group
      setText(title, name)
      cells.forEach((cell, k) => setText(cell, start + k < end ? String(channels[start + k]) : ''))
    })
  }
}

// Selection belongs to the mounted view and survives a missing sample or seek.
export function createTactile(root, historical = false) {
  const card = add(root, 'section', 'card gh-touch')
  const head = add(card, 'div', 'row')
  add(head, 'h3', 'grow', '指尖触觉')
  const summary = add(head, 'span', 'small muted')
  const matrix = add(card, 'div', 'gh-matrix')
  const legend = add(matrix, 'div', 'gh-column small')
  add(legend, 'span', 'muted', '手指')
  SIDES.forEach(s => add(legend, 'strong', 'gh-side-name gh-' + s.key, s.title))
  let selected = 1
  let sides
  const columns = FINGERS.map((name, i) => {
    const button = add(matrix, 'button', 'gh-column')
    button.type = 'button'
    add(button, 'strong', '', name)
    const cells = SIDES.map(() => add(button, 'span', 'gh-value'))
    button.addEventListener('click', () => {
      selected = i
      showDetails()
    })
    return { button, cells }
  })
  const report = add(card, 'div', 'gh-notice small')
  const sub = add(card, 'div', 'row small')
  const finger = add(sub, 'strong', 'grow')
  add(sub, 'span', 'muted', '点选上方手指切换 · 原始计数未经力学校准')
  const details = add(card, 'div', 'gh-pair')
  const updateDetails = SIDES.map(side => detailPanel(details, side))
  function showDetails() {
    const hardware = sides.some(s => s.hardware)
    sub.hidden = !hardware
    setText(finger, FINGERS[selected] + ' · 原始通道')
    columns.forEach(({ button }, i) => {
      button.disabled = !hardware
      button.setAttribute('aria-pressed', String(hardware && selected === i))
    })
    updateDetails.forEach((fn, i) => fn(sides[i], selected))
  }
  return (point, elapsed = 0) => {
    sides = SIDES.map(side => readSide(point || {}, side, historical, elapsed))
    const alert = warnings(sides)
    setText(summary, tactileSummary(sides, historical, point?.recorded))
    summary.classList.toggle('warn', !!alert)
    setText(report, alert)
    columns.forEach(({ button, cells }, i) => {
      const spoken = cells.map((cell, j) => sides[j].title + ' ' + renderValue(cell, sides[j], i))
      const description = FINGERS[i] + ' · ' + spoken.join('，')
      button.setAttribute('aria-label', description)
      button.title = description
    })
    showDetails()
  }
}

function axisName(id) {
  return (id < 35 ? '左' : '右') + MOTORS[(id - 29) % 6] + '（#' + id + '）'
}

function diagnostics(status, manual) {
  const ids = Array.isArray(manual?.finger_faults)
    ? manual.finger_faults.filter(id => uint(id, 40) && id >= 29) : []
  const faults = new Set(ids)
  // /status also carries the latched mask when manual polling isn't active.
  if (uint(status.finger_fault_mask, 4095)) {
    for (let bit = 0; bit < 12; bit++) {
      if (status.finger_fault_mask & (1 << bit)) faults.add(bit + 29)
    }
  }
  const skipped = new Set(Array.isArray(manual?.model_pose_skipped)
    ? manual.model_pose_skipped.filter(id => uint(id, 40) && id >= 29 && !faults.has(id)) : [])
  const notes = []
  if (faults.size) {
    let warning = Array.from(faults, axisName).join('、') + '跟踪异常，已隔离。'
    if (faults.size === 1 && ids.length === 1 &&
        Number.isFinite(manual.finger_fault_value) && Number.isFinite(manual.finger_fault_limit)) {
      warning += '行程偏差 ' + (manual.finger_fault_value * 100).toFixed(2) +
        '%，限值 ' + (manual.finger_fault_limit * 100).toFixed(2) + '%。'
    }
    if (manual?.finger_fault_paused_vla || status.finger_fault_paused_vla) warning += '上肢 VLA 已暂停。'
    if (manual?.ready && !status.locked && !manual.switching && !manual.locked && status.mode === 'manual') {
      warning += manual.waist_hold ? '保留双臂与腰部持位控制。' : '仍在手动接管中。'
    }
    notes.push(warning + '请检查手指和反馈。')
  }
  if (skipped.size) notes.push(Array.from(skipped, axisName).join('、') + '未到位，暂不跟随模型。')
  const id = manual?.feedback_joint
  if (manual?.reason === 'manual_tracking_error' && uint(id, 40) && id >= 29 && !faults.has(id)) {
    let warning = axisName(id) + '跟踪异常。'
    if (Number.isFinite(manual.feedback_value) && Number.isFinite(manual.feedback_limit)) {
      warning += '行程偏差 ' + (manual.feedback_value * 100).toFixed(1) +
        '%，限值 ' + (manual.feedback_limit * 100).toFixed(1) + '%。'
    }
    notes.push(warning + '请检查是否受阻及反馈是否正常。')
  }
  return { faults, skipped, note: notes.join('\n') }
}

function motorPanel(parent, side) {
  const card = add(parent, 'section', 'card gh-motor gh-' + side.key)
  const head = add(card, 'div', 'row')
  add(head, 'h3', 'gh-side-name grow', side.title)
  const count = add(head, 'span', 'small')
  const rows = MOTORS.map((name, i) => {
    const row = add(card, 'div', 'gh-axis')
    const id = side.first + i
    row.title = axisName(id)
    add(row, 'span', '', name)
    const track = add(row, 'div', 'gh-track')
    track.setAttribute('aria-hidden', 'true')
    const bar = add(track, 'div')
    const alert = add(row, 'span', 'warn small')
    const value = add(row, 'strong', 'gh-position')
    return { id, row, bar, alert, value }
  })
  return (data, age, { faults, skipped }) => {
    const values = data['hand_' + side.key]
    const fresh = age != null && age < EXPIRES
    const valid = fresh && arrayOf(values, 6) && values.every(n => Number.isFinite(n) && n >= 0 && n <= 1)
    setText(count, valid ? '6 / 6' : values == null ? '无数据' : age >= EXPIRES ? '已过期' : '反馈无效')
    count.classList.toggle('muted', !valid)
    card.classList.toggle('gh-missing', !valid)
    rows.forEach(({ id, row, bar, alert, value }, i) => {
      const warning = faults.has(id) ? '已隔离' : skipped.has(id) ? '未到位' : ''
      row.classList.toggle('gh-isolated', !!warning)
      setText(alert, warning)
      setText(value, valid ? values[i].toFixed(3) : '—')
      bar.hidden = !valid
      if (valid) bar.style.transform = 'scaleX(' + values[i] + ')'
    })
    return valid
  }
}

export function mount(root, ctx) {
  const page = add(root, 'div', 'stack gh-hands')
  const header = add(page, 'div', 'row')
  add(header, 'h3', '', '实时电机位置')
  const simulated = add(header, 'span', 'pill warn', '模拟数据')
  add(header, 'div', 'spacer')
  const ageLabel = add(header, 'span', 'muted small')
  const notice = add(page, 'div', 'gh-notice')
  notice.setAttribute('role', 'status')
  const motors = add(page, 'div', 'gh-pair')
  const panels = SIDES.map(side => motorPanel(motors, side))
  const tactile = createTactile(page)
  add(page, 'div', 'small muted gh-note',
    '电机位置按 0–1 显示。录制会保存左右手位置、关节角和可用的指尖触觉。持续触发的参考值单独保存，不计入有效触觉。破折号表示缺失或过期，零表示有效读数。')

  let current
  function refresh() {
    const status = current.connected && current.status || {}
    const manual = current.connected && current.manual
    const elapsed = Number.isFinite(current.statusAt) ? Math.max(0, Date.now() - current.statusAt) : Infinity
    // Do not show a prior lease's "still holding" message after a handover
    // or loss of feedback. The current /status fault mask remains visible.
    const sameSession = manual && elapsed < EXPIRES &&
      (status.runtime_id == null || manual.runtime_id === status.runtime_id) &&
      (status.epoch == null || manual.epoch === status.epoch)
    const age = ageOf(status.hand_age_ms, elapsed)
    const info = diagnostics(status, sameSession ? manual : null)
    simulated.hidden = !status.simulation
    setText(notice, info.note)
    const valid = panels.map(fn => fn(status, age, info)).some(Boolean)
    setText(ageLabel, valid ? '反馈距采样 ' + ageText(age) :
      !current.connected ? '未连接' : age >= EXPIRES ? '手部反馈已过期' : '暂无有效反馈')
    tactile(status, elapsed)
  }
  // Continue ageing measurements between responses, even if polling stalls.
  const unsubscribe = ctx.subscribe(state => {
    const render = !current || current.connected !== state.connected
    current = state
    if (render) refresh()
  })
  const timer = setInterval(refresh, 50)
  return () => {
    clearInterval(timer)
    unsubscribe()
    page.remove()
  }
}
