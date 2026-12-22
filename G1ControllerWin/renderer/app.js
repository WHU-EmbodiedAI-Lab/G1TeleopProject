import {mountRobot, mountJoints} from './robot.js'
import {mount as manual, mountJog, retake, exitControl, fingerWarning} from './manual.js'
import {mount as hands} from './hands.js'
import {mount as tasks, mountVla} from './vla.js'
import {mount as cameras, mountCalibration, mountPreview} from './cameras.js'
import {mount as library} from './library.js'
import {mount as capture} from './capture.js'
import {mount as traffic, formatRate} from './traffic.js'
import {mount as settings, mountLogs, armActivity} from './settings.js'

const $ = id => document.getElementById(id)
const set = (el, text) => { if (el.textContent !== text) el.textContent = text }
const esc = value => String(value ?? '').replace(/[&<>"']/g, c =>
  ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'})[c])
const pages = {
  dashboard:['概览', dashboard, 'M3 3h8v8H3zM14 3h7v5h-7zM3 14h8v7H3zM14 11h7v10h-7z'],
  manual:['手动控制',manual,'M4 6h8m4 0h4M4 12h2m4 0h10M4 18h10m4 0h2M12 4v4M8 10v4M16 16v4'],
  tasks:['VLA 任务',tasks,'M9 5h12M9 12h12M9 19h12M2 5l1 1 2-2M2 12l1 1 2-2M2 19l1 1 2-2'],
  joints:['关节状态',mountJoints,'M7 18l5-6 5-6M7 18a2 2 0 1 1-4 0 2 2 0 1 1 4 0M21 6a2 2 0 1 1-4 0 2 2 0 1 1 4 0M5 9l5 6M14 9l5 6'],
  hands:['灵巧手',hands,'M6 12V6a1.5 1.5 0 0 1 3 0v4-6a1.5 1.5 0 0 1 3 0v6-5a1.5 1.5 0 0 1 3 0v6-4a1.5 1.5 0 0 1 3 0v8c0 8-10 9-13 3l-3-6q0-3 4 0Z'],
  cameras:['相机预览',cameras,'M3 6h12v12H3zM15 10l6-3v10l-6-3'],
  calibration:['相机标定',mountCalibration,'M12 2v5m0 10v5M2 12h5m10 0h5M20 12a8 8 0 1 1-16 0 8 8 0 1 1 16 0M12 12h.1'],
  library:['录制资料库',library,'M2 6h7l2 2h11v12H2zM6 3h6l2 2h6'],
  traffic:['数据传输',traffic,'M2 12h5l3-8 4 16 3-8h5'],
  settings:['连接设置',settings,'M9 15l6-6M6 10l-2 2a5 5 0 0 0 7 7l2-2M11 7l2-2a5 5 0 0 1 7 7l-2 2'],
  logs:['事件记录',mountLogs,'M5 3h14v18H5zM9 8h6M9 12h6M9 16h4']
}
const listeners = new Set()
const {call,on} = window.g1
const initial = await call('app.init')
let current = '', unmount, timer, navigation = 0, issues = 0
function toast(text,kind = 'info') {
  const node = $('toast')
  set(node,String(text)); node.className = kind; node.hidden = false
  clearTimeout(timer)
  timer = setTimeout(()=>{node.hidden=true},kind === 'error'?7500:3700)
}
function fail(error) {
  ++issues
  console.error(error)
  toast(error?.message || '界面更新异常，请查看事件记录。','error')
}
function log(text,kind='info') {
  const item = {text:String(text),kind,at:Date.now()}
  append(item)
}
function append(item) {
  ctx.logs.push(item)
  if (ctx.logs.length > 200) ctx.logs.shift()
  const node = $('status')
  node.dataset.kind = item.kind
  set(node.querySelector('span'),new Date(item.at).toLocaleTimeString('zh-CN')+'　'+item.text)
  if (item.kind === 'error') toast(item.text,'error')
}
function confirm(title, message, okLabel='确认') {
  const dialog = $('confirm')
  if (dialog.open) return Promise.resolve(false)
  set($('prompt'),title); set($('description'),message); set($('proceed'),okLabel)
  dialog.returnValue = ''
  return new Promise(resolve=>{
    dialog.addEventListener('close',()=>resolve(dialog.returnValue === 'ok'),{once:true})
    dialog.showModal()
  })
}
const ctx = {
  state:initial.state, logs:initial.logs, call, on, go, esc, log, toast, confirm,
  mountVla:(root,mobile)=>mountVla(root,ctx,mobile), mountJog:root=>mountJog(root,ctx),
  subscribe(fn) { listeners.add(fn); fn(ctx.state); return ()=>listeners.delete(fn) }
}
function update(snapshot) {
  ctx.state = {...snapshot,page:current || snapshot.page}
  for (const fn of listeners) {
    try { fn(ctx.state) } catch (e) { listeners.delete(fn); fail(e) }
  }
}
async function go(page, param) {
  if (!Object.hasOwn(pages,page)) return
  if (page === current && param === undefined) return
  const ticket = ++navigation
  $('confirm').close('cancel')
  await call('app.page',page)
  if (ticket !== navigation) return
  unmount?.()
  unmount = null
  current = page
  ctx.param = param
  update(ctx.state)
  const root = $('content')
  root.replaceChildren()
  document.querySelector('main').scrollTop = 0
  const [label,mount] = pages[page]
  set($('heading'),label)
  for (const button of $('nav').querySelectorAll('button')) {
    if (button.dataset.page === page) button.setAttribute('aria-current','page')
    else button.removeAttribute('aria-current')
  }
  unmount = mount(root,ctx)
}
function renderMain(state) {
  const {connected,status:s, manual:m, awaitingStop, resuming} = state
  const active = !!(connected && s)
  const rec = s?.recorder
  const idle = active && !state.updatingRecorder && !awaitingStop && !resuming && !s.restart_pending
  const power = n=>Number.isFinite(n)?Math.round(n)+'%':'—'
  set($('power'),power(s?.battery))
  set($('vision'),!s?.vision_online?'离线':s.vision_power_age_ms < 3000 && Number.isFinite(s.vision_battery)
    ?power(s.vision_battery)+(s.vision_power_state === 'charging'?' ⚡':''):s.vision_following?'跟随中':'在线')
  set($('latency'),active && Number.isFinite(state.rtt)?Math.round(state.rtt)+' ms':'—')
  const link = $('link')
  link.dataset.kind = active && !s.locked ? 'success' : connected ? 'warn' : ''
  set(link.querySelector('span'),state.connecting?'正在连接':active?s.locked?'控制已锁定':'已连接 PC2':connected?'等待反馈':'未连接')
  link.title = state.host
  $('capture').hidden = !(['hands','library','cameras'].includes(state.page) ||
    ['recording','saving','opening','starting'].includes(state.capture?.phase))
  $('retake').disabled = !active || state.busy || awaitingStop || resuming || !m?.retake_available
  $('exit').hidden = !state.owns
  $('exit').disabled = state.busy || state.vlaBusy || !!m?.switching || !active
  $('promptStop').hidden = !connected
  $('estop').disabled = !connected || awaitingStop
  set($('estop'),awaitingStop?'等待确认':'■　急停')
  $('resume').hidden = !s?.locked
  $('resume').title = state.resumeIssue || ''
  $('resume').disabled = !!state.resumeIssue || !idle || !s?.can_resume || s.mac_resume_supported !== true || state.vlaBusy || !!rec?.recording || !!rec?.flushing || !!rec?.converting
  for (const btn of document.querySelectorAll('button.remote')) {
    btn.disabled = !idle || !rec || rec.flushing || (!rec.recording && rec.converting)
    btn.classList.toggle('writing', !!rec?.recording)
    set(btn,rec?.recording?'■ 停止录制':rec?.flushing?'保存中…':'● 录制数据')
  }
  for (const btn of document.querySelectorAll('button.live')) {
    btn.disabled = !idle || state.livePending || rec?.live_flushing !== false || rec.emergency_flushing || !(rec.buffer_seconds > 0)
    set(btn,state.livePending || rec?.live_flushing?'保存中…':'30sLive 保存')
  }
  const notice = $('notice')
  const message = awaitingStop ? '正在等待 PC2 确认急停，请核实现场状态。' :
    s?.locked ? '控制已锁定 · '+s.reason+'　'+armActivity(state)+(state.resumeIssue?'　'+state.resumeIssue:'') :
    s?.fatal ? '机载控制故障 · '+s.reason : connected && state.error ? state.error : fingerWarning(m)
  notice.hidden = !message
  notice.classList.toggle('critical',!!(awaitingStop || s?.locked || s?.fatal))
  set(notice,message || '')
}
async function control(key,...args) {
  try { await call('control.'+key,...args) } catch(e) { toast(e.message,'error') }
}
function emergency() {
  if (!ctx.state.connected) return
  $('confirm').close('cancel')
  void control('estop')
}
function record(ev) {
  const r = ctx.state.status?.recorder
  if (r) void control('record',ev.currentTarget.classList.contains('live')?'live':r.recording?'stop':'start')
}
function dashboard(root,ctx) {
  root.innerHTML = '<div class="dash"><div class="stack"><div id="robot"></div><div id="front"></div></div>'+
    '<div class="stack"><div id="vla"></div>'+
    '<section class="card stack"><div class="row"><h2 class="grow">双臂状态</h2><span id="arm"></span></div>'+
    '<div id="hold" class="small muted"></div><div class="row"><span>控制来源</span><b class="grow" id="source"></b>'+
    '<button class="ghost" id="openManual">手动控制　›</button></div></section>'+
    '<section class="card stack"><div class="row"><h2 class="grow">机载录制</h2><button class="ghost" id="openLibrary">机器人资料库　›</button></div>'+
    '<div class="row"><button class="remote grow"></button><button class="live grow"></button></div>'+
    '<div id="stats" class="small muted"></div><div id="buffers" class="small"></div><div id="diskIssue" class="warn small"></div>'+
    '</section><section class="card row"><b>Windows 流量</b><span class="grow" id="rate"></span><button class="ghost" id="flow">数据传输　›</button></section>'+
    '</div></div>'
  const parts = [mountRobot($('robot'),ctx), mountPreview($('front'),ctx), ctx.mountVla($('vla'),false)]
  $('openLibrary').onclick = ()=>ctx.go('library','robot')
  $('openManual').onclick = ()=>ctx.go('manual')
  $('flow').onclick = ()=>ctx.go('traffic')
  for (const btn of root.querySelectorAll('button.remote,button.live')) btn.onclick = record
  renderMain(ctx.state)
  parts.push(ctx.subscribe(state=>{
    const s = state.status, r = s?.recorder
    set($('arm'),armActivity(state))
    set($('source'),s?({hold:'原位保持',vision:s.vision_following?'Vision Pro':'头显待命',api:'VLA / API',manual:state.owns?'本机手动控制':'手动控制',stopped:'已停止接收动作'})[s.mode]:'—')
    set($('hold'),!s?'连接后显示关节和持位反馈。':[
      s.hold_confirmed?'持位已确认':'持位未确认',
      Number.isFinite(s.hold_error_rad)?'偏差 '+s.hold_error_rad.toFixed(3)+' rad':'',
      Number.isFinite(s.hold_speed_rad_s)?'速度 '+s.hold_speed_rad_s.toFixed(3)+' rad/s':''
    ].filter(Boolean).join('　'))
    set($('rate'),formatRate(state.traffic?.windows?.rate?.sum))
    set($('stats'),r?'传感器 '+r.samples+' 帧　相机 '+['front','left','right'].map(id=>r.camera_frames?.[id] || 0).join(' / ')+' 帧　丢弃 '+r.dropped:'连接 PC2 后可同步录制全身关节、双手和三个相机。')
    set($('buffers'),r?'循环缓存 '+Number(r.buffer_seconds||0).toFixed(1)+' 秒　丢弃 '+(r.buffer_dropped || 0)+' 帧':'')
    set($('diskIssue'),[r?.error,r?.live_error,r?.emergency_error].filter(Boolean).join(' · '))
  }))
  return ()=>{ for (const f of parts) f?.() }
}

window.addEventListener('error',e=>fail(e.error || e.message))
window.addEventListener('unhandledrejection',e=>fail(e.reason))
for (const [key,[label,,icon]] of Object.entries(pages)) {
  const button = document.createElement('button')
  button.dataset.page = key
  button.innerHTML = '<svg viewBox="0 0 24 24" width="19" height="19" aria-hidden="true"><path d="'+icon+'"/></svg>'+label
  button.onclick = ()=>go(key)
  $('nav').append(button)
}
$('link').onclick = ()=>go('settings')
$('status').onclick = ()=>go('logs')
$('retake').onclick = ()=>retake(ctx)
$('exit').onclick = ()=>exitControl(ctx)
$('record').onclick = $('live').onclick = record
$('promptStop').onclick = $('estop').onclick = emergency
$('resume').onclick = async ()=>{
  const s = ctx.state.status
  if (s && await confirm('解除软件急停','确认急停原因已排除，现场已准备好恢复控制。解除后进入头显待命，不会重放之前的动作。','解除急停'))
    await control('resume',s.runtime_id,s.epoch)
}
let space = -Infinity, released = false
const shortcuts = ['tasks','dashboard','joints','cameras','library','settings','logs','traffic','hands','calibration']
window.addEventListener('keyup',e=>{ if (e.code === 'Space') released = true },true)
window.addEventListener('keydown',e=>{
  if (e.ctrlKey && !e.metaKey && !e.shiftKey && !e.altKey && !e.repeat && !$('confirm').open) {
    const key = e.code === 'KeyJ' ? 'manual' : /^Digit[0-9]$/.test(e.code) ? shortcuts[Number(e.code.at(-1))] : null
    if (key) { e.preventDefault(); void go(key) }
  }
  if (!ctx.state.connected || e.code !== 'Space' || e.ctrlKey || e.altKey || e.metaKey || e.shiftKey) {
    space = -Infinity; return
  }
  if (!e.target.closest('input,textarea,select,[contenteditable]')) e.preventDefault()
  if (e.repeat) return
  const now = performance.now()
  if (released && now - space <= 500) { e.preventDefault(); emergency(); space = -Infinity }
  else space = now
  released = false
},true)
window.addEventListener('blur',()=>{space=-Infinity})
on('log',append)
on('logs-cleared',()=>{ctx.logs.length=0;set($('status').querySelector('span'),'事件已清空')})
on('state',update)
ctx.subscribe(renderMain)
capture($('capture'),ctx)
await go('dashboard')
window.checkPage = async page=>{
  await go(page)
  await new Promise(resolve=>setTimeout(resolve,400))
  const overflow = document.querySelector('main').scrollWidth-document.querySelector('main').clientWidth
  return {ok:!issues && current===page && !!$('content').childElementCount && overflow < 3, overflow, issues}
}
