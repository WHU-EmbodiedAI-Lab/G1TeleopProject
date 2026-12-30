// Task settings and both VLA surfaces use the same main-process task catalog.
// Keep DOM nodes alive across telemetry updates so the caret and IME stay intact.
const utf8 = new TextEncoder()
const bytes = text => utf8.encode(text).length
const sideName = side => side === 'left' ? '左手' : '右手'
const taskPath = task => task.target === 'local' ? task.localPath : task.robotPath
const standard = (side, target) => '~/.local/share/g1-stage-c/' +
  (target === 'local' ? 'windows-' : 'jetson-current/') + side
const selected = v => v.tasks?.find(task => task.id === v.selectedID)
const active = v => Boolean(v.phase && v.phase !== 'idle')
const refs = root => Object.fromEntries([...root.querySelectorAll('[data-vla]')].map(el => [el.dataset.vla, el]))
function display(el, value) {
  const text = String(value ?? '')
  if (el.textContent !== text) el.textContent = text
  el.hidden = !text
}
function errorText(e) {
  return e?.message || String(e)
}
function taskIssue(task, tasks) {
  const { id, name, instruction, target } = task
  if (!name.trim()) return '请填写任务名称。'
  if (Array.from(name).length > 48 || bytes(name) > 192 || /[\p{Cc}\p{Cf}\p{Cs}]/u.test(name))
    return '名称限 48 个字，不能包含换行或控制字符。'
  if (tasks.some(t => t.id !== id && t.name.toLowerCase() === name.trim().toLowerCase()))
    return '已有同名任务，请换一个名称。'
  if (bytes(instruction.trim()) > 512) return '模型指令超过 512 字节，请缩短后保存。'
  if (instruction.includes('<|') || instruction.includes('|>')) return '指令不能包含 <| 和 |> 等模板标记。'
  if (/[\p{Cc}\p{Cf}\p{Cs}]/u.test(instruction.replaceAll('\n', ''))) return '指令允许换行，请删除其他控制字符。'
  for (const machine of ['robot', 'local']) {
    const path = task[machine + 'Path'].trim()
    if (!path && machine !== target) continue
    if (bytes(path) > 2048 || /[\p{Cc}\p{Cf}\p{Cs}]/u.test(path)) return '路径限 2048 字节，不能包含控制字符。'
    if (machine === 'robot' && !/^~?\//.test(path)) return '请填写 PC2 模型目录，以 / 或 ~/ 开头。'
    if (machine === 'local' && !/^(?:[a-z]:[\\/]|~[\\/]|\\\\[^\\?.]+\\[^\\]+)/i.test(path))
      return '请填写 Windows 模型目录，可使用盘符开头的绝对路径或 ~/。'
  }
  return ''
}

export function mount(root, ctx) {
  root.innerHTML = `<div class="stack vla-tasks">
    <div class="row"><span class="muted grow" data-vla="hint"></span><button data-vla="back">返回概览</button></div>
    <div class="vla-columns"><section class="card stack">
      <div class="row"><h3>任务列表</h3><span class="spacer"></span><button data-vla="add">＋ 添加任务</button></div>
      <div class="vla-list" data-vla="list" aria-label="任务列表"></div>
      <div data-vla="emptyList" class="muted small">暂无任务</div></section>
    <div class="card"><div class="vla-empty muted" data-vla="empty">请选择或添加任务</div>
      <fieldset class="stack vla-editor" data-vla="editor" hidden>
      <div class="row"><h3 data-vla="title">任务设置</h3><span class="spacer"></span>
        <button data-vla="remove" class="danger">删除任务…</button></div>
      <label class="vla-field">任务名称<input data-vla="name" placeholder="在概览中显示的名称"></label>
      <div class="vla-field">操作手<div class="segmented" role="group" aria-label="操作手">
        <button data-side="left">左手</button><button data-side="right">右手</button></div></div>
      <div class="vla-field">运行位置<div class="segmented" role="group" aria-label="运行位置">
        <button data-target="robot">机器人 PC2</button><button data-target="local">本机 Windows</button></div></div>
      <div class="vla-edit-block"><div class="row"><strong>模型指令</strong><span class="spacer"></span>
        <span data-vla="tokens" class="small muted"></span><span data-vla="bytes" class="small muted"></span></div>
        <textarea data-vla="instruction" rows="3" spellcheck="false" aria-label="模型指令" placeholder="直接输入模型指令，留空使用模型默认指令"></textarea>
        <div class="small muted">中文和英文按原文发送，建议使用训练时的英文。请写明使用哪只手，并与上方选择保持一致。</div></div>
      <div class="vla-edit-block"><div class="row"><strong>PC2 模型目录 · CUDA</strong>
        <span class="pill" data-vla="robotUse">本次使用</span><span class="spacer"></span>
        <button data-vla="robotReset">恢复默认</button></div>
        <input class="mono" spellcheck="false" data-vla="robotPath" aria-label="PC2 模型目录">
      </div><div class="vla-edit-block"><div class="row"><strong>Windows 模型目录 · CUDA / CPU</strong>
        <span class="pill" data-vla="localUse">本次使用</span><span class="spacer"></span>
        <button data-vla="choose">选择…</button><button data-vla="localReset">恢复默认</button></div>
        <input class="mono" spellcheck="false" data-vla="localPath" aria-label="Windows 模型目录">
        <div class="small muted">分别填写两台设备上包含 manifest.json 和 stage_c.pt 的可信模型目录。</div></div>
      <div data-vla="issue" class="warn" role="status"></div>
      <div class="row"><span class="spacer"></span><button data-vla="cancel">取消</button>
        <button data-vla="save" class="primary">保存并选用</button></div></fieldset></div></div></div>`
  const ui = refs(root)
  let v = {}, draft, lastList, lastValue, busy = false, disposed = false
  let token = {}, timer

  function countPrompt(text) {
    if (token.text === text) return
    clearTimeout(timer)
    const check = token = {text, pending: Boolean(text && bytes(text) <= 512)}
    if (!check.pending) return
    timer = setTimeout(async () => {
      try {
        const result = await ctx.call('vla.count', text)
        check.count = result.count
        check.error = result.error
      } catch (error) {
        check.error = errorText(error)
      }
      check.pending = false
      if (!disposed && check === token) render()
    }, 220)
  }

  function render() {
    const tasks = v.tasks || []
    const value = draft || selected(v)
    const locked = active(v) || busy
    const listKey = JSON.stringify([tasks, value?.id])
    if (listKey !== lastList) {
      lastList = listKey
      ui.list.replaceChildren(...tasks.map(task => {
        const item = document.createElement('button')
        item.dataset.task = task.id
        item.title = task.name + '\n' + taskPath(task)
        item.setAttribute('aria-pressed', String(value?.id === task.id))
        const name = document.createElement('strong')
        name.textContent = task.name
        const hint = document.createElement('span')
        hint.className = 'muted small'
        hint.textContent = (task.target === 'local' ? 'Windows' : 'PC2') + ' · ' + sideName(task.side)
        item.append(name, hint)
        return item
      }))
    }
    display(ui.hint, active(v) ? '请先停止 VLA，再切换任务或修改模型。' :
      draft ? '更改尚未保存，离开此页会放弃更改。' : '选择任务后，可回到概览启动 VLA 并发送指令。')
    ui.add.disabled = locked || !!draft
    ui.back.disabled = !!draft || busy
    ui.emptyList.hidden = tasks.length > 0
    for (const item of ui.list.children) item.disabled = locked || !!draft
    ui.editor.disabled = locked
    ui.empty.hidden = !!value
    ui.editor.hidden = !value
    if (!value) { lastValue = null; countPrompt(''); return }
    const adding = !tasks.some(item => item.id === value.id)
    ui.remove.hidden = adding
    ui.remove.disabled = !!draft
    ui.cancel.disabled = !draft
    display(ui.title, adding ? '添加任务' : '任务设置')
    if (value !== lastValue) {
      for (const key of ['name', 'instruction', 'localPath', 'robotPath']) {
        if (ui[key].value !== value[key]) ui[key].value = value[key] ?? ''
      }
      for (const key of ['side', 'target']) {
        for (const button of ui.editor.querySelectorAll('[data-' + key + ']')) {
          const pressed = value[key] === button.dataset[key]
          button.classList.toggle('active', pressed)
          button.setAttribute('aria-pressed', String(pressed))
        }
      }
      for (const machine of ['local', 'robot']) {
        const path = standard(value.side, machine)
        ui[machine + 'Path'].placeholder = path
        ui[machine + 'Use'].hidden = value.target !== machine
        ui[machine + 'Reset'].disabled = path === value[machine + 'Path']
      }
      lastValue = value
    }
    const prompt = value.instruction.trim()
    countPrompt(prompt)
    const issue = taskIssue(value, tasks) || token.error
    const length = bytes(prompt)
    display(ui.tokens, token.pending ? '正在分词…' : !token.error && token.count != null ? token.count + ' / 128 词元' : '')
    display(ui.bytes, length + ' / 512 字节')
    ui.bytes.classList.toggle('warn', length > 512)
    display(ui.issue, issue)
    ui.save.disabled = !draft || !!issue || token.pending
  }

  function edit(patch) {
    if (busy || active(v)) return
    const saved = selected(v)
    draft = {...(draft || saved), ...patch}
    if (saved && Object.keys(draft).every(key => draft[key] === saved[key])) draft = null
    render()
  }

  async function commit(action, arg) {
    if (busy || active(v)) return
    busy = true
    render()
    try {
      await ctx.call(action, arg)
      if (disposed) return
      draft = null
      if (action === 'vla.save') ctx.toast('已保存并选用「' + arg.name + '」', 'success')
    } catch (error) {
      if (!disposed) ctx.toast(errorText(error), 'error')
    } finally {
      busy = false
      if (!disposed) render()
    }
  }

  ui.list.onclick = event => {
    if (draft) return
    const id = event.target.closest('button')?.dataset.task
    if (id && id !== v.selectedID) commit('vla.select', id)
  }
  ui.back.onclick = () => ctx.go('dashboard')
  ui.add.onclick = () => {
    edit({id: crypto.randomUUID(), name: '', side: 'right', target: selected(v)?.target || 'robot',
      localPath: standard('right', 'local'), robotPath: standard('right', 'robot'), instruction: ''})
    ui.name.focus()
  }
  for (const key of ['name', 'instruction', 'localPath', 'robotPath']) {
    ui[key].oninput = () => edit({[key]: ui[key].value})
  }
  for (const button of ui.editor.querySelectorAll('[data-side]')) {
    button.onclick = () => {
      const task = draft || selected(v)
      const side = button.dataset.side
      const patch = {side}
      if (task.name === sideName(task.side) + '抓放') patch.name = sideName(side) + '抓放'
      for (const key of ['robot', 'local']) {
        if (task[key + 'Path'] === standard(task.side, key)) patch[key + 'Path'] = standard(side, key)
      }
      edit(patch)
    }
  }
  for (const button of ui.editor.querySelectorAll('[data-target]')) {
    button.onclick = () => edit({target: button.dataset.target})
  }
  for (const key of ['robot', 'local']) {
    ui[key + 'Reset'].onclick = () => edit({[key + 'Path']: standard((draft || selected(v)).side, key)})
  }
  ui.choose.onclick = async () => {
    const id = (draft || selected(v)).id
    try {
      const path = await ctx.call('vla.choosePath')
      if (!disposed && path && (draft || selected(v))?.id === id) edit({localPath: path})
    } catch (error) {
      if (!disposed) ctx.toast(errorText(error), 'error')
    }
  }
  ui.cancel.onclick = () => { draft = null; render() }
  ui.save.onclick = () => {
    if (!draft || ui.save.disabled) return
    commit('vla.save', {...draft, name: draft.name.trim(), instruction: draft.instruction.trim()})
  }
  ui.remove.onclick = async () => {
    const task = selected(v)
    if (!task || draft) return
    if (await ctx.confirm('删除「' + task.name + '」？', '仅删除本机任务配置，保留 Windows 和 PC2 上的模型文件。', '删除') &&
        !disposed && !draft && task.id === v.selectedID) commit('vla.delete', task.id)
  }
  let catalogKey
  const unsubscribe = ctx.subscribe(state => {
    const next = state.vla || {}
    const key = JSON.stringify([next.tasks, next.selectedID, active(next)])
    if (catalogKey === key) return
    catalogKey = key
    v = next
    if (active(v)) draft = null
    render()
  })
  return () => { disposed = true; clearTimeout(timer); unsubscribe() }
}

function memoryMeter(label, bar, value) {
  const total = value?.totalMiB
  const used = total - value?.availableMiB
  const valid = total > 0 && Number.isFinite(used) && used >= 0 && used <= total
  display(label, valid ? (used / 1024).toFixed(1) + ' / ' + (total / 1024).toFixed(1) + ' GiB' : '—')
  bar.value = valid ? used / total : 0
  bar.classList.toggle('vla-high', bar.value >= 0.85)
}

function axisName(m, id) {
  const names = {29: '左拇指弯曲', 30: '左拇指辅助旋转', 35: '右拇指弯曲', 36: '右拇指辅助旋转'}
  return (names[id] || m.joints?.[id]?.label || '关节') + '（#' + id + '）'
}

function trackingIssue(m) {
  if (!m) return ''
  const faults = m.finger_faults || []
  if (faults.length) {
    let message = faults.map(id => axisName(m, id)).join('、') + '跟踪异常，已隔离。'
    if (faults.length === 1 && Number.isFinite(m.finger_fault_value) && Number.isFinite(m.finger_fault_limit)) {
      message += '行程偏差 ' + (m.finger_fault_value * 100).toFixed(2) + '%，限值 ' +
        (m.finger_fault_limit * 100).toFixed(2) + '%。'
    }
    if (m.finger_fault_paused_vla) message += '上肢 VLA 已暂停。'
    if (m.ready && m.waist_hold && !m.locked) message += '双臂和腰部继续持位。'
    return message + '请检查手指和反馈。'
  }
  if (m.reason !== 'manual_tracking_error') return ''
  const {feedback_joint: id, feedback_value: value, feedback_limit: limit} = m
  if (![id, value, limit].every(Number.isFinite)) return '关节跟踪异常，请检查是否受阻及反馈是否正常。'
  const format = n => id < 29 ? (n * 180 / Math.PI).toFixed(1) + '°' : (n * 100).toFixed(1) + '%'
  return axisName(m, id) + '跟踪异常，偏差 ' + format(value) + '，限值 ' + format(limit) + '。'
}

function mobilePoseNote(m, v) {
  if (m.finger_faults?.length) return ''
  const id = m.model_pose_joint
  if (m.model_positioning) {
    const phase = {hands: '正在复位双手', arms: '正在摆回双臂', settling: '正在确认双臂和双手已稳定'}
    const message = phase[m.model_pose_phase] || '正在摆回 12000 起始姿态'
    const joint = m.joints?.[id]
    if (!Number.isFinite(joint?.actual_deg) || !Number.isFinite(joint?.target_deg)) return message
    const format = deg => id < 29 || !joint.max_deg ? deg.toFixed(1) + '°' : (100 * deg / joint.max_deg).toFixed(1) + '%'
    return message + ' · ' + axisName(m, id) + '实测 ' + format(joint.actual_deg) + '，目标 ' + format(joint.target_deg)
  }
  const skipped = m.model_pose_skipped?.filter(i => i >= 29 && i <= 40)
  if (skipped?.length) return skipped.map(i => axisName(m, i)).join('、') + '未到位，暂不跟随模型。其余关节可继续工作。'
  if (m.model_pose_warning) return '摆位时部分关节未到位，可继续使用 VLA。'
  if (m.vla_active || m.vla_enabled || v.compareMobileStartPose === false) return ''
  const ready = m.model_pose_ready ?? m.model_positioned
  if (ready === true) return '已到起始姿态'
  if (ready === false && m.ready && (m.upper_ready || m.waist_hold)) {
    return (id >= 15 && id <= 40 ? axisName(m, id) : '双臂或双手') + '未到起始姿态，可继续使用 VLA。发指令后仍会检查首步偏差。'
  }
  return ''
}

function lowPoseNote(s) {
  if (s.locked || s.fatal) return ''
  if (s.moving || s.reason === 'api_move') return '双臂正在摆位，请保持路径畅通。'
  if (s.model_reset_pending || s.reason === 'hand_reset_timeout') return '手指复位未完成，请检查双手并重新摆位。'
  if (s.reason === 'api_pose_warning' || (s.model_pose_warning && s.move_preset !== 'sides'))
    return '摆位时部分关节未到位，可继续使用 VLA。发指令后仍会检查首步偏差。'
  if (s.reason !== 'api_move_done' || !s.hold_confirmed || !s.ready) return ''
  return s.move_preset === 'sides' ? '双臂已垂放在身体两侧。电机仍在持位，断电前请确认独立支撑。' :
    s.move_preset === 'model' ? '已到达模型起始姿态，双手已复位。' : '双臂已到达摆位目标。'
}

function hardwareName(m) {
  if (!m?.hardware_known) return '等待运动服务反馈'
  if (m.low_level) return m.low_active ? '低层控制 · 无步态平衡' : '低层待机 · 未使能'
  const label = {0: '零力矩', 1: '阻尼', 4: '锁定站立', 501: '常规步态'}
  return '原厂' + (label[m.fsm] || '运动服务') + ' · FSM ' + (m.fsm >= 0 ? m.fsm : '待确认')
}

function claimIssue(state, s, m) {
  if (!m || !s || m.runtime_id !== s.runtime_id || m.epoch !== s.epoch) return '正在同步 PC2 控制状态。'
  if (s.locked || m.locked) return '机载控制已锁定，请检查当前状态。'
  if (m.switching || m.pending_mode) return '正在交接上肢控制权。'
  if (m.mode !== 'off') return state.owns ? '请先在手动控制中切换到「移动 + 上肢」。' :
    '其他会话正在控制机器人，请在手动控制中核对接管状态。'
  if (!m.hardware_known || m.low_level || m.fsm !== 501 || !m.mobile_ready)
    return '请在手动控制中切换到「移动 + 上肢」，等原厂常规步态和里程计就绪。'
  if (!m.vla_supported || !m.direct_modes) return '请更新 PC2 服务以使用上肢 VLA。'
  if (s.mode !== 'vision' || !s.ready || s.runtime_ready !== false || s.vision_following || s.returning ||
      s.api_online || s.activation_pending || s.fatal || s.restart_pending || s.simulation || m.moving || m.low_active)
    return '请等待控制器回到待命状态。'
  if (!m.standby_ready) return '请等待机载预检通过。'
  return ''
}

function releaseNote(m) {
  if (!m.switching || m.locked) return ''
  if (m.release_phase === 'align') return '正在缓慢回到接管前的双臂姿态，请保持路径畅通。'
  if (m.release_phase === 'settle') return '正在等待双臂稳定，随后逐步交还控制权。'
  if (m.release_phase === 'blend') return '正在逐步交还原厂控制 · 已交还 ' +
    Math.floor(100 * (1 - Math.min(1, Math.max(0, m.release_weight ?? 1)))) + '%'
  return '正在交接控制权。'
}

function timing(v) {
  return [['推理', v.inferenceMS], ['整轮', v.roundMS], ['观测延迟', v.observationMS]]
    .filter(([, ms]) => Number.isFinite(ms) && ms >= 0)
    .map(([label, ms]) => label + ' ' + Math.round(ms) + ' ms').join(' · ')
}

function phaseInfo(v, gated, external, m, running, canSend) {
  if (gated && m?.finger_faults?.length) return [m.finger_fault_paused_vla ? '已暂停' : '暂不可用', 'warn']
  if (external) return [m.vla_active ? '外部 VLA 执行中' : '外部会话', 'warn']
  switch (v.phase) {
    case 'checking': return ['复核状态', 'warn']
    case 'loading': return ['模型预热中', 'warn']
    case 'ready': return canSend ? ['等待指令', 'good'] : ['等待持位', 'warn']
    case 'sending': return ['发送前复核', 'warn']
    case 'executing': return [running ? '执行中' : '已发指令', 'good']
    case 'stopping': return ['正在停止', 'warn']
    default: return ['未启动', 'muted']
  }
}

function phaseHint(v, running, mobile, blocker, mode) {
  switch (v.phase) {
    case 'checking': return '正在检查机载状态和控制权。'
    case 'loading': return '正在加载并预热模型，尚未向双臂发送动作。'
    case 'ready': return blocker || '请核对模型指令和现场，确认双臂活动范围安全后再发指令。'
    case 'sending': return '正在复核控制权和关节反馈。'
    case 'executing':
      if (!running) return '指令已发出，等待机载反馈。'
      if (!mobile) return '机载端正在接收模型目标。'
      return mode === 'mobile' ? 'VLA 正在控制上肢。可用 WASD 移动、Q 和 E 转向，或执行定距移动。' : 'VLA 正在控制双臂和双手。'
    case 'stopping': return mobile ? '正在停止上肢 VLA，保留手动接管。' : '等待模型退出。'
    default: return blocker || (mobile ? '启动只加载模型。发指令后，VLA 将控制双臂和双手。' :
      '启动只加载并预热模型，点击「发指令」后才会执行任务。')
  }
}

const confirmationText = {
  model: ['复位双臂并张开双手', '双手将对称伸到身前，掌心相对。请先放妥物品，确认机器人已支撑且双臂路径畅通。', '确认张开双手并摆位'],
  sides: ['断电准备 · 垂臂至两侧', '只移动双臂，手指保持当前姿态，电源仍开启。请放妥物品，确认机器人与双臂已独立支撑且路径畅通。', '确认垂臂'],
  mobile: ['摆回 12000 起始姿态', '摆位会复位双手并移动双臂。请确认双手空载、防倒保护到位且运动路径已清空。', '确认摆位'],
  exit: ['退出上肢接管', '双臂将交还原厂控制，手臂位置可能改变。请放妥物品并保持运动路径畅通。', '确认退出接管']
}

// Leave the top-level stop and hold controls reachable while confirming a pose.
// Never send a confirmation into a different runtime or ownership epoch.
export function mountVla(root, ctx, mobile = false) {
  root.innerHTML = `<div class="stack vla-host"><section class="stack card vla-console">
    <div class="row"><h3>${mobile ? '上肢 VLA' : 'VLA 控制'}</h3><span class="spacer"></span>
      <span data-vla="phase" role="status"></span></div>
    <div class="row vla-picker"><label class="row grow">任务<select class="grow" data-vla="tasks"></select></label>
      <button data-vla="configure">配置任务</button></div>
    <div class="muted small" data-vla="target"></div>
    <div class="vla-memory small muted" data-vla="memory">
      <div><div class="row">PC2<span class="spacer"></span><span data-vla="robotLabel"></span></div>
        <progress aria-label="PC2 内存占用" max="1" data-vla="robotBar"></progress></div>
      <div><div class="row">Windows<span class="spacer"></span><span data-vla="localLabel"></span></div>
        <progress aria-label="Windows 内存占用" max="1" data-vla="localBar"></progress></div></div>
    <div class="row" data-vla="calibration"><span data-vla="front" class="small muted grow"></span>
      <button class="ghost" data-vla="calibrate">标定设置</button></div>
    <div class="small warn" data-vla="tracking"></div>
    <div class="stack vla-gait" data-vla="gait">
      <div class="row"><span class="grow" data-vla="hardware"></span><button class="ghost" data-vla="manual">手动控制</button></div>
      <div class="row" data-vla="takeover"><span class="grow" data-vla="waist"></span>
        <button data-vla="exit">退出接管</button></div>
      <button class="primary" data-vla="claim">接管上肢 · 保持原厂步态</button>
      <div class="small muted" data-vla="claimHint"></div>
      <div class="small warn" data-vla="manualMessage"></div>
    </div>
    <button data-vla="activate">启用双臂控制器</button>
    <div class="small muted" data-vla="activationHint">低层控制模式下，启用后双臂保持当前位置。</div>
    <div class="row vla-actions" data-vla="poses">
      <button class="grow" data-vla="model" title="双手对称伸到身前，掌心相对，手指张开。">摆回模型起始姿态</button>
      <button class="grow" data-vla="sides" title="断电准备。只移动双臂，手指保持原姿态，电源仍开启。">垂臂至两侧</button></div>
    <div class="vla-prompt" data-vla="instruction"><div class="small muted" data-vla="promptLabel"></div>
      <div data-vla="prompt"></div></div>
    <div class="row" data-vla="mobilePreset"><button data-vla="mobile">摆回 12000 起始姿态</button></div>
    <button data-vla="hold">停止摆位并持位</button><div class="small warn" data-vla="poseNote"></div>
    <div class="vla-confirm stack" data-vla="confirmation" hidden>
      <strong class="warn" data-vla="confirmTitle"></strong><div data-vla="confirmDetail"></div>
      <div class="row"><button data-vla="cancel">取消</button><span class="spacer"></span>
        <button data-vla="confirm"></button></div></div>
    <div class="row vla-actions" data-vla="commands">
      <button class="grow primary" data-vla="start" title="仅加载并预热模型">启动</button>
      <button class="grow danger" data-vla="stop" hidden>停止 VLA</button>
      <button class="grow primary" data-vla="send">发指令</button></div>
    <div data-vla="hint" class="small muted"></div>
    <div data-vla="time" class="vla-timing" title="整轮包含取图、校正、推理和回传。观测延迟从机载采样开始计算。"></div>
    <div data-vla="warning" class="warn small"></div><div data-vla="issue" class="bad small" role="alert"></div>
    <details data-vla="logs" class="vla-logs"><summary class="small muted" data-vla="summary">VLA 输出</summary>
      <pre class="mono small" tabindex="0" data-vla="lines"></pre>
      <div class="row"><span class="small muted grow">最新记录在上</span><button data-vla="open">打开日志目录</button>
        <button data-vla="clear">清理日志…</button></div></details>
    </section><div data-vla="movement"></div></div>`
  const ui = refs(root)
  let disposed = false, lastTasks, confirmation, lastLog, logRequest = false
  let sending = '', actionIssue = '', lastSession
  const pending = () => sending !== ''
  const dragging = () => root.dataset.dragging === 'true'
  if (mobile) ui.movement.hidden = true
  const cleanupJog = mobile ? null : ctx.mountJog(ui.movement)

  async function updateLogs() {
    if (disposed || !ui.logs.open || logRequest) return
    logRequest = true
    const marker = ctx.state.vla?.lastLog
    try {
      const lines = await ctx.call('vla.logs')
      if (!disposed) display(ui.lines, lines.join('\n') || '暂无输出')
      lastLog = marker
    } catch (error) {
      if (!disposed) display(ui.lines, errorText(error))
      lastLog = marker
    } finally {
      logRequest = false
    }
  }

  function session(state) {
    const s = state.status
    return JSON.stringify([s?.runtime_id, s?.epoch, s?.mode, state.manual?.epoch, state.owns, state.vla?.selectedID])
  }

  function render(state) {
    if (disposed) return
    const v = state.vla || {}
    const tasks = v.tasks || []
    const task = selected(v)
    const s = state.connected && state.status
    const m = state.connected && state.manual
    const busy = active(v)
    const manual = ['upper','mobile','full'].includes(m?.mode) && state.owns && s?.mode === 'manual'
    const upperReady = manual && m.ready && !s.vision_following && !m.vision_following && !m.head_follow &&
      (m.mode !== 'mobile' || (m.waist_hold && m.mobile_ready)) &&
      ((m.mode === 'mobile' && m.upper_supported == null && m.upper_ready == null) ||
        (m.upper_supported === true && m.upper_ready === true))
    const external = Boolean(m && !state.owns && (m.pending_mode || (m.mode !== 'off' && !m.switching)))
    const gait = mobile || (busy ? v.mobile : Boolean(s && !s.simulation && (
      s.mode === 'manual' || m?.pending_mode || (m && m.mode !== 'off') ||
      (s.runtime_ready === false && !s.locked && !s.activation_pending &&
        (m?.hardware_known ? !m.low_level : !s.can_activate_arms)))))
    const stable = s && !s.locked && !s.fatal && !s.restart_pending && !s.simulation &&
      !state.awaitingStop && !state.resuming && !state.releasingVla && !state.busy && !m?.switching
    const idle = stable && !pending() && !busy && !state.activating && !state.posing
    const lowMoving = !gait && s && (state.posing || s.moving || s.reason === 'api_move')
    const positioning = gait ? m?.model_positioning : lowMoving
    const supportsPose = v.uses12000Pose === true
    const canPose = idle && !gait && !positioning && s.ready && s.runtime_ready && s.active && s.hold_confirmed &&
      s.api_available && !s.api_online && !s.vision_following && !s.returning && !s.activation_pending &&
      ['vision','api'].includes(s.mode)
    const canMobilePose = idle && manual && supportsPose && !dragging() && !m.moving && !m.jogging &&
      !state.jogging && m.model_positioning === false && m.vla_enabled === false && !m.vla_active &&
      upperReady && m.hardware_known && m.vla_supported && m.finger_stop_supported &&
      !m.finger_faults?.length && m.epoch === s.epoch && m.runtime_id === s.runtime_id
    const canExit = idle && manual && !s.vision_following && !positioning && !m.locked && !m.moving && !m.jogging && !state.jogging
    const allowed = {model: canPose, sides: canPose, mobile: canMobilePose, exit: canExit}
    const key = session(state)
    if (lastSession !== key) { actionIssue = ''; lastSession = key }
    if (confirmation && (confirmation.key !== key || !allowed[confirmation.action])) confirmation = null
    if (confirmation) {
      if (root.dataset.confirming !== 'true') root.dataset.confirming = 'true'
      const [title, detail, button] = confirmationText[confirmation.action]
      display(ui.confirmTitle, title)
      display(ui.confirmDetail, confirmation.action === 'exit' && m?.low_level ?
        '退出后低层仍会持位，不提供步态平衡。请确认已独立悬挂且四肢有支撑。' : detail)
      display(ui.confirm, button)
    } else delete root.dataset.confirming
    ui.confirmation.hidden = !confirmation

    const catalog = JSON.stringify([tasks, v.selectedID])
    if (catalog !== lastTasks) {
      lastTasks = catalog
      const options = tasks.map(t => new Option(t.name, t.id))
      if (!task) options.unshift(new Option(tasks.length ? '请选择任务' : '暂无任务', ''))
      ui.tasks.replaceChildren(...options)
    }
    if (ui.tasks.value !== (task?.id || '')) ui.tasks.value = task?.id || ''
    ui.tasks.disabled = !!(pending() || busy || confirmation || positioning || external || !tasks.length)
    ui.configure.disabled = !!(busy || confirmation || positioning || pending() || manual)
    ui.configure.title = manual ? '退出上肢接管后可编辑任务' : '查看任务和两端模型目录'
    const local = task?.target === 'local'
    display(ui.target, task ? (local ? 'Windows · PyTorch CUDA / CPU' : 'PC2 · LibTorch CUDA') + ' · ' + sideName(task.side) : '')
    ui.target.title = task ? taskPath(task) : ''
    ui.memory.hidden = mobile || !state.connected
    if (!ui.memory.hidden) {
      for (const target of ['robot', 'local']) memoryMeter(ui[target + 'Label'], ui[target + 'Bar'], state.memory?.[target])
    }
    ui.calibration.hidden = !local || !state.connected
    if (!ui.calibration.hidden) {
      const front = state.cameras?.settings?.front
      const name = front?.isDefault ? '默认标定' : '自定义标定'
      display(ui.front, front?.error || (front?.report?.id ? '前向校正 · ' + name + ' · ' + front.report.id : '等待前向相机标定'))
      ui.calibrate.disabled = !!(busy || confirmation || positioning)
    }
    display(ui.tracking, trackingIssue(m))
    ui.gait.hidden = mobile || !gait
    if (!ui.gait.hidden) {
      display(ui.hardware, hardwareName(m))
      ui.hardware.className = 'grow ' + (m?.mobile_ready ? 'good' : 'muted')
      ui.manual.disabled = !!(confirmation || positioning)
      ui.takeover.hidden = !manual
      if (manual) {
        const label = {upper:'仅上肢', mobile:'移动 + 上肢 · 腰部持位', full:'全身控制 · 无步态平衡'}
        display(ui.waist, m.vision_following ? '头显控制上肢' : upperReady ? label[m.mode] : '等待上肢控制就绪')
        ui.waist.className = 'grow ' + (upperReady && !m.low_level ? 'good' : 'warn')
        ui.exit.hidden = !!positioning
        ui.exit.disabled = !canExit || !!confirmation
      }
      const issue = claimIssue(state, s, m)
      ui.claim.hidden = manual || busy || external || m?.mode !== 'off' || m?.fsm !== 501
      ui.claim.disabled = !idle || !!issue || !!confirmation
      display(ui.claimHint, manual || busy ? '' : issue || '按当前位置接管双臂，腰部三轴持位。下肢继续自主平衡，移动和 VLA 需另行操作。')
      display(ui.manualMessage, (m && releaseNote(m)) || state.manualMessage)
    }
    ui.activationHint.hidden = !!(gait || !s || s.runtime_ready !== false || s.locked)
    display(ui.activate, state.activating || s?.activation_pending ? '正在启用双臂…' : '启用双臂控制器')
    ui.activate.hidden = ui.activationHint.hidden
    ui.activate.disabled = !(idle && s.can_activate_arms && s.ready && !s.vision_following && !s.returning &&
      !s.activation_pending && !lowMoving && (!m || (m.low_level && m.hardware_known && m.runtime_id === s.runtime_id && m.epoch === s.epoch)))
    ui.poses.hidden = gait || !s?.runtime_ready || s.locked || !!lowMoving
    ui.model.disabled = ui.sides.disabled = !canPose || !!confirmation
    ui.instruction.hidden = !task
    const prompt = v.prompt || task?.instruction?.trim()
    display(ui.promptLabel, task?.instruction?.trim() ? '模型指令' : prompt ? '模型默认指令' : '使用模型默认指令')
    display(ui.prompt, prompt)
    ui.mobilePreset.hidden = !manual || !supportsPose || busy || !!confirmation || !!positioning
    ui.mobile.disabled = !canMobilePose
    ui.hold.hidden = !manual || !m.model_positioning
    ui.hold.disabled = sending === 'manual.hold'
    const note = manual && (supportsPose || positioning) ? mobilePoseNote(m, v) : !gait && s ? lowPoseNote(s) : ''
    display(ui.poseNote, note)
    ui.poseNote.className = 'small ' + (note === '已到起始姿态' || note.startsWith('已到达') ? 'good' : 'warn')

    const running = gait ? m?.vla_active : s?.api_online
    const blocker = !task ? '请先选择或添加任务。' : !s ? '连接机器人并确认持位后才能启动。' :
      external ? '外部会话正在控制机器人，当前面板只读。' :
      gait && !manual ? '请先接管支持上肢控制的模式。' :
      gait && m?.finger_faults?.length ? '故障期间无法启动 VLA 或摆位。旧指令不会自动恢复。' :
      dragging() ? '请先松开关节滑块。' :
      v.launchIssue || ''
    const allowedForTask = stable && !pending() && !blocker && !positioning && !confirmation && !dragging()
    const canSend = allowedForTask && v.phase === 'ready' && v.canSend === true
    const [phase, color] = phaseInfo(v, gait, external, m, running, canSend)
    display(ui.phase, phase)
    ui.phase.className = 'vla-phase ' + color
    ui.commands.hidden = gait && !mobile && !manual && !busy
    ui.start.hidden = busy
    ui.start.disabled = !allowedForTask || busy
    display(ui.stop, v.phase === 'stopping' ? '正在停止…' : '停止 VLA')
    ui.stop.title = gait ? '停止上肢 VLA，保留手动接管' : '停止当前 VLA'
    ui.stop.hidden = !busy
    ui.stop.disabled = sending === 'vla.stop' || v.phase === 'stopping'
    ui.send.disabled = !canSend
    ui.send.title = task ? '执行「' + task.name + '」' : '请先选择任务'
    display(ui.hint, ui.commands.hidden || confirmation ? '' : phaseHint(v, running, gait, blocker, m?.mode))
    display(ui.time, timing(v))
    display(ui.warning, v.warning)
    display(ui.issue, actionIssue || v.issue)
    display(ui.summary, 'VLA 输出' + (v.logCount ? ' · ' + v.logCount : ''))
    if (ui.logs.open && lastLog !== v.lastLog) updateLogs()
  }

  async function invoke(action, ...args) {
    if (disposed || (pending() && !['manual.hold', 'vla.stop'].includes(action))) return
    sending = action
    actionIssue = ''
    render(ctx.state)
    try {
      await ctx.call(action, ...args)
    } catch (error) {
      if (disposed || sending !== action) return
      actionIssue = errorText(error)
      ctx.toast(actionIssue, 'error')
    } finally {
      if (sending === action) sending = ''
      if (!disposed) render(ctx.state)
    }
  }

  function cancel() {
    if (!confirmation) return
    confirmation = null
    render(ctx.state)
  }
  for (const action of Object.keys(confirmationText)) {
    ui[action].onclick = () => {
      confirmation = {action, key: session(ctx.state)}
      render(ctx.state)
    }
  }
  ui.confirm.onclick = () => {
    // Use the latest state even if a re-render is still queued.
    render(ctx.state)
    if (!confirmation) return
    const action = confirmation.action
    confirmation = null
    const epoch = ctx.state.manual?.epoch
    if (action === 'mobile') invoke('manual.pose', epoch)
    else if (action === 'exit') invoke('manual.mode', 'off', epoch, 'ordinary')
    else invoke('control.pose', action)
  }
  ui.cancel.onclick = cancel
  ui.hold.onclick = () => { if (ctx.state.manual?.model_positioning) invoke('manual.hold', ctx.state.manual.epoch) }
  ui.claim.onclick = () => invoke('manual.claim', ctx.state.manual?.epoch)
  ui.activate.onclick = () => invoke('control.activate')
  ui.start.onclick = () => invoke('vla.start')
  ui.stop.onclick = () => invoke('vla.stop')
  ui.send.onclick = () => invoke('vla.send')
  ui.manual.onclick = () => ctx.go('manual')
  ui.configure.onclick = () => ctx.go('tasks')
  ui.calibrate.onclick = () => ctx.go('calibration')
  ui.tasks.onchange = () => { if (ui.tasks.value) invoke('vla.select', ui.tasks.value) }
  ui.logs.ontoggle = () => { if (ui.logs.open) updateLogs() }
  ui.open.onclick = async () => {
    try { await ctx.call('vla.openLogs') }
    catch (error) { ctx.toast(errorText(error), 'error') }
  }
  ui.clear.onclick = async () => {
    if (!await ctx.confirm('清理全部 VLA 日志？', '这将删除本机的 VLA 输出和历史日志文件。已录制的数据与模型文件会保留。', '清理日志') || disposed) return
    try {
      await ctx.call('vla.clearLogs', null)
      if (!disposed) {
        updateLogs()
        ctx.toast('已清理 VLA 日志。', 'success')
      }
    } catch (error) {
      if (!disposed) ctx.toast(errorText(error), 'error')
    }
  }

  const unsubscribe = ctx.subscribe(render)
  const observer = new MutationObserver(() => render(ctx.state))
  if (mobile) observer.observe(root, {attributes: true, attributeFilter: ['data-dragging']})
  window.addEventListener('blur', cancel)
  return () => {
    disposed = true
    delete root.dataset.confirming
    window.removeEventListener('blur', cancel)
    observer.disconnect()
    unsubscribe()
    cleanupJog?.()
  }
}
