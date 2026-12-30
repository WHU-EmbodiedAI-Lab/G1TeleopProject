// Input belongs to this window. Lease renewal and device safety checks live in main.
const modes = {upper:'仅上肢', mobile:'移动 + 上肢', full:'全身控制', sport:'全身运动控制', off:'退出接管'}
const limbs = {left_arm:'左臂', right_arm:'右臂', left_hand:'左手', right_hand:'右手',
  waist:'腰部', left_leg:'左腿', right_leg:'右腿'}
const directions = {Q:'↶ 左转', W:'↑ 前进', E:'↷ 右转', A:'← 左移', S:'↓ 后退', D:'→ 右移'}
const names = {
  retake_unsupported:'当前控制模式或 PC2 版本不支持重新接管。',
  retake_busy:'请先停止移动及其他任务，等待控制权交接完成。',
  retake_emergency:'请先解除急停，再选择控制模式。',
  retake_fault:'机载故障尚未恢复，请核查机器人。',
  retake_mode_required:'请在手动控制中选择「仅上肢」或「移动 + 上肢」。',
  retake_unstable:'请等待机器人站稳、关节静止且反馈恢复稳定。',
  handoff_wait_lease:'正在确认手动会话', arm_release:'正在交还双臂控制权',
  restoring_service:'正在恢复原厂运动服务', enter_damping:'正在进入阻尼模式，请保持支撑。',
  stand_up:'机器人正在站立，请继续防倒保护。', settle_stand:'正在确认站姿，尚未启用平衡。',
  stand_level_wait:'已锁定站立，正在核对机身和双脚姿态。请继续扶稳。',
  enter_regular:'正在启用原厂常规步态', confirm_regular:'正在核对常规步态和里程计',
  release_service:'正在退出原厂运动服务', confirm_low:'正在确认低层控制权',
  service_restored:'原厂服务已恢复', service_released:'原厂控制权已释放',
  balance_not_stable:'已进入常规步态，平衡尚未确认稳定。请保持防倒保护。',
  unsafe_posture:'机身倾斜过大，请核对姿态及支撑。',
  stand_not_level:'锁定站姿未通过检查，请核对双脚着地和机身姿态。',
  unsupported_fsm:'当前运动模式不支持直接交接，请核查原厂状态。',
  ground_required:'请确认双脚平稳着地，已做好防倒保护。',
  transition_cancelled:'切换已取消，请保持支撑。', transition_timeout:'切换超时，请核对当前模式及支撑。',
  transition_rejected:'原厂服务拒绝切换，请核查姿态。', transition_failed:'切换失败，请核查机载反馈。',
  transition_feedback_lost:'切换期间反馈中断，请保持支撑。', transition_lease_lost:'控制超时，切换已中止。',
  transition_arm_release_failed:'未确认双臂已交还，请现场核查。',
  mode_unknown:'未确认运动服务状态', fsm_changed:'原厂步态发生变化', gait_lost:'常规步态就绪信号丢失',
  fsm_not_ready:'尚未启用原厂常规步态', gait_not_ready:'常规步态尚未就绪，请核对原厂状态及里程计。',
  odometry_unavailable:'等待有效里程计反馈', odometry_invalid:'里程计异常，请核对机载反馈。',
  waist_deviation:'腰部持位偏差增大', waist_tracking_error:'腰部偏离持位目标，请保持防倒保护。',
  waist_feedback_invalid:'腰部关节反馈异常，请保持防倒保护。',
  not_stationary:'请等待站稳、关节静止后再操作。', moving:'正在移动', jogging:'点动中，松开即停。',
  jog_expired:'点动输入已过期，请松开后重新操作。', move_done:'移动已完成', move_stopped:'移动已停止',
  move_stalled:'移动停滞，已停止行走。', move_timeout:'移动超时，已停止行走。',
  move_deviation:'偏离移动目标，已停止行走。', stop_unconfirmed:'未确认运动服务已停止，请立即核查真机。',
  velocity_failed:'速度指令未确认，请立即核查真机。', manual_expired:'手动控制超时，目标已取消。',
  feedback_unavailable:'等待最新关节和控制权反馈', invalid_feedback:'双臂关节反馈异常，请现场核查。',
  manual_feedback_expired:'手动控制反馈超时，请现场核查。', hand_feedback_expired:'双手反馈不完整。',
  manual_tracking_error:'关节跟踪异常，已停止调角。', manual_writer_failed:'未确认关节输出，请立即核查。',
  arm_speed:'角速度超限', arm_jump:'相邻两帧角度变化过大', arm_range:'角度超出范围',
  feedback_time:'反馈超时或时间戳异常', low_authority_lost:'低层控制权已变化，请现场核查。',
  mac_stop:'软件急停生效', vision_stop_emergency:'头显急停生效', pose_interrupted:'摆位中断，请核对站姿和双手反馈。'
}
const explain = key => Object.hasOwn(names, key) ? names[key] : (key ? '机载反馈 · ' + key : '等待机载反馈')
const finite = Number.isFinite
const fmt = (n, decimals = 1, unit = '°') => finite(n) ? n.toFixed(decimals) + unit : '—'
const clamp = (v, lo, hi) => Math.max(lo, Math.min(v, hi))
const angle = (v, j) => clamp(v, j.min_deg, j.max_deg)
const hardware = m => !m.hardware_known ? '等待运动服务反馈' :
  m.low_level ? (m.low_active ? '低层控制 · 无步态平衡' : '低层待机 · 未使能') :
  '原厂' + ({0:'零力矩',1:'阻尼',4:'锁定站立',501:'常规步态'}[m.fsm] || '运动服务') + ' · FSM ' + (m.fsm >= 0 ? m.fsm : '待确认')
const manual = s => s.connected ? s.manual : null
const session = s => {
  const m = manual(s)
  return m && [s.host,m.runtime_id,m.epoch,m.mode,m.pending_mode,m.switching,m.locked,s.owns].join('|')
}
const external = s => !!(manual(s) && !s.owns && (s.manual.pending_mode || (s.manual.mode !== 'off' && !s.manual.switching)))
const reserved = s => !!((s.vla?.phase && s.vla.phase !== 'idle') || s.releasingVla || s.manual?.vla_active || s.manual?.vla_enabled)
const stopped = s => !!(s.awaitingStop || s.resuming || s.status?.locked || s.manual?.locked)
const posing = () => !!document.querySelector('[data-confirming="true"]')
const typing = () => document.activeElement?.isContentEditable || !!document.activeElement?.matches('input:not([type=checkbox]):not([type=range]), textarea, select, [role=textbox]')
const active = () => document.hasFocus() && !document.hidden && !document.querySelector('dialog[open], [aria-modal=true]')
const fresh = event => event.isTrusted && performance.now() - event.timeStamp < 200
const plain = event => !event.ctrlKey && !event.shiftKey && !event.altKey && !event.metaKey
const confirmation = (m, mode) => mode === 'mobile' && !m.mobile_ready ? 'grounded' :
  (mode === 'full' || (mode === 'upper' && !m.low_level && m.fsm !== 501)) ? 'suspended' : 'ordinary'
const text = (node, value) => { if (node.textContent !== value) node.textContent = value }
const show = (node, value, cls = 'muted') => {
  text(node, value || '')
  node.hidden = !value
  if (node.className !== cls) node.className = cls
}
const reported = (ctx,error) => ctx.toast(error?.message || String(error), 'error')
async function invoke(ctx, action, ...args) {
  try { await ctx.call(action, ...args); return true }
  catch (error) { reported(ctx, error); return false }
}
function jointName(m, id) {
  const name = {29:'左拇指弯曲',30:'左拇指辅助旋转',35:'右拇指弯曲',36:'右拇指辅助旋转'}[id] || m.joints[id]?.label || '关节'
  return name + '（#' + id + '）'
}
export function fingerWarning(m) {
  if (!m?.finger_faults?.length || m.mode === 'off' || m.switching || m.locked) return ''
  let msg = m.finger_faults.map(id => jointName(m,id)).join('、') + '跟踪异常，已隔离。'
  if (m.finger_faults.length === 1 && finite(m.finger_fault_value) && finite(m.finger_fault_limit)) {
    msg += '行程偏差 ' + fmt(m.finger_fault_value*100,2,'%') + '，限值 ' + fmt(m.finger_fault_limit*100,2,'%') + '。'
  }
  if (m.finger_fault_paused_vla) msg += '上肢 VLA 已暂停。'
  if (m.ready) msg += m.waist_hold ? '双臂与腰部继续持位。' : '仍在手动接管中。'
  return msg + '请检查手指及反馈。'
}
function detail(m) {
  const gait = m.gait_reason, reason = m.reason
  if (m.locked || reason === 'manual_tracking_error') {
    const id = m.feedback_joint, prefix = m.locked ? '控制已锁定 · ' : ''
    const last = m.gait_issue && ['invalid_feedback','waist_tracking_error','waist_feedback_invalid'].includes(reason) ?
      '此前' + explain(m.gait_issue) + '。' : ''
    let msg = explain(reason)
    if (reason === 'invalid_feedback' && m.feedback_issue) {
      msg = (id != null ? jointName(m,id) : '双臂') + explain(m.feedback_issue)
    } else if (['manual_tracking_error','waist_tracking_error'].includes(reason) &&
               id != null && finite(m.feedback_value) && finite(m.feedback_limit)) {
      const amount = x => id < 29 ? fmt(x*180/Math.PI,2) : fmt(x*100,2,'%')
      msg = jointName(m,id) + '偏差 ' + amount(m.feedback_value) + '，限值 ' + amount(m.feedback_limit) + '。请核查反馈。'
    }
    return prefix + last + msg
  }
  if (m.switching) {
    if (m.release_phase === 'align') return '双臂正在缓慢回到接管前姿态，请保持回程路径畅通。'
    if (m.release_phase === 'settle') return '等待双臂稳定，随后逐步交还控制权。'
    if (m.release_phase === 'blend') return '正在交还原厂控制 · 已交还 ' + Math.floor(100 * (1-clamp(m.release_weight ?? 1,0,1))) + '%'
    return m.pending_mode ? explain(gait) : '正在交还控制权'
  }
  if (m.model_positioning) {
    const name = {hands:'正在复位双手',arms:'正在摆回双臂',settling:'正在等待双臂和双手稳定'}[m.model_pose_phase] || '模型摆位中'
    const j = m.joints[m.model_pose_joint]
    if (!j) return name + '，移动已暂停。'
    const amount = x => j.id < 29 ? fmt(x) : finite(x) ? fmt(x/j.max_deg*100,1,'%') : '—'
    return name + ' · ' + jointName(m, j.id) + ' 实测 ' + amount(j.actual_deg) + '，目标 ' + amount(j.target_deg)
  }
  if (m.mode === 'mobile' && !m.ready && m.gait_issue) return explain(m.gait_issue) + '，已请求停步。请松开按键。'
  if (reason === 'stand_not_level' && m.mode === 'off' && m.standby_ready) return '上次切换因站姿中止，可以重新申请。'
  if (reason?.startsWith('transition_') || ['pose_interrupted','unsafe_posture','stand_not_level','balance_not_stable',
    'odometry_unavailable','not_stationary','unsupported_fsm','ground_required','gait_lost','waist_tracking_error',
    'waist_feedback_invalid','manual_expired','hand_feedback_expired','low_authority_lost'].includes(reason)) return explain(reason)
  if (m.mode === 'mobile' && ['gait_lost','odometry_invalid'].includes(gait)) return m.ready && m.mobile_ready ?
    '上次移动中止，关节控制仍就绪。请松开按键，待站稳后再操作。' : '移动中止，等待常规步态和里程计。'
  if (gait && !['ready','low_level','service_released'].includes(gait)) return explain(gait)
  if (m.mode === 'off') return m.authority === 'api' ? '当前控制源为 VLA / API' : '手动控制待命'
  if (m.mode === 'sport') return '原厂步态控制全身，关节只读。'
  return m.ready ? '关节控制已就绪' : '正在确认控制权'
}
function preflight(m) {
  const tilt = finite(m.roll_deg) && finite(m.pitch_deg) ? '横滚 ' + fmt(m.roll_deg) + ' · 俯仰 ' + fmt(m.pitch_deg) : '等待机身姿态'
  const info = m.preflight && m.preflight !== 'ready' ? explain(m.preflight) :
    !m.standby_ready ? '等待机载预检。' : (m.locked_stance ? '屈膝站姿' : '传感器') + '预检通过，请核对双脚着地。'
  return tilt + '　' + info
}

// The toolbar shares the same checks and selected recovery mode as this panel.
const panels = new WeakMap()
const dialogs = new WeakSet()
const retakeMode = ctx => manual(ctx.state)?.retake_mode || panels.get(ctx)?.requested
function retakeBlocker(ctx) {
  const s = ctx.state, m = manual(s), mode = retakeMode(ctx)
  if (!m) return '请先连接 PC2 并等待最新控制状态。'
  if (s.awaitingStop || s.resuming || ['mac_stop','vision_stop_emergency'].includes(m.reason) ||
      m.retake_reason === 'retake_emergency') return explain('retake_emergency')
  if (s.busy || s.jogging || m.moving || m.switching || m.model_positioning || posing() || panels.get(ctx)?.drag) return explain('retake_busy')
  if (reserved(s)) return '请先停止 VLA，再重新接管。'
  if (!m.retake_available) return explain(m.retake_reason || 'retake_unsupported')
  if (mode === 'full') {
    return m.retake_mode === 'full' && m.mode === 'full' && external(s) && m.hardware_known &&
      m.low_level && m.low_active && !m.locked ? '' : explain('retake_unsupported')
  }
  if (mode === 'sport') return '请在原控制端操作全身运动模式。'
  if (!['upper','mobile'].includes(mode)) return explain('retake_mode_required')
  return m.hardware_known && confirmation(m,mode) === 'ordinary' ? '' : explain('retake_unstable')
}
function canExit(s) {
  const m = manual(s)
  return !!(m && m.mode !== 'off' && !m.switching && !m.model_positioning && !stopped(s) &&
    !s.busy && !reserved(s) && !posing() &&
    m.runtime_id === s.status?.runtime_id && m.epoch === s.status?.epoch)
}
async function confirmSession(ctx, title, message, button) {
  if (dialogs.has(ctx)) return false
  const token = session(ctx.state), page = ctx.state.page
  dialogs.add(ctx)
  try {
    if (!await ctx.confirm(title,message,button)) return false
    if (!token || token !== session(ctx.state) || page !== ctx.state.page) {
      ctx.toast('控制会话已变化，请核对最新状态后再操作。','error')
      return false
    }
    return true
  } finally { dialogs.delete(ctx) }
}
export async function exitControl(ctx) {
  if (!canExit(ctx.state) || panels.get(ctx)?.drag) {
    ctx.toast('请先停止 VLA 或摆位，等待控制状态同步。')
    return false
  }
  const m = ctx.state.manual
  const original = session(ctx.state)
  jogInputs.get(ctx)?.cancel()
  if (ctx.state.jogging && !await invoke(ctx,'manual.stopJog')) return false
  if (session(ctx.state) !== original) return false
  const message = external(ctx.state) ? '退出将终止外部控制，手臂可能下落。请确认已有支撑并已清场。' :
    m.smooth_exit_supported && !m.low_level ?
      '双臂将缓慢回到接管前的姿态，再逐步交还原厂控制。请确认双手空载、已有支撑且回程路径畅通。' :
      '退出会交还控制权，手臂可能下落。请确认已有支撑并已清场。' + (m.mode === 'full' ? '低层仍会保持腿腰位置，请保持独立悬挂。' : '')
  if (!await confirmSession(ctx,'退出接管',message,'确认退出接管')) return false
  if (!canExit(ctx.state) || ctx.state.jogging || m.epoch !== ctx.state.manual.epoch) return false
  return external(ctx.state) ? invoke(ctx,'manual.stop',m.epoch) : invoke(ctx,'manual.mode','off',m.epoch,'ordinary')
}
export async function retake(ctx) {
  const blocked = retakeBlocker(ctx)
  if (blocked) { ctx.toast(blocked); return false }
  const mode = retakeMode(ctx), epoch = ctx.state.manual.epoch
  const warning = '将按当前实测角度接管「' + modes[mode] + '」，原会话和未执行的目标将失效。' +
    (mode === 'full' ? '全身控制不提供平衡，请保持独立悬挂。' : '')
  if (!await confirmSession(ctx,'重新接管',warning,'确认接管')) return false
  if (retakeBlocker(ctx) || mode !== retakeMode(ctx)) return false
  return invoke(ctx,'manual.retake',mode,epoch)
}

function limits(m) {
  return {linear:clamp(m?.max_speed_m_s ?? 0.30,0.06,0.30), turn:clamp(m?.max_turn_deg_s ?? 35,7,35)}
}
function speed(m) {
  const max = limits(m)
  const read = (key, fallback) => {
    try {
      const value = Number(localStorage.getItem(key) ?? fallback)
      return finite(value) ? value : fallback
    } catch { return fallback }
  }
  return {linear:clamp(Math.round(read('g1.manual.speedMS',0.15)*100)/100,0.06,max.linear),
    turn:clamp(Math.round(read('g1.manual.turnDegS',17)),7,max.turn)}
}
function canMove(ctx) {
  const s = ctx.state, m = manual(s), panel = panels.get(ctx)
  return !!(m && s.owns && m.mode === 'mobile' && !m.head_follow && m.ready && m.hardware_known && m.mobile_ready &&
    !stopped(s) && !m.switching && !m.model_positioning && !s.busy && !s.activating && !s.posing &&
    !dialogs.has(ctx) && !posing() && (!s.vlaBusy || s.vla?.mobile) &&
    (!panel ? m.waist_hold && s.status?.mode === 'manual' : panel.requested === 'mobile' && !panel.drag))
}
const jogInputs = new WeakMap()
// Renew one press only. Losing focus, changing page, leaving the button or
// losing the remote jog acknowledgement requires a *new* down event.
function bindJog(ctx, buttons = [], managed = false) {
  jogInputs.get(ctx)?.dispose()
  const events = new AbortController()
  const listen = (target,type,fn) => target.addEventListener(type,fn,{signal:events.signal,capture:true})
  let press, timer, pointer, mouseDown = false
  const held = new Set()
  const allowed = () => {
    const s = ctx.state, m = manual(s)
    return canMove(ctx) && m.jog_supported &&
      (!m.moving || (!!press && s.jogging && m.jogging)) &&
      (!press || (press.session === session(s) && (!press.seen || s.jogging)))
  }
  const paint = () => {
    for (const b of buttons) {
      b.disabled = !allowed()
      b.setAttribute('aria-pressed', String(held.has(b.dataset.dir)))
    }
  }
  function cancel() {
    if (!press) return
    clearInterval(timer)
    held.clear()
    pointer = press = null
    void invoke(ctx,'manual.stopJog')
    paint()
  }
  function renew() {
    if (!press) return
    if (!active() || typing() || !allowed() || performance.now()-press.last >= 190) return cancel()
    const p = press
    p.last = performance.now()
    const axes = [['W','S'],['A','D'],['Q','E']].map(([a,b]) => Number(held.has(a)) - Number(held.has(b)))
    if (!held.size || axes.reduce((n,x) => n+Math.abs(x),0) !== held.size) return cancel()
    ctx.call('manual.jog',...axes,p.speed,p.epoch,p.id,Date.now()).then(accepted => {
      if (press === p && !accepted) cancel()
    }).catch(error => {
      if (press !== p) return
      cancel()
      reported(ctx,error)
    })
  }
  function down(key) {
    if (held.has(key)) return
    if (!allowed() || !active() || typing()) return cancel()
    if (!press) {
      const s = ctx.state
      if (s.jogging || s.manual.moving) return
      press = {id:crypto.randomUUID(),speed:speed(s.manual),session:session(s),
        epoch:s.manual.epoch,last:performance.now(),seen:false}
      timer = setInterval(renew,80)
    }
    held.add(key)
    renew()
    paint()
  }
  function keyboard(e) {
    const key = e.code?.startsWith('Key') ? e.code.slice(3) : ''
    if (e.isComposing || !plain(e) || mouseDown || pointer || typing() || !active() ||
        !Object.hasOwn(directions,key) || !allowed()) return cancel()
    e.preventDefault()
    if (e.type === 'keydown') {
      if (!e.repeat && fresh(e)) down(key)
    } else if (held.delete(key)) {
      renew()
      paint()
    }
  }
  listen(window,'keydown',keyboard)
  listen(window,'keyup',keyboard)
  listen(window,'pointerdown',e => {
    mouseDown = true
    const wasMoving = !!press
    cancel()
    const b = e.target.closest?.('[data-dir]')
    if (wasMoving || !buttons.includes(b) || b.disabled || !e.isPrimary || e.button !== 0 ||
        !fresh(e) || !plain(e) || !active()) return
    b.focus({preventScroll:true})
    if (typing()) return
    b.setPointerCapture(e.pointerId)
    down(b.dataset.dir)
    if (press) pointer = {button:b, id:e.pointerId}
  })
  listen(window,'pointermove',e => {
    if (!press) return
    if (!pointer) {
      if (e.buttons) cancel()
      return
    }
    const r = pointer.button.getBoundingClientRect()
    if (e.pointerId !== pointer.id || e.buttons !== 1 || !plain(e) ||
        e.clientX < r.left || e.clientX >= r.right || e.clientY < r.top || e.clientY >= r.bottom) cancel()
  })
  for (const type of ['pointerup','pointercancel','blur','pagehide','visibilitychange']) {
    listen(type === 'visibilitychange' ? document : window,type, e => {
      if (type === 'blur' && e.target !== window) return
      mouseDown = false
      cancel()
    })
  }
  for (const type of ['wheel','contextmenu','dragstart','focusin']) listen(window,type,cancel)
  listen(window,'lostpointercapture',e => { if (e.pointerId === pointer?.id) cancel() })
  const update = () => {
    if (press && ctx.state.jogging) press.seen = true
    if (press && (!allowed() || !active() || typing())) cancel()
    paint()
  }
  const unsubscribe = managed ? null : ctx.subscribe(update)
  function dispose() {
    unsubscribe?.()
    events.abort()
    cancel()
    if (jogInputs.get(ctx)?.dispose === dispose) jogInputs.delete(ctx)
  }
  jogInputs.set(ctx,{dispose,cancel,update})
  return dispose
}
export function bindJogKeys(ctx) { return bindJog(ctx) }

function movement(root,ctx,compact) {
  root.innerHTML = `<section class="card man-move stack">
    <header class="row" ${compact?'hidden':''}><strong>移动与旋转</strong><span class="spacer"></span>
      <span data-el="odom" class="muted small"></span></header>
    <div data-el="waist" hidden></div>
    <div data-el="speeds" class="man-speeds" hidden>
      <label>移动速度<input type="range" min="0.06" max="0.30" step="0.01" data-el="linear"><output data-el="linearLabel"></output></label>
      <label>转向速度<input type="range" min="7" max="35" step="1" data-el="turn"><output data-el="turnLabel"></output></label>
    </div>
    <span data-el="fixed" hidden></span>
    <div class="${compact?'man-compact':'man-drives'}">
      <div class="man-group">
        <div class="row"><strong>按住移动 · 松开停止</strong><span class="spacer"></span><button data-el="stop">停止移动</button></div>
        <div class="man-pad">${Object.entries(directions).map(([key,name]) =>
          `<button data-dir="${key}" aria-pressed="false" disabled title="按住${name}，松开停止">${name}<kbd>${key}</kbd></button>`).join('')}</div>
        <div class="small muted" data-el="hint"></div>
      </div>
      <div class="man-group" ${compact?'hidden':''}>
        <div class="row"><strong>相对位移与转角</strong><span class="spacer"></span><button data-el="reset">清零</button></div>
        <div class="man-pad">
          <label>前进 (m)<input type="number" value="0" min="-1" max="1" step="0.01" data-el="forward"></label>
          <label>左移 (m)<input type="number" value="0" min="-1" max="1" step="0.01" data-el="left"></label>
          <label>左转 (°)<input type="number" value="0" min="-90" max="90" step="1" data-el="turnBy"></label>
        </div>
        <div class="small muted" data-el="remaining"></div>
        <button class="primary" data-el="move" disabled>执行移动</button>
      </div>
    </div>
  </section>`
  const e = elements(root)
  const fields = [e.forward,e.left,e.turnBy]
  let token
  function reset() {
    for (const field of fields) field.value = '0'
    e.move.disabled = true
  }
  function canPosition() {
    const s = ctx.state
    return !compact && canMove(ctx) && !s.jogging && !s.manual.moving && !s.manual.jogging
  }
  function target() {
    if (!canPosition()) return null
    const [x,y,yaw] = fields.map(input => input.valueAsNumber)
    if (![x,y,yaw].every(finite) || Math.hypot(x,y)>1 || Math.abs(yaw)>90 ||
        !(x || y || yaw) || (y && !ctx.state.manual.jog_supported)) return null
    return [x,yaw,y]
  }
  function update() {
    const s = ctx.state, m = manual(s)
    if (compact) root.hidden = !(m?.mode === 'mobile' && s.owns && s.status?.mode === 'manual')
    if (token !== session(s)) { token = session(s); reset() }
    e.stop.disabled = !s.owns || !(s.jogging || m?.moving)
    text(e.hint, stopped(s) ? '控制已锁定，不能发送移动指令。' : external(s) ? '其他客户端正在控制，本面板只读。' :
      m && !m.jog_supported ? '请更新 PC2 以启用点动及横移。' :
      !canMove(ctx) ? '等待「移动 + 上肢」控制就绪。' :
      typing() ? '正在编辑数值，按回车结束编辑。' : 'WASD 移动，QE 转向。键盘可组合方向。')
    if (compact) return
    text(e.odom, m && [m.x_m,m.y_m,m.yaw_deg].every(finite) ?
      '里程计　X ' + fmt(m.x_m,2,' m') + '　Y ' + fmt(m.y_m,2,' m') + '　朝向 ' + fmt(m.yaw_deg) : '等待里程计反馈')
    const waist = m?.joints.filter(j=>j.group==='waist').map(j => j.label.replace('腰部','') + ' ' + fmt(j.actual_deg)).join('　')
    const confirmed = m?.mode === 'mobile' && m.waist_hold && !stopped(s) && !m.switching
    show(e.waist, !m ? '' : stopped(s) ? '控制已锁定 · 腰部持位未确认' : m.switching ? '控制权交接中 · 腰部只读' :
      m.waist_hold == null ? 'PC2 未报告腰部持位状态' : m.mode !== 'mobile' ? '切入移动 + 上肢后，腰部三轴自动持位' :
      confirmed ? '腰部三轴持位 · 只读　最大偏差 ' + fmt(m.waist_error_deg,2) + '　' + waist :
      (m.ready ? '未确认腰部三轴持位' : '正在接管腰部三轴'), confirmed ? 'small good' : 'small warn')
    e.speeds.hidden = !m?.speed_control
    show(e.fixed, m && !m.speed_control ? '当前 PC2 使用固定速度，更新机载服务后可调节。' : '', 'muted small')
    const max = limits(m), chosen = speed(m)
    for (const key of ['linear','turn']) {
      const input = e[key]
      input.disabled = !!(s.jogging || s.busy || m?.moving || m?.switching || external(s))
      if (Number(input.max) !== max[key]) input.max = String(max[key])
      if (input.valueAsNumber !== chosen[key]) input.value = String(chosen[key])
    }
    text(e.linearLabel,fmt(chosen.linear,2,' m/s'))
    text(e.turnLabel,fmt(chosen.turn,0,'°/s'))
    e.linear.title = '点动与定距移动共用此速度，横移上限约 ' + fmt(chosen.linear*2/3,2,' m/s')
    e.turn.title = '点动与定角转向共用此速度'
    for (const field of fields) field.disabled = !canPosition() || (field === e.left && !m.jog_supported)
    e.reset.disabled = !canPosition()
    e.move.disabled = !target()
    text(e.remaining, m?.moving && !m.jogging ?
      '剩余　前 ' + fmt(m.remaining_m,2,' m') + ' · 左 ' + fmt(m.remaining_lateral_m ?? 0,2,' m') + ' · 转 ' + fmt(m.remaining_deg) :
      '先平移后转向，最多 1 m、90°。负数为后退、右移或右转。')
  }
  e.stop.onclick = () => {
    const s = ctx.state, m = manual(s)
    if (!m || !s.owns) return
    if (s.jogging || m.jogging) void invoke(ctx,'manual.stopJog')
    else if (m.moving) void invoke(ctx,'manual.hold',m.epoch)
  }
  e.reset.onclick = reset
  e.move.onclick = event => {
    const values = target()
    if (!values || !fresh(event) || token !== session(ctx.state)) return
    const m = ctx.state.manual
    reset()
    void invoke(ctx,'manual.move',...values,speed(m),m.epoch)
  }
  for (const field of fields) {
    field.oninput = update
    field.onkeydown = event => { if (event.key === 'Enter') field.blur() }
    field.onfocus = update
  }
  for (const field of [e.linear,e.turn]) {
    field.oninput = () => {
      try { localStorage.setItem(field === e.linear ? 'g1.manual.speedMS' : 'g1.manual.turnDegS', field.value) }
      catch { ctx.toast('无法保存速度设置，请检查本地存储。','error') }
      update()
    }
  }
  const clearTarget = () => { if (!active()) reset() }
  // The full page already subscribes to this state for the mode and drag
  // checks. Only a stand-alone dashboard pad needs a separate subscription.
  const unsubscribe = compact ? ctx.subscribe(update) : null
  const unbind = bindJog(ctx,[...root.querySelectorAll('[data-dir]')],!compact)
  if (!compact) { update(); jogInputs.get(ctx).update() }
  window.addEventListener('blur',reset)
  document.addEventListener('visibilitychange',clearTarget)
  return {
    update() { update(); jogInputs.get(ctx)?.update() },
    dispose() {
      unsubscribe?.()
      unbind()
      window.removeEventListener('blur',reset)
      document.removeEventListener('visibilitychange',clearTarget)
    }
  }
}
export function mountJog(root,ctx) { return movement(root,ctx,true).dispose }
function elements(root) { return Object.fromEntries([...root.querySelectorAll('[data-el]')].map(e => [e.dataset.el,e])) }
function choices(values) {
  return Object.entries(values).map(([value,title])=>`<button data-value="${value}">${title}</button>`).join('')
}
function select(container, value, disabled = false) {
  for (const button of container.querySelectorAll('[data-value]')) {
    const selected = typeof value === 'number' ? Number(button.dataset.value) === value : button.dataset.value === value
    button.disabled = disabled
    button.classList.toggle('active',selected)
    button.setAttribute('aria-pressed',String(selected))
  }
}
function choose(container, fn) {
  container.onclick = event => {
    const button = event.target.closest('[data-value]')
    if (button && !button.disabled) fn(button.dataset.value)
  }
}

// Keep the same slider and row elements while feedback streams in. The target,
// limits and control session are frozen at pointer-down and checked on release.
function jointControls(e,ctx,panel,refresh) {
  let group = 'left_arm', id = 15, step = 1, signature, rows = [], pending
  const selected = () => manual(ctx.state)?.joints[id]
  function editable(j) {
    const s = ctx.state, m = manual(s)
    return !!(j?.writable && m?.ready && s.owns && !stopped(s) && !s.busy && !m.switching &&
      m.mode !== 'off' && panel.requested === m.mode && !m.model_positioning && !posing() &&
      !reserved(s) && !s.jogging && !dialogs.has(ctx) && !m.finger_faults?.includes(j.id) &&
      (m.mode === 'full' || j.id >= 15) && j.min_deg < j.max_deg && finite(j.actual_deg))
  }
  const snapshot = j => ({token:session(ctx.state),id:j.id,target:j.target_deg,min:j.min_deg,max:j.max_deg})
  function matches(saved, j) {
    return saved && editable(j) && saved.token === session(ctx.state) && j.id === saved.id &&
      j.target_deg === saved.target && j.min_deg === saved.min && j.max_deg === saved.max
  }
  function cancel() {
    pending = null
    if (!panel.drag) return
    panel.drag = null
    delete e.vla.dataset.dragging
    e.range.blur()
  }
  function send(j, value) {
    if (!editable(j) || !active()) return
    id = j.id
    void invoke(ctx,'manual.joint',id,value,ctx.state.manual.epoch)
    refresh()
  }
  function start(ePtr) {
    const j = selected()
    if (panel.drag || !editable(j) || !ePtr.isPrimary || ePtr.button !== 0 || !fresh(ePtr) || !active()) {
      ePtr.preventDefault()
      return
    }
    const initial = angle(j.target_deg ?? j.actual_deg,j)
    panel.drag = {...snapshot(j),pointer:ePtr.pointerId,initial,value:initial}
    e.vla.dataset.dragging = 'true'
    e.range.setPointerCapture(ePtr.pointerId)
    refresh()
  }
  e.range.onpointerdown = start
  e.range.onkeydown = event => {
    // Range inputs would otherwise submit on every native auto-repeat.
    if (['ArrowLeft','ArrowRight','ArrowUp','ArrowDown','Home','End','PageUp','PageDown'].includes(event.key)) event.preventDefault()
    if (event.key === 'Escape') { cancel(); refresh() }
  }
  e.range.oninput = () => {
    const d = panel.drag, j = selected()
    if (!matches(d,j)) { cancel(); refresh(); return }
    d.value = angle(Math.round(e.range.valueAsNumber*10)/10,j)
    text(e.target,fmt(d.value))
  }
  e.range.onpointerup = event => {
    const d = panel.drag, j = selected()
    if (!d || d.pointer !== event.pointerId) return
    cancel()
    if (fresh(event) && matches(d,j) && d.value !== d.initial) send(j,d.value)
    else refresh()
  }
  e.range.onlostpointercapture = e.range.onpointercancel = () => { if (panel.drag) { cancel(); refresh() } }
  choose(e.limbs, value => { cancel(); group = value; id = -1; refresh() })
  choose(e.steps, value => { step = Number(value); refresh() })
  function build(joints) {
    e.rows.replaceChildren()
    rows = joints.map(item => {
      const node = document.createElement('div')
      node.className = 'man-axis'
      node.innerHTML = `<button class="man-choose"><span class="muted mono"></span>
        <span></span><span></span><span class="muted"></span></button>
        <button class="man-nudge">−</button><button class="man-nudge">+</button>`
      const [pick,minus,plus] = node.children
      const [index,label,actual,goal] = pick.children
      index.textContent = String(item.id).padStart(2,'0')
      pick.onclick = () => { cancel(); id = item.id; refresh() }
      for (const [button,sign] of [[minus,-1],[plus,1]]) {
        button.onpointerdown = event => {
          const j = manual(ctx.state)?.joints[item.id]
          pending = editable(j) && fresh(event) && event.button === 0 ? {...snapshot(j),button} : null
        }
        button.onclick = event => {
          const j = manual(ctx.state)?.joints[item.id]
          const saved = pending
          pending = null
          if (panel.drag || !fresh(event) || !editable(j) || (event.detail && (saved?.button !== button || !matches(saved,j)))) return
          const from = j.target_deg ?? j.actual_deg
          const to = angle(from + sign*step,j)
          if ((to-from)*sign > 0) send(j,to)
        }
      }
      e.rows.append(node)
      return {node,pick,minus,plus,label,actual,goal}
    })
  }
  return {
    cancel,
    update() {
      const s = ctx.state, m = manual(s)
      const joints = m?.joints.filter(j=>j.group === group) || []
      if (!joints.some(j=>j.id === id)) id = joints[0]?.id ?? -1
      const j = selected()
      if (panel.drag && !matches(panel.drag,j)) cancel()
      const key = joints.map(j=>j.id).join(',')
      if (signature !== key) { signature = key; build(joints) }
      select(e.limbs,group)
      text(e.total,'共 ' + (m?.joints.length ?? 0) + ' 轴')
      e.empty.hidden = !!joints.length
      e.axes.hidden = !joints.length
      e.handInfo.hidden = !group.endsWith('_hand')
      joints.forEach((axis,i) => {
        const row = rows[i], isolated = m.finger_faults?.includes(axis.id)
        row.node.classList.toggle('selected',axis.id === id)
        row.pick.setAttribute('aria-pressed',String(axis.id === id))
        row.pick.title = axis.key
        text(row.label,axis.label)
        text(row.actual,fmt(axis.actual_deg))
        show(row.goal,isolated ? '已隔离' : fmt(axis.target_deg),isolated ? 'warn' : 'muted')
        const from = axis.target_deg ?? axis.actual_deg
        for (const [button,dir] of [[row.minus,-1],[row.plus,1]]) {
          const desc = axis.label + (dir > 0 ? '增加' : '减少') + step + '°'
          button.disabled = !!panel.drag || !editable(axis) || (angle(from + dir*step,axis)-from)*dir <= 0
          button.title = desc
          button.setAttribute('aria-label',desc)
        }
      })
      e.angle.hidden = !j
      if (!j) return
      const isolated = !!m.finger_faults?.includes(id)
      const waist = group === 'waist' && m.mode === 'mobile'
      const initial = angle(j.target_deg ?? j.actual_deg ?? j.min_deg,j)
      text(e.joint,j.label)
      text(e.key,j.key)
      text(e.target,isolated ? '已隔离' : fmt(panel.drag?.value ?? j.target_deg ?? j.actual_deg))
      text(e.actual,'实测 ' + fmt(j.actual_deg) + '　目标 ' + fmt(j.target_deg))
      e.slider.hidden = isolated || waist
      e.range.disabled = !editable(j)
      e.range.setAttribute('aria-label',j.label + '目标角')
      if (!panel.drag) {
        e.range.min = String(j.min_deg)
        e.range.max = String(j.max_deg)
        e.range.value = String(initial)
      }
      text(e.min,fmt(j.min_deg))
      text(e.max,fmt(j.max_deg))
      select(e.steps,step,!!panel.drag)
      show(e.angleHint, isolated ? '此轴跟踪异常，已停止调节。反馈仅供排查。' :
        waist ? '移动 + 上肢模式下腰部持位。仅全身控制可调节腰部目标角。' :
        editable(j) ? '拖动预览目标角，松开后发送。点按 − / + 立即调整。' :
        reserved(s) && id >= 15 ? '上肢已为 VLA 保留。停止 VLA 后可手动调节关节。' :
        '当前关节只读，请检查模式与反馈。', isolated ? 'warn' : 'muted')
    }
  }
}

export function mount(root,ctx) {
  root.innerHTML = `<div class="man-page stack">
    <section class="card man-group">
      <div class="row">
        <strong>当前模式</strong><span data-el="mode"></span><span data-el="owner" hidden></span>
        <span data-el="activity" hidden></span><span class="spacer"></span>
        <button data-el="refresh" title="刷新机载状态">刷新</button>
        <button data-el="exit">退出接管</button>

      </div>
      <div data-el="message" hidden></div><div data-el="fault" role="alert" hidden></div>
      <div class="man-split"></div>
      <div class="row"><span>切换到</span>
        <div class="segmented grow" data-el="modes">${choices({upper:modes.upper,mobile:modes.mobile,full:modes.full})}</div>
        <button class="primary" data-el="apply">切换模式</button>
      </div>
      <div class="row small"><span data-el="hardware" class="muted"></span><span class="spacer"></span><span data-el="detail"></span></div>
      <div data-el="instructions" hidden></div><div data-el="preflight" hidden></div>
      <label class="man-confirm" data-el="box" hidden><input type="checkbox" data-el="accepted"><span data-el="declaration"></span></label>
      <div data-el="notice" hidden></div>
    </section>
    <div data-el="vla" hidden></div><div data-el="movement" hidden></div>
    <div class="man-columns">
      <section class="card man-group">
        <header class="row"><strong>关节角度</strong><span class="spacer"></span><span data-el="total" class="muted small"></span></header>
        <div class="segmented" data-el="limbs">${choices(limbs)}</div>
        <div class="man-empty muted" data-el="empty">暂无关节反馈</div>
        <div data-el="axes" hidden>
          <div class="man-labels small muted"><span>编号 · 关节</span><span>实际</span><span>目标</span><span>点动</span></div>
          <div data-el="rows"></div>
        </div>
        <span class="muted small" data-el="handInfo" hidden>手指显示由电机位置换算的等效角度。</span>
      </section>
      <div class="stack">
        <section data-el="angle" class="card man-group" hidden>
          <header class="row"><strong data-el="joint"></strong><span class="spacer"></span><output data-el="target" class="man-degree"></output></header>
          <span data-el="key" class="mono small muted"></span>
          <span data-el="actual" class="small"></span>
          <div data-el="slider" class="man-group">
            <input type="range" step="any" data-el="range" disabled>
            <div class="row small muted"><span data-el="min"></span><span class="spacer"></span><span data-el="max"></span></div>
            <div class="row"><span>步长</span><div class="segmented grow" data-el="steps">${choices({'0.1':'0.1°','1.0':'1°','5.0':'5°'})}</div></div>
          </div>
          <span data-el="angleHint"></span>
        </section>
        <section class="card man-group man-api">
          <strong data-el="api"></strong>
          <span class="small muted">切换面板会停止点动并保留接管。离开控制面板将停止执行中的上肢 VLA 并持位。外部程序须自行保活，超时 <span data-el="lease"></span> 秒。</span>
          <span class="small mono" data-el="endpoint"></span>
          <span class="small muted" data-el="path"></span>
        </section>
      </div>
    </div>
  </div>`
  const e = elements(root)
  const panel = {requested:'off', drag:null}
  panels.set(ctx,panel)
  const joints = jointControls(e,ctx,panel,refresh)
  let previous, consent, lastRequirement, move
  const unmountVla = ctx.mountVla(e.vla,true)
  function reset() {
    joints.cancel()
    consent = null
    e.accepted.checked = false
    jogInputs.get(ctx)?.cancel()
  }
  function available() {
    const s = ctx.state, m = manual(s)
    return !!m && !s.busy && !s.jogging && !external(s) && !m.switching && !reserved(s) &&
      !m.model_positioning && !posing() && !panel.drag && !s.awaitingStop && !s.resuming
  }
  function canSwitch() {
    const s = ctx.state, m = manual(s), mode = panel.requested
    if (!available() || stopped(s) || mode === 'off' || mode === m.mode) return false
    const kind = confirmation(m,mode)
    return m.direct_modes && m.hardware_known && !m.moving &&
      (kind !== 'grounded' || m.standby_ready) && (kind === 'ordinary' || consent === kind)
  }
  choose(e.modes, next => {
    if (!available() || next === panel.requested) return
    reset()
    panel.requested = next
    refresh()
  })
  e.accepted.onchange = () => {
    const m = manual(ctx.state)
    consent = m && e.accepted.checked && !e.box.hidden ? confirmation(m,panel.requested) : null
    refresh()
  }
  e.refresh.onclick = () => invoke(ctx,'manual.refresh')
  e.exit.onclick = () => {
    const m = manual(ctx.state)
    if (!m) return
    reset()
    if (m.pending_mode) void invoke(ctx,'manual.stop',m.epoch)
    else if (m.model_positioning && ctx.state.owns) void invoke(ctx,'manual.hold',m.epoch)
    else void exitControl(ctx)
  }
  e.apply.onclick = event => {
    if (!fresh(event) || !canSwitch()) return
    const next = panel.requested, m = ctx.state.manual
    const required = confirmation(m,next)
    reset()
    if (next === 'off') void exitControl(ctx)
    else void invoke(ctx,'manual.mode',next,m.epoch,required)
    refresh()
  }
  function modePanel(s,m) {
    const next = panel.requested, kind = m ? confirmation(m,next) : 'ordinary'
    const ext = external(s), blocker = retakeBlocker(ctx), pending = m?.pending_mode
    const changing = m && next !== 'off' && m.mode !== next
    const pose = !!(m?.model_positioning && s.owns)
    const title = pending ? '正在切换到' + modes[pending] : !m ? '等待机载反馈' :
      m.mode === 'off' ? '未启用手动控制' : modes[m.mode]
    show(e.mode,title,'pill ' + (stopped(s) ? 'bad' : m?.switching || m?.mode === 'full' ? 'warn' : m?.ready ? 'good' : 'muted'))
    show(e.owner,m?.head_follow ? '头显跟随移动' : m?.vision_following ? '头显控制上肢' : ext ? '外部控制中' : m?.model_positioning ? '上肢摆位中' : m?.vla_active ? 'VLA 控制上肢' : '',
      ext || pose ? 'warn' : 'good')
    show(e.activity,stopped(s) ? '已锁定' : m?.switching ? '交接中' : m?.moving ? '移动中' : s.busy ? '处理中' : '', stopped(s) ? 'bad' : 'warn')
    show(e.fault,fingerWarning(m),'warn man-alert')
    show(e.message,s.manualMessage,'warn')
    e.refresh.disabled = !s.connected || s.busy || !!m?.switching || pose
    e.exit.hidden = !pending && !pose && !ext
    e.exit.disabled = pending ? false : pose ? s.busy : !canExit(s) || !!panel.drag
    text(e.exit,pending ? '停止切换' : pose ? '停止摆位' : '退出接管')
    select(e.modes,next,!available())
    e.apply.disabled = !canSwitch()
    text(e.apply,'切换模式')
    text(e.hardware,m ? hardware(m) : s.connected ? '等待 PC2 返回手动控制状态。' : '请先在连接设置中连接真机。')
    show(e.detail,m ? detail(m) : '',stopped(s) ? 'bad' : m?.switching ? 'warn' : 'muted')
    let instruction = '', note = '', required = null
    if (m) {
      if (m.model_positioning) instruction = '正在摆回模型起始姿态。停止摆位后将保留接管并持位。'
      else if (m.switching) instruction = '请保持现场保护。切换期间不能调节关节或发送移动指令。'
      else if (stopped(s) || ext) {
        instruction = blocker || '重新接管将按实测角度接管「' + modes[retakeMode(ctx)] + '」，原会话及未执行的目标将失效。'
        if (!blocker && retakeMode(ctx)==='full') note = '接管现有全身控制仍无步态平衡，请保持独立悬挂。'
      } else if (!m.direct_modes) instruction = '请更新 PC2 服务以支持直接切换控制模式。'
      else {
        if (changing && m.moving) instruction = '请先停止移动再切换模式。'
        else if (changing && kind !== 'ordinary') {
          required = kind
          if (kind === 'grounded') instruction = (m.fsm === 4 ? '已锁定站立，切换后机器人将主动平衡。' :
            '切换将解除低层持位，机器人将主动站立并启用原厂常规步态。') + '移动指令需另行发送。'
          else instruction = m.low_level ? '全身控制不维持平衡，可直接驱动腿、腰、双臂和双手。' :
            '切换将先进入阻尼，再释放原厂控制权。机器人将失去步态平衡。'
        }
        if (next === 'upper') note = m.mobile_ready ? '原厂步态保持下盘平衡，仅可调节双臂和双手。' : '仅可调节双臂和双手。低层控制不提供平衡。'
        if (next === 'mobile' && m.mobile_ready && !m.finger_faults?.length) note = '原厂步态保持平衡。你控制移动与转向，双臂和双手可交给 VLA。'
        if (m.mode === 'full' && ['off','full'].includes(next)) note = '全身控制不维持平衡。退出后低层仍将保持腿腰位置，请保持独立悬挂。'
      }
    }
    if (required !== lastRequirement) {
      lastRequirement = required
      consent = null
      e.accepted.checked = false
      e.apply.disabled = !canSwitch()
    }
    e.box.hidden = !required
    e.accepted.disabled = !available()
    text(e.declaration,required === 'grounded' ? '已摆好可站立姿势，双脚平稳着地，有防倒保护且已清场，允许机器人站立并平衡。' :
      '机器人已独立悬挂，四肢有支撑，运动范围内无人且无障碍物。')
    show(e.instructions,instruction,'warn')
    show(e.preflight,required === 'grounded' ? preflight(m) : '',m?.standby_ready ? 'muted' : 'warn')
    show(e.notice,note,m?.mode === 'full' ? 'warn' : 'muted')
  }
  function refresh() {
    const s = ctx.state, m = manual(s), token = session(s)
    if (token !== previous) {
      reset()
      previous = token
      panel.requested = m?.pending_mode || (m?.mode === 'off' && m.locked && ['upper','mobile'].includes(m.retake_mode) ? m.retake_mode : m?.mode) || 'off'
    }
    joints.update()
    modePanel(s,m)
    e.vla.hidden = !['upper','mobile','full'].includes(panel.requested)
    e.movement.hidden = panel.requested !== 'mobile'
    show(e.api,s.api?.message || '本机 API 尚未启动',s.api?.ready ? 'good' : 'warn')
    text(e.lease,String((m?.lease_ms ?? 850)/1000))
    text(e.endpoint,'http://127.0.0.1:' + (s.api?.port ?? 18796) + '/v1/manual/status')
    text(e.path,s.api?.tokenPath ? '凭据路径　' + s.api.tokenPath : '')
    move?.update()
  }
  const unsub = ctx.subscribe(refresh)
  move = movement(e.movement,ctx,false)
  const deactivate = () => { reset(); refresh() }
  window.addEventListener('blur',deactivate)
  document.addEventListener('visibilitychange',deactivate)
  const observer = new MutationObserver(refresh)
  observer.observe(e.vla,{attributes:true,attributeFilter:['data-confirming']})
  return () => {
    observer.disconnect()
    window.removeEventListener('blur',deactivate)
    document.removeEventListener('visibilitychange',deactivate)
    unsub()
    reset()
    move.dispose()
    unmountVla()
    panels.delete(ctx)
  }
}
