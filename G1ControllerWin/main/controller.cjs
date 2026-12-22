'use strict';
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { Transport } = require('./transport.cjs');
const { createManual } = require('./manual.cjs');
const { createTraffic } = require('./traffic.cjs');
const { createCameras } = require('./cameras.cjs');
const { createApi } = require('./api.cjs');
const { createLibrary } = require('./library.cjs');
const { createCapture } = require('./capture.cjs');
const { createVla } = require('./vla.cjs');

const pages = ['dashboard', 'manual', 'joints', 'hands', 'tasks', 'cameras', 'calibration', 'library', 'traffic', 'settings', 'logs'];
const goodID = n => Number.isSafeInteger(n) && n > 0;
const localMemory = () => ({ availableMiB: os.freemem()/1048576, totalMiB: os.totalmem()/1048576 });
const requireState = (yes, detail = '控制状态已改变，请刷新后重试。') => { if (!yes) throw new Error(detail); };
const fresh = s => s.connected && !s.error && s.status?.simulation === false && goodID(s.status.runtime_id) &&
  Date.now() >= s.statusAt && Date.now() - s.statusAt < 900;

function resumeIssue(state) {
  const s = state.status;
  if (!fresh(state)) return '等待机载状态更新。';
  if (!s.locked || s.mode !== 'stopped' || !['mac_stop','vision_stop_emergency'].includes(s.reason) ||
      s.fatal !== false || s.restart_pending !== false) return '仅可解除软件急停。请先检查机载故障或维护状态。';
  if (s.mac_resume_supported !== true) return '请更新 PC2 控制服务或使用 Vision Pro。';
  if (state.awaitingStop || state.resuming || state.activating || state.posing || state.updatingRecorder || state.vlaBusy ||
      s.api_online || s.vision_following || s.moving || s.activation_pending) return '请等待控制任务停止。';
  if (s.recorder?.recording || s.recorder?.converting || s.recorder?.flushing) return '请先结束机载录制并等待保存。';
  if (!s.ready || !goodID(s.epoch) || !goodID(s.sample) || !(s.feedback_age_ms >= 0 && s.feedback_age_ms < 150) ||
      s.feedback_age_ms == null || !s.can_resume) return 'PC2 尚未允许解除，请核对持位和关节反馈。';
  return '';
}

function createController(options) {
  const { send, userData, dialog, getWindow } = options;
  const file = path.join(userData, 'connection.json');
  let saved;
  try { saved = JSON.parse(fs.readFileSync(file, 'utf8')); } catch {}
  let state = {
    page:'dashboard', host:typeof saved?.host === 'string' ? saved.host : '192.168.123.164',
    port:Number.isInteger(saved?.port) ? saved.port : 18765, keyPath:typeof saved?.keyPath === 'string' ? saved.keyPath : '',
    connected:false, connecting:false, status:null, statusAt:0, manual:null, owns:false, busy:false, error:'',
    vlaBusy:false, memory:{local:localMemory(), robot:null}, awaitingStop:false, resuming:false,
    activating:false, posing:false, updatingRecorder:false, livePending:false, hotKeyActive:false
  };
  let session = 0, revision = 0, latest = -1, pendingLive = null, disposed = false;
  let pulse, notify, sampling, dirty = false, stopping = false;
  const modules = [], handlers = new Map(), logs = [];
  const log = (text, kind = 'info') => {
    const entry = { at: Date.now(), text: String(text).slice(0,1600), kind };
    logs.push(entry);
    if (logs.length > 200) logs.shift();
    send('log', entry);
  };
  // Modules may publish as a result of a state change. Notify them once on
  // changes of control inputs, never recursively on their own telemetry.
  function patch(fields) {
    if (disposed) return;
    state = { ...state, ...fields };
    if (fields.vla) state.vlaBusy = fields.vla.phase !== 'idle';
    state.resumeIssue = state.status?.locked ? resumeIssue(state) : '';
    if (!notify) notify = setTimeout(() => { notify = null; send('state', state); }, 24);
    if (!Object.keys(fields).some(k => ['connected','status','error','page','owns','manual','busy','awaitingStop','resuming',
      'activating','posing','vla','releasingVla','updatingRecorder'].includes(k))) return;
    if (!dirty) {
      dirty = true;
      queueMicrotask(() => {
        dirty = false;
        if (disposed) return;
        for (const mod of modules) mod.onState?.(state);
      });
    }
  }
  const emit = (topic, data) => {
    if (disposed) return;
    switch (topic) {
      case 'api-traffic': case 'traffic': case 'vision-traffic': env.traffic?.onTraffic(topic,data); break;
      case 'memory': patch({memory:{...state.memory, robot:data}}); break;
      case 'n17-log': case 'n17-process': env.vla?.onTunnel(topic,data); break;
      case 'disconnect': disconnect(data?.message || '连接中断。'); break;
      case 'camera-frame': case 'library.progress': case 'library.changed': send(topic,data); break;
    }
  };
  const confirmHost = async (host, fingerprint) => {
    const result = await dialog.showMessageBox(getWindow(), { type:'question', title:'首次连接 PC2',
      message:'请与机器人上的 SSH 主机指纹核对', detail:host + '\n' + fingerprint,
      buttons:['取消','指纹一致并信任'], defaultId:0, cancelId:0 });
    return result.response === 1;
  };
  const transport = new Transport({ userData, emit, confirmHost });
  const env = { ...options, transport, log, patch, emit, getState:()=>state, stopVla:reason=>env.vla.stop(reason) };
  function register(actions) {
    for (const [action, handler] of Object.entries(actions)) {
      if (handlers.has(action) || typeof handler !== 'function') throw new Error('IPC ' + action);
      handlers.set(action,handler);
    }
  }
  for (const [name, init] of Object.entries({traffic:createTraffic, cameras:createCameras, manual:createManual,
      library:createLibrary, capture:createCapture, vla:createVla, api:createApi})) {
    const mod = env[name] = init(env);
    register(mod.handlers);
    modules.push(mod);
  }
  const read = () => transport.request('GET','/v1/status', undefined, {sample:true, timeout:700});
  function checkLive(s, start) {
    if (!pendingLive || start < pendingLive.at) return;
    const r = s.recorder;
    const changed = s.runtime_id !== pendingLive.runtime;
    if (!changed && r?.live_flushing === false && r.last_live_id && r.last_live_id !== pendingLive.previous) {
      log('30sLive 已保存到「录制资料库 → 机器人」。');
      send('library.changed',null);
    } else if (changed || performance.now() - pendingLive.at > 60000 || (r?.live_flushing === false && r.live_error)) {
      log('未确认 30sLive 保存，请检查机器人资料库和磁盘空间。','warn');
    } else return;
    pendingLive = null;
    patch({livePending:false});
  }
  function accept(s, started, ms) {
    if (started < latest || !state.connected) return;
    latest = started;
    const old = state.status;
    if (old && old.runtime_id !== s.runtime_id) {
      ++revision;
      patch({resuming:false, activating:false, posing:false});
      log('PC2 服务已切换，控制会话已失效。','warn');
    }
    if (old?.mode !== s.mode || old?.locked !== s.locked)
      log('PC2 · ' + s.mode + ' · ' + s.reason, s.locked ? 'warn' : 'info');
    if (old?.reason !== s.reason && ['api_move_done','api_pose_warning'].includes(s.reason))
      log(s.reason === 'api_pose_warning' ? '摆位存在偏差，请核对实际姿态。' : '机载已完成摆位。', s.reason === 'api_pose_warning' ? 'warn':'info');
    if (old?.vision_online !== s.vision_online) log(s.vision_online?'头显追踪在线。':'未检测到头显追踪。');
    if (old && old.vision_following !== s.vision_following) log(s.vision_following?'头显已开始跟随。':'头显跟随已结束。');
    if (s.hold_confirmed && !old?.hold_confirmed) log('双臂持位反馈符合阈值。');
    if (Number.isFinite(s.battery) && s.battery <= 20 && (old?.battery ?? 100) > 20) log('G1 电量不高于 20%。','warn');
    checkLive(s, started);
    patch({status:s, statusAt:Date.now() - Math.round(ms), rtt:ms, error:''});
    env.capture.onSample(s, ms);
  }
  // One ordered status stream. Manual polling and its ownership renewal do not
  // depend on a renderer, the selected tab, VLA execution, or camera cadence.
  async function poll(g) {
    const started = performance.now();
    if (g !== session || disposed || !state.connected) return;
    const barrier = revision;
    try {
      const sample = started - sampling < 95;
      if (!sample) sampling = started;
      const s = await transport.request('GET','/v1/status',undefined,{sample,timeout:650});
      // Ignore GETs straddling a stop or recovery. Those transitions have
      // their own readback and may complete in a different order.
      if (g === session && barrier === revision && !state.awaitingStop && !state.resuming)
        accept(s,started,performance.now()-started);
    } catch (error) {
      if (g !== session || barrier !== revision || state.awaitingStop || state.resuming) return;
      env.manual.stopJog();
      if (state.vla?.mobile) void env.vla.stop('机载反馈中断，已请求暂停上肢 VLA。');
      if (!state.error) log('未收到机载反馈，正在重试。','warn');
      patch({error:error.message});
    }
    if (g === session) pulse = setTimeout(()=>poll(g), Math.max(0,(env.capture.recording ? 1000/30 : state.page === 'hands' ? 60 : 100) - (performance.now()-started)));
  }
  async function connect(settings) {
    requireState(!state.connected && !state.connecting, '请先断开已有连接。');
    const g = ++session;
    patch({connecting:true,error:''});
    try {
      const result = await transport.connect(settings);
      if (g !== session) return;
      const prefs = {host:result.host, port:Number(settings.port || 18765), keyPath:settings.keyPath || ''};
      try { fs.writeFileSync(file,JSON.stringify(prefs),{mode:0o600}); }
      catch { log('无法保存连接偏好。','warn'); }
      latest = sampling = -Infinity;
      patch({...prefs, forwardPort:result.port, fingerprint:result.fingerprint, connected:true, connecting:false});
      log('已连接 ' + result.host + '，本机转发端口 ' + result.port + '。');
      // Always poll again after SSH authentication before enabling control.
      void poll(g);
    } catch (error) {
      if (g !== session) return;
      transport.close();
      patch({connecting:false,error:error.message});
      log(error.message,'error');
      throw error;
    }
  }
  function disconnect(error = '') {
    ++session;
    ++revision;
    clearTimeout(pulse);
    pendingLive = null;
    transport.close();
    patch({connected:false, connecting:false, status:null, statusAt:0, rtt:null, forwardPort:null, fingerprint:'',
      awaitingStop:false, resuming:false, posing:false, activating:false, updatingRecorder:false, livePending:false,
      memory:{...state.memory,robot:null}, error});
    for (const m of modules) m.onDisconnect?.();
    log(error || '连接已断开。',error?'error':'info');
  }
  async function estop() {
    if (!transport.connected || state.awaitingStop) return;
    const g = session, original = state.status;
    ++revision;
    patch({awaitingStop:true, resuming:false, activating:false, posing:false});
    env.manual.revoke();
    void env.vla.stop();
    log('正在发送软件急停。','warn');
    // Use an independent exchange. On a lost reply read back before retrying.
    let retry = false;
    while (g === session && state.connected && state.awaitingStop) {
      const start = performance.now();
      try {
        const s = retry ? await read() : await transport.request('POST','/v1/mac/stop',{}, {timeout:550});
        if (g !== session) return;
        const replaced = original && (s.runtime_id !== original.runtime_id ||
          (s.epoch !== original.epoch && ['mac_resume','vision_resume'].includes(s.reason)));
        if ((s.locked && s.mode === 'stopped') || replaced) {
          ++revision;
          accept(s,start,performance.now()-start);
          patch({awaitingStop:false});
          log(s.locked ? 'PC2 已确认急停，请检查持位状态。' : '控制会话已变化，请立即核实现场状态。','warn');
          return;
        }
      } catch {}
      retry = !retry;
      await new Promise(resolve=>setTimeout(resolve,80));
    }
  }
  async function resume(runtime,epoch) {
    const before = state.status;
    const issue = resumeIssue(state);
    requireState(!issue,issue);
    requireState(before.runtime_id === runtime && before.epoch === epoch);
    const rev = ++revision;
    patch({resuming:true});
    try {
      const start = performance.now(), s = await read(), now = performance.now();
      requireState(rev === revision && now - start < 450 && before.reason === s.reason &&
        runtime === s.runtime_id && epoch === s.epoch && !resumeIssue({...state,resuming:false,status:s}));
      const reply = await transport.request('POST','/v1/mac/resume',{runtime_id:runtime,epoch,sample:s.sample});
      requireState(rev === revision && !reply.locked && reply.runtime_id === runtime && reply.epoch !== epoch &&
        reply.mode === 'vision' && reply.reason === 'mac_resume', '未确认解除急停。请核对现场，操作不会自动重发。');
      accept(reply,now,performance.now()-now);
      log('软件急停已解除，未恢复旧指令。');
    } finally { if (rev === revision) { ++revision; patch({resuming:false}); } }
  }
  async function arms(preset) {
    const move = preset != null, old = state.status, rev = revision;
    requireState(!move || ['model','sides'].includes(preset));
    const available = () => fresh(state) && !state.busy && !state.leaseActive && !state.owns && !state.vlaBusy &&
      !state.awaitingStop && !state.resuming && !state.manual?.switching && rev === revision;
    requireState(available() && !state.activating && !state.posing);
    patch(move?{posing:true}:{activating:true});
    try {
      if (move) await transport.apiToken();
      const start = performance.now(), s = await read(), now = performance.now();
      requireState(available() && now - start < 450 && old.runtime_id === s.runtime_id && old.epoch === s.epoch &&
        s.ready && !s.locked && !s.fatal && !s.restart_pending && !s.vision_following && !s.returning &&
        !s.moving && !s.activation_pending && !s.api_online && ['vision','api'].includes(s.mode));
      if (move) requireState(s.runtime_ready && s.active && s.hold_confirmed && goodID(s.sample) &&
        s.feedback_age_ms != null && s.feedback_age_ms < 150, '请先确认上肢持位和关节反馈。');
      else requireState(s.can_activate_arms && s.runtime_ready === false &&
        (!state.manual || (state.manual.hardware_known && state.manual.low_level && state.manual.runtime_id === s.runtime_id && state.manual.epoch === s.epoch)), '请检查原厂步态状态，或使用「移动 + 上肢」接管。');
      const reply = await transport.request('POST',move?'/v1/api/move':'/v1/mac/activate',
        move?{preset,epoch:s.epoch,sample:s.sample}:{});
      requireState(rev === revision && s.runtime_id === reply.runtime_id && !reply.locked);
      // The API role lacks the recorder, hands and tactile fields. The
      // authenticated status stream supplies the next complete sample.
      log(move ? '已提交摆位，请观察关节反馈。' : '已请求启用双臂控制器。');
    } finally { if (rev === revision) patch({posing:false,activating:false}); }
  }
  async function record(action) {
    const r = state.status?.recorder, runtime = state.status?.runtime_id, g = session;
    const live = action === 'live';
    requireState(fresh(state) && r && !state.updatingRecorder && !state.awaitingStop && !state.resuming &&
      !state.status.restart_pending && (live ? !state.livePending && r.live_flushing === false &&
      !r.emergency_flushing && r.buffer_seconds > 0 : !r.flushing &&
      (action === 'start' ? !r.recording && !r.converting : action === 'stop' && r.recording)), '请检查 PC2 录制和缓存状态。');
    patch({updatingRecorder:true});
    const start = performance.now();
    try {
      const ret = await transport.request('POST','/v1/mac/record/'+action,{runtime_id:runtime},{timeout:4000});
      requireState(g === session && runtime === ret.runtime_id && runtime === state.status?.runtime_id && ret.recorder);
      if (live) {
        pendingLive = {runtime, previous:r.last_live_id, at:start};
        patch({livePending:true});
        checkLive(ret,start);
      } else {
        requireState(ret.recorder.recording === (action === 'start'),'未确认录制状态，请核对 PC2。');
        log(action === 'start' ? 'PC2 正在录制关节、双手和三个相机。' : '已停止录制，请在机器人资料库中检查保存结果。');
      }
      if (state.status?.runtime_id === runtime && !state.awaitingStop) patch({status:{...state.status,recorder:ret.recorder}});
    } finally { if (g === session) patch({updatingRecorder:false}); }
  }
  register({
    'app.init':()=>({state,logs,pages}),
    'app.page':page=>{ requireState(pages.includes(page)); patch({page}); },
    'connection.connect':connect,
    'connection.disconnect':()=>{
      requireState(!state.owns && !state.leaseActive && !state.vlaBusy && !state.busy && !state.posing && !state.activating &&
        !state.awaitingStop && !state.resuming && !state.updatingRecorder && !env.capture.activeId,
        '请先停止本机录制、VLA 和控制任务，并主动退出接管。');
      disconnect();
    },
    'connection.checkLauncher':host=>transport.checkLauncher(host),
    'connection.selectKey':async()=>{
      const result = await dialog.showOpenDialog(getWindow(),{title:'选择 SSH 私钥',properties:['openFile']});
      return result.canceled?null:result.filePaths[0];
    },
    'control.estop':estop, 'control.resume':resume, 'control.activate':()=>arms(null),
    'control.pose':preset=>{ requireState(typeof preset === 'string'); return arms(preset); },
    'control.record':record, 'logs.clear':()=>{logs.length=0;send('logs-cleared');}
  });
  const manualTimer = setInterval(()=>{ if (state.connected) void env.manual.poll(); },140);
  let lastMemory = performance.now();
  const clock = setInterval(()=>{
    if (performance.now() - lastMemory >= 1000) { lastMemory = performance.now(); patch({memory:{...state.memory,local:localMemory()}}); }
    if (state.connected && state.status && !state.awaitingStop && !state.resuming && Date.now() - state.statusAt >= 900) {
      env.manual.stopJog();
      void env.vla.stop('机载反馈过期，已停止 VLA。');
      patch({status:null, error:'机载反馈已过期，等待连接恢复。'});
    }
  },250);
  return {
    get state(){ return state; }, patch, log, estop,
    blur:()=>env.manual.stopJog(),
    async invoke(key,args) {
      const fn = handlers.get(key);
      requireState(fn && Array.isArray(args) && args.length <= 8 && (!stopping || key === 'control.estop'), '当前操作不可用。');
      return await fn(...args);
    },
    async dispose() {
      if (stopping) return;
      stopping = true;
      clearInterval(manualTimer); clearInterval(clock); clearTimeout(pulse);
      env.manual.stopJog();
      await Promise.allSettled([env.vla.dispose(), env.capture.dispose()]);
      disposed = true;
      ++session; ++revision;
      clearTimeout(pulse); clearTimeout(notify);
      for (const m of modules) if (m !== env.vla && m !== env.capture) m.dispose?.();
      transport.close();
    }
  };
}
module.exports = {createController, resumeIssue, pages};
