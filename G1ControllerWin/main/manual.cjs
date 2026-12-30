'use strict';

const { randomBytes } = require('node:crypto');
const { setTimeout: delay } = require('node:timers/promises');
const { performance } = require('node:perf_hooks');

const explanations = {
  manual_owned: '另一个客户端正在手动控制。',
  vla_active: '请先停止上肢 VLA。',
  vla_enabled: '请先停止上肢 VLA。',
  vla_busy: '请先停止上肢 VLA。',
  vla_unavailable: '请核对上肢控制权和双手反馈。',
  vla_not_ready: '请核对上肢控制权和双手反馈。',
  model_positioning: '双臂和双手正在摆位，请等待完成。',
  retake_unsupported: '当前机载版本或控制模式不支持重新接管。',
  retake_busy: '请先停止移动和其他任务，等待控制权交接完成。',
  retake_emergency: '急停生效，重新接管不能解除急停。',
  retake_fault: '机载故障尚未恢复，请先核查机器人。',
  retake_unstable: '请等机器人站稳、关节静止且反馈稳定后再接管。',
  retake_mode_required: '请先选择「仅上肢」或「移动 + 上肢」。',
  controller_busy: '请先结束当前动作，等待机器人持位。',
  manual_busy: '请先结束当前动作，等待机器人持位。',
  manual_inactive: '手动控制已超时，目标已取消。请重新选择模式。',
  manual_expired: '手动控制已超时，目标已取消。请重新选择模式。',
  switch_rejected: '未确认控制权交接，请保持支撑并核对机载状态。',
  switch_cancelled: '未确认控制权交接，请保持支撑并核对机载状态。',
  switch_unconfirmed: '未确认控制权交接，请保持支撑并核对机载状态。',
  restore_unconfirmed: '未确认控制权交接，请保持支撑并核对机载状态。',
  release_unconfirmed: '未确认控制权交接，请保持支撑并核对机载状态。',
  manual_writer_failed: '未确认关节控制输出，请立即核查真机。',
  manual_feedback_expired: '未确认关节控制输出，请立即核查真机。',
  arm_sdk_release_failed: '未确认关节控制输出，请立即核查真机。',
  gait_worker_failed: '原厂运动服务连接失败。',
  manual_handoff: '正在交接控制权',
  handoff_wait_lease: '正在确认手动会话',
  arm_release: '正在交还双臂控制权',
  restoring_service: '正在恢复原厂运动服务',
  enter_damping: '正在进入阻尼模式，请保持支撑。',
  stand_up: '机器人正在站立，请继续防倒保护。',
  settle_stand: '正在确认站立姿态，暂未启用平衡。',
  stand_level_wait: '已锁定站立，正在核对机身和双脚姿态。请继续扶稳。',
  stand_not_level: '锁定站姿未通过检查，尚未启用常规步态。请核对双脚着地和机身姿态。',
  balance_not_stable: '已进入原厂常规步态，尚未确认平衡稳定。请保持防倒保护。',
  enter_regular: '正在启用原厂常规步态',
  confirm_regular: '正在核对常规步态和里程计',
  release_service: '正在退出原厂运动服务',
  confirm_low: '正在确认低层控制权',
  unsafe_posture: '切换中检测到机身倾斜过大，已停止后续步骤。请核对姿态及支撑。',
  unsupported_fsm: '当前原厂状态不支持直接交接，请先核查机器人。',
  ground_required: '请先确认已摆好可站立姿势、双脚平稳着地并有防倒保护。',
  transition_cancelled: '切换已取消，请保持支撑并核对当前状态。',
  transition_timeout: '机载切换超时，请核对当前原厂模式和支撑。',
  transition_rejected: '原厂服务拒绝切换，请核对当前模式和机身姿态。',
  transition_failed: '未完成模式切换，请保持支撑并检查机载反馈。',
  transition_feedback_lost: '切换时反馈中断，请保持支撑并核查真机。',
  transition_lease_lost: '控制会话已过期，切换中止。请核对机载状态。',
  transition_arm_release_failed: '未确认双臂已交还控制权，请核查真机。',
  support_required: '请先确认机器人已独立支撑。',
  stale_epoch: '机载状态已更新。请核对最新角度后重新操作。',
  stale_sample: '机载状态已更新。请核对最新角度后重新操作。',
  replay: '机载状态已更新。请核对最新角度后重新操作。',
  hand_feedback_expired: '双手反馈不完整，已暂停手动控制。',
  finger_fault: '异常手指已隔离，暂不能执行 VLA 或模型摆位。',
  finger_stop_unavailable: '机载灵巧手驱动未确认支持单指停止，请检查驱动和双手反馈。',
  manual_tracking_error: '关节未跟上目标，已停止继续调角。',
  invalid_feedback: '双臂关节反馈异常，请现场核查。',
  waist_tracking_error: '腰部偏离持位目标，请保持防倒保护并核查腰部。',
  waist_feedback_invalid: '腰部关节反馈异常，请保持防倒保护并检查反馈。',
  angle_out_of_range: '关节角度超出允许范围。',
  lower_out_of_range: '关节角度超出允许范围。',
  feedback_unavailable: '等待最新关节和控制权反馈。',
  not_ready: '等待最新关节和控制权反馈。',
  mode_unknown: '等待最新关节和控制权反馈。',
  not_stationary: '请等各关节静止后再切换。',
  switching: '正在交接控制权，请稍候。',
  gait_not_ready: '常规步态尚未就绪，请核对原厂状态与里程计。',
  fsm_not_ready: '尚未启用常规步态',
  damp_required: '未确认进入阻尼模式，请保持独立支撑。',
  service_restored: '原厂服务已恢复',
  service_released: '原厂控制权已释放',
  moving: '正在执行移动指令',
  jogging: '按住移动中，松开即停。',
  invalid_jog: '点动方向无效，请松开后重新操作。',
  jog_expired: '点动输入已过期，请松开后重新操作。',
  jog_busy: '请先等机器人停止，再开始点动。',
  invalid_move: '请检查移动目标，平移距离最多 1 米，转角最多 90°。',
  invalid_speed: '移动或转向速度超出机载范围，请重新设置。',
  move_done: '移动指令已完成',
  move_stopped: '移动已停止',
  move_stalled: '移动未达到目标，已停止继续行走。',
  move_timeout: '移动未达到目标，已停止继续行走。',
  move_deviation: '移动未达到目标，已停止继续行走。',
  odometry_unavailable: '里程计无有效反馈，请检查机载状态。',
  odometry_invalid: '里程计无有效反馈，请检查机载状态。',
  low_authority_lost: '机载控制权已变化，请现场核查。',
  gait_lost: '未能确认原厂步态就绪，已退出手动控制。',
  velocity_failed: '未确认运动服务已停止，请立即核查机器人。',
  stop_unconfirmed: '未确认运动服务已停止，请立即核查机器人。',
  mac_stop: '急停生效',
  vision_stop_emergency: '急停生效',
  locked: '机载控制已锁定。',
  not_found: '当前 PC2 版本不支持手动控制。',
  offline: '未连接到 PC2 控制接口。',
  invalid_mode: '请选择有效的控制模式。',
  joint_not_allowed: '当前模式下不能调节这个关节。',
  manual_unavailable: '当前 PC2 服务未开放手动控制。',
  invalid_calibration: '灵巧手标定数据无效。',
  invalid_preset: '机载服务未配置该起始姿态。',
  activation_unavailable: '请核对原厂运动模式和双臂控制权。',
  invalid_status: '关节状态无效，请核查机载版本和反馈。',
  invalid_ack: '机载回执与请求不一致，请确认机器人当前模式。'
};
const stopWarning = '未确认上肢 VLA 已停止，仍在续约关节控制。请核查机载状态。';
const modes = ['upper', 'mobile', 'full'];
const readableModes = [...modes, 'sport'];
const clientID = () => randomBytes(16).toString('hex');
const validID = n => Number.isSafeInteger(n) && n > 0;
const inSession = s => s.pending_mode != null || (s.mode !== 'off' && !s.switching);
const emergency = s => ['mac_stop', 'vision_stop_emergency'].includes(s.reason) || s.retake_reason === 'retake_emergency';
const explain = k => Object.hasOwn(explanations, k) ? explanations[k] : '机载反馈 · ' + k;
function check(condition, key = 'not_ready') {
  if (!condition) throw new Error(explain(key));
}

function validate(s, runtime) {
  check(s && s.runtime_id === runtime && validID(runtime) && validID(s.epoch) &&
    Number.isSafeInteger(s.sample) && s.sample >= 0 && (s.mode === 'off' || readableModes.includes(s.mode)) &&
    ['moving','locked','ready','mobile_ready','switching','low_level','hardware_known','low_active']
      .every(k => typeof s[k] === 'boolean') &&
    Number.isInteger(s.fsm) && typeof s.reason === 'string' && typeof s.authority === 'string' &&
    (s.pending_mode == null || (readableModes.includes(s.pending_mode) && s.switching && !s.ready)) &&
    (!s.vision_following || modes.includes(s.mode) || (s.mode === 'off' && s.authority === 'vision')) &&
    (!s.head_follow || (s.mode === 'mobile' && s.vision_following === true)) &&
    (s.finger_faults == null || (Array.isArray(s.finger_faults) &&
      s.finger_faults.every(id => Number.isInteger(id) && id >= 29 && id <= 40))) &&
    Array.isArray(s.joints) && s.joints.length === 41 &&
    s.joints.every((j, i) => j?.id === i && typeof j.label === 'string' && typeof j.writable === 'boolean' &&
      Number.isFinite(j.min_deg) && Number.isFinite(j.max_deg) && j.min_deg < j.max_deg &&
      (j.actual_deg == null || Number.isFinite(j.actual_deg)) &&
      (j.target_deg == null || Number.isFinite(j.target_deg)) &&
      (!j.writable || (Number.isFinite(j.actual_deg) && s.ready && !s.switching &&
        modes.includes(s.mode) && !s.vision_following && (s.mode === 'full' || i >= 15)))), 'invalid_status');
  return s;
}

function confirmation(s, mode) {
  if (mode === 'mobile' && !s.mobile_ready) return 'grounded';
  if (mode === 'full' || (mode === 'upper' && !s.low_level && s.fsm !== 501)) return 'suspended';
  return 'ordinary';
}

function speedFields(s, speed = {linear: .15, turn: 17}) {
  if (!s.speed_control) return {};
  check(Number.isFinite(speed?.linear) && Number.isFinite(speed.turn) &&
    speed.linear >= .06 && speed.linear <= Math.min(s.max_speed_m_s ?? .30, .30) &&
    speed.turn >= 7 && speed.turn <= Math.min(s.max_turn_deg_s ?? 35, 35), 'invalid_speed');
  return {speed_m_s: speed.linear, turn_deg_s: speed.turn};
}

function upperIssue(s) {
  if (!modes.includes(s.mode) || s.locked || s.switching || emergency(s)) return '请先接管支持上肢控制的模式。';
  if (s.vision_following || s.head_follow) return '请在头显暂停跟随后再启动 VLA。';
  // Legacy PC2 only supports an upper-body grant in mobile mode.
  const legacy = s.mode === 'mobile' && s.upper_supported == null && s.upper_ready == null;
  if (!s.vla_supported || (!legacy && s.upper_supported !== true)) return '请更新 PC2 服务以使用当前模式的上肢 VLA。';
  if (s.finger_faults?.length) return explain('finger_fault');
  if (s.finger_stop_supported == null) return '请先更新 PC2 控制服务和灵巧手驱动。';
  if (s.model_positioning) return explain('model_positioning');
  if (!s.ready || !s.hardware_known || (!legacy && s.upper_ready !== true)) return '请等待机载上肢控制就绪。';
  if (s.mode === 'mobile' && (!s.mobile_ready || s.waist_hold !== true)) return '请等待原厂步态和腰部三轴持位就绪。';
  if (s.mode === 'full' && (!s.low_level || !s.low_active)) return '请等待低层全身控制就绪。';
  if (!s.joints.slice(15).every(j => Number.isFinite(j.actual_deg))) return '请等待双臂和双手的完整反馈。';
  if (s.finger_stop_supported !== true) return explain('finger_stop_unavailable');
  // Deviation from the preset is a warning. The server checks each trajectory.
  return null;
}

function createManual(env) {
  const { transport, getState, patch, log } = env;
  let runtime = null, status = null, client = clientID(), ownedEpoch = null;
  let lastRenewal = -Infinity, renewedSample = 0, generation = 0, reading = false;
  let busy = false, message = '', jog = null, grant = null, releasing = null;
  let page, lastSnapshot, lastStatusStart = -Infinity;
  const owns = s => Boolean(s && transport.connected && s.runtime_id === runtime &&
    s.epoch === ownedEpoch && !s.locked && inSession(s));
  const identifiers = s => ({runtime_id: s.runtime_id, epoch: s.epoch, sample: s.sample, client});
  const publish = () => patch({manual: status, owns: owns(status), leaseActive: ownedEpoch != null, busy,
    jogging: !!jog, manualMessage: message, releasingVla: !!releasing});

  function blocked(action) {
    const state = getState();
    const verb = action.split('/').at(-1);
    if (['status','stop','estop'].includes(verb)) return false;
    if (state.awaitingStop || state.resuming) return true;
    if (verb === 'keepalive') return false;
    // A valid manual channel can still renew a hold during a delayed
    // telemetry poll. It must not authorize new motion on stale feedback.
    if (!state.status || state.error || state.status.simulation !== false ||
        Date.now() < state.statusAt || Date.now() - state.statusAt >= 900) return true;
    if (state.activating || state.posing) return true;
    const moving = ['move','jog','hold'].includes(verb);
    return Boolean((state.vlaBusy && !(moving && state.vla?.mobile)) || (!moving && (grant || releasing)));
  }

  function errorText(e) {
    if (e.status === 404) return explain('not_found');
    if ([401,403].includes(e.status)) return '机载 API 凭据无效，请重新连接。';
    const axis = status?.joints[e.data?.joint]?.label;
    const reason = e.data?.error || (Object.hasOwn(explanations, e.code) ? e.code : null);
    if (reason) return (axis ? axis + ' · ' : '') + explain(reason);
    return e.message || explain('offline');
  }

  async function readStatus(options) {
    return validate(await transport.request('GET', '/v1/manual/status', undefined, options), runtime);
  }
  async function send(action, body, options) {
    const expected = status?.mode;
    const ack = await transport.request('POST', '/v1/manual/' + action, body, options);
    check(ack?.accepted === true && ack.runtime_id === body.runtime_id &&
      validID(ack.epoch) && (['mode','retake'].includes(action) || ack.epoch === body.epoch) &&
      (!['jog','move'].includes(action) || ack.mode === 'mobile') &&
      (!['vla','hold','pose'].includes(action) || (modes.includes(ack.mode) && (!expected || ack.mode === expected))), 'invalid_ack');
    return ack;
  }

  function loseVla(reason) {
    const { vla, vlaBusy } = getState();
    if (vlaBusy && vla?.mobile && vla.phase !== 'stopping') {
      Promise.resolve(env.stopVla(reason)).catch(() => log(stopWarning, 'error'));
    }
    if (grant) void releaseVla();
  }

  function clearOwnership() {
    ownedEpoch = null;
    renewedSample = 0;
    lastRenewal = -Infinity;
  }

  function revoke() {
    ++generation;
    clearOwnership();
    busy = false;
    status = null;
    client = clientID();
    lastStatusStart = -Infinity;
    message = '';
    stopJog();
    loseVla('手动控制会话已结束。');
    publish();
  }

  function onDisconnect() {
    runtime = null;
    lastSnapshot = null;
    revoke();
  }

  // Only fresh, authenticated PC2 samples can extend a lease. No view or
  // inference lifecycle event ever renews movement or drops a joint hold.
  function onState(state) {
    if (page !== state.page) {
      page = state.page;
      stopJog();
    }
    if (jog && blocked('jog')) stopJog();
    const s = state.status;
    if (!transport.connected || !state.connected || !s || s === lastSnapshot) return;
    lastSnapshot = s;
    const current = validID(s.runtime_id) ? s.runtime_id : null;
    if (runtime !== current) {
      runtime = current;
      revoke();
    }
    if (s.locked && ownedEpoch != null) revoke();
    if (s.mode === 'manual' && s.ready && !s.locked && !s.simulation &&
        Number.isFinite(s.feedback_age_ms) && s.feedback_age_ms >= 0 &&
        s.feedback_age_ms < 150 && performance.now() - lastRenewal >= 190) {
      renew(s);
    }
  }

  function renew(s) {
    if (!transport.connected || !runtime || !ownedEpoch || s.runtime_id !== runtime ||
        s.epoch !== ownedEpoch || !validID(s.sample) || s.sample <= renewedSample || blocked('keepalive')) return;
    const body = identifiers(s);
    renewedSample = body.sample;
    lastRenewal = performance.now();
    void send('keepalive', body).catch(e => {
      if (client === body.client && ownedEpoch === body.epoch && renewedSample === body.sample && !busy) {
        message = errorText(e);
        publish();
      }
    });
  }

  function accept(s, started) {
    // A grant confirmation, jog read and regular poll may overlap. Ignore an
    // earlier GET completing after the newer one, including pre-grant feedback.
    if (started < lastStatusStart) return;
    lastStatusStart = started;
    const changed = status?.epoch !== s.epoch ||
      status?.finger_faults?.join(',') !== s.finger_faults?.join(',');
    if (!status && !message.includes('停止')) message = '';
    status = s;
    if (!owns(s)) clearOwnership();
    else if (!jog) renew(s); // Each successful jog already renews the lease.
    if (message === stopWarning && (!owns(s) || s.vla_enabled === false)) message = '';
    if (s.finger_faults?.length && !s.locked && !s.switching && s.mode !== 'off') {
      const names = s.finger_faults.map(id => s.joints[id].label + '（#' + id + '）').join('、');
      const warning = names + '跟踪异常，已隔离。' + (s.waist_hold ? '双臂和腰部继续持位。' : '') + '请检查手指和反馈。';
      if (changed) log(warning, 'warn');
      loseVla(warning);
    } else if (!owns(s) || upperIssue(s) || (grant?.confirmed && !s.vla_enabled)) {
      loseVla(upperIssue(s) || '上肢 VLA 控制权已变更。');
    }
    publish();
  }

  async function poll() {
    if (reading || busy || jog || !runtime || !transport.connected) return;
    const ticket = generation, start = performance.now();
    reading = true;
    try {
      const s = await readStatus();
      if (ticket === generation && !busy && !jog) accept(s, start);
    } catch (e) {
      if (ticket !== generation || start < lastStatusStart) return;
      // Preserve the epoch. The main status channel can bridge a slow poll.
      status = null;
      message = errorText(e);
      loseVla(message);
      publish();
    } finally {
      reading = false;
    }
  }


  function current(epoch, requireOwner = true) {
    const s = status;
    check(transport.connected && runtime && s?.runtime_id === runtime, 'offline');
    check(epoch === s.epoch, 'stale_epoch');
    check(!busy, 'controller_busy');
    if (requireOwner) {
      check(!s.locked && !emergency(s), 'locked');
      check(owns(s), 'manual_owned');
    }
    return s;
  }

  async function submit(action, s, fields) {
    check(!blocked(action) && !jog, 'controller_busy');
    check(!s.switching, 'switching');
    if (action !== 'retake') check(!s.locked && !emergency(s), 'locked');
    const body = {...identifiers(s), ...fields};
    if (action === 'retake') body.client = clientID();
    const ticket = ++generation;
    message = '';
    busy = true;
    publish();
    try {
      const ack = await send(action, body);
      check(ticket === generation, 'stale_epoch');
      if (action === 'mode' || action === 'retake') {
        clearOwnership();
        if (fields.mode !== 'off') {
          check((ack.pending_mode ?? ack.mode) === fields.mode &&
            (action !== 'retake' || ack.epoch !== s.epoch), 'invalid_ack');
          ownedEpoch = ack.epoch;
          client = body.client;
        }
      }
      return true;
    } catch (e) {
      if (ticket === generation) message = errorText(e);
      throw new Error(errorText(e));
    } finally {
      await delay(45);
      if (ticket === generation) {
        busy = false;
        publish();
        await poll();
      }
    }
  }

  function mode(requested, epoch, confirmed = 'ordinary') {
    stopJog();
    const s = current(epoch, false);
    check(!inSession(s) || owns(s), 'manual_owned');
    check(s.mode !== requested, 'invalid_mode');
    if (requested === 'off') return submit('mode', s, {mode:'off'});
    check(modes.includes(requested), 'invalid_mode');
    check(s.direct_modes && s.hardware_known && !s.moving);
    check(confirmation(s, requested) === confirmed,
      confirmation(s, requested) === 'grounded' ? 'ground_required' : 'support_required');
    const body = {mode:requested, direct:true, supported:confirmed !== 'ordinary'};
    if (confirmed === 'grounded') body.grounded = true;
    return submit('mode', s, body);
  }

  function claim(epoch) {
    const s = current(epoch, false), snap = getState().status;
    check(snap?.runtime_id === s.runtime_id && snap.epoch === epoch, 'stale_epoch');
    check(!snap.locked && !s.locked && !s.pending_mode && !s.switching && !inSession(s), 'manual_owned');
    check(s.hardware_known && !s.low_level && s.fsm === 501 && s.mobile_ready, 'gait_not_ready');
    check(s.vla_supported && s.direct_modes && !snap.vision_following && !snap.returning &&
      !snap.api_online && snap.mode === 'vision' && snap.ready && !snap.simulation &&
      snap.runtime_ready === false && !snap.fatal && !snap.restart_pending && !snap.activation_pending &&
      !s.low_active && !s.moving && s.standby_ready);
    // Dashboard shortcut may only claim an already running regular gait.
    return submit('mode', s, {mode:'mobile'});
  }

  function retake(requested, epoch) {
    const s = current(epoch, false);
    check(!emergency(s), 'retake_emergency');
    check(!jog && !s.moving && !s.switching && !s.model_positioning && !blocked('retake'), 'retake_busy');
    check(s.retake_available === true, s.retake_reason || 'retake_unsupported');
    if (requested === 'full') {
      // Never initiate low-level control through a retake.
      check(s.retake_mode === 'full' && s.mode === 'full' && !owns(s) && s.hardware_known &&
        s.low_level && s.low_active && !s.locked, 'retake_unsupported');
    } else {
      check(['upper','mobile'].includes(requested) && (s.retake_mode == null || s.retake_mode === requested),
        'retake_mode_required');
      check(s.hardware_known && confirmation(s, requested) === 'ordinary', 'retake_unstable');
    }
    return submit('retake', s, {mode:requested});
  }

  function pose(epoch) {
    const s = current(epoch);
    const issue = upperIssue(s);
    if (issue) throw new Error(issue);
    check(!s.moving && s.model_positioning === false && s.vla_enabled === false && !jog, 'controller_busy');
    check(getState().vla?.uses12000Pose === true, 'invalid_preset');
    return submit('pose', s, {preset:'checkpoint-12000'});
  }

  function hold(epoch = status?.epoch) {
    const s = current(epoch);
    check(s.model_positioning || (s.moving && !s.jogging));
    return submit('hold', s, {});
  }

  function joint(id, degrees, epoch) {
    const s = current(epoch);
    check(Number.isInteger(id) && s.joints[id]?.writable, 'joint_not_allowed');
    check(!s.finger_faults?.includes(id), 'finger_fault');
    check(!s.model_positioning && !s.vla_enabled && !s.vla_active, 'controller_busy');
    const j = s.joints[id];
    check(Number.isFinite(degrees) && degrees >= j.min_deg && degrees <= j.max_deg, 'angle_out_of_range');
    return submit('joint', s, {joint:id, angle_deg:degrees});
  }

  function move(distance, yaw, lateral = 0, speed, epoch) {
    const s = current(epoch);
    check(s.mode === 'mobile' && s.ready && s.mobile_ready && !s.moving && !s.model_positioning && !s.head_follow);
    check([distance, yaw, lateral].every(Number.isFinite) && Math.hypot(distance, lateral) <= 1 &&
      Math.abs(yaw) <= 90 && (distance || lateral || yaw) && (s.jog_supported || !lateral), 'invalid_move');
    const body = {distance_m:distance, yaw_deg:yaw, ...speedFields(s, speed)};
    if (s.jog_supported) body.lateral_m = lateral;
    return submit('move', s, body);
  }

  async function stop(epoch) {
    const s = current(epoch, false);
    check(inSession(s) && !s.locked, 'manual_inactive');
    // Prefer the owner-scoped exit whenever possible. Only an explicit
    // external stop or cancellation of a pending transition uses manual/stop.
    if (owns(s) && !s.pending_mode) return mode('off', epoch);
    stopJog();
    const ticket = ++generation;
    busy = true;
    publish();
    try {
      const ack = await transport.request('POST', '/v1/manual/stop', {});
      check(ticket === generation && ack?.accepted === true && ack.runtime_id === runtime, 'invalid_ack');
      clearOwnership();
      message = '';
      return true;
    } catch (e) {
      if (ticket === generation) message = errorText(e);
      throw new Error(errorText(e));
    } finally {
      if (ticket === generation) {
        busy = false;
        publish();
        await poll();
      }
    }
  }

  // One physical press has one renderer ID and one PC2 jog ID. Both input
  // and round-trip feedback have separate 190 ms deadlines. A keepalive
  // extends neither. Do not restart an expired press when input resumes.
  const retired = new Set();
  function retire(id) {
    retired.add(id);
    if (retired.size > 64) retired.delete(retired.values().next().value);
  }

  function stopJog() {
    const old = jog;
    if (!old) return;
    jog = null;
    retire(old.press);
    clearTimeout(old.timer);
    // Zero with the last issued identifiers can overtake a delayed start.
    // PC2 retires this exact jog_id even if no movement is yet visible.
    if (old.zero && transport.connected) {
      void send('jog', old.zero).catch(() => log('未确认点动停止，请核查机器人移动状态。', 'error'));
    }
    publish();
  }

  function canJog(s) {
    return ['dashboard','manual'].includes(getState().page) &&
      owns(s) && s.mode === 'mobile' && !s.head_follow && s.jog_supported && s.ready && s.mobile_ready &&
      s.hardware_known && !s.switching && !s.model_positioning && !blocked('jog');
  }

  function setJog(forward, left, turn, speed, epoch, press, time) {
    try {
      check(typeof press === 'string' && press.length > 0 && press.length <= 128 && !retired.has(press), 'jog_expired');
      check(Number.isSafeInteger(time) && Math.abs(Date.now() - time) < 190, 'jog_expired');
      check([forward, left, turn].every(n => [-1,0,1].includes(n)) && (forward || left || turn), 'invalid_jog');
      const s = current(epoch), now = performance.now();
      check(canJog(s), 'gait_not_ready');
      const window = env.getWindow();
      check(window && !window.isDestroyed() && window.isFocused(), 'jog_expired');
      const fresh = !jog;
      if (fresh) {
        check(!s.moving, 'jog_busy');
        const limits = speedFields(s, speed);
        ++generation;
        message = '';
        jog = {press, limits, deadline:now+190, last:0, zero:null};
      } else {
        check(jog.press === press && now < jog.inputDeadline && now < jog.deadline && time >= jog.last, 'jog_expired');
      }
      const active = jog;
      active.last = time;
      active.axes = {forward,left,turn};
      const ttl = Math.max(0, 190 - Math.max(0, Date.now() - time));
      active.inputDeadline = now + ttl;
      clearTimeout(active.timer);
      active.timer = setTimeout(() => {
        if (jog !== active) return;
        message = explain('jog_expired');
        stopJog();
      }, ttl);
      if (fresh) {
        publish();
        void runJog(active);
      }
      return true;
    } catch (e) {
      if (typeof press === 'string' && press.length <= 128) retire(press);
      if (jog?.press === press) stopJog();
      throw e;
    }
  }

  async function runJog(active) {
    let previous = 0, id = 0, fetching = false;
    try {
      while (jog === active) {
        const start = performance.now();
        check(start < active.inputDeadline && start < active.deadline, 'jog_expired');
        fetching = true;
        const s = await readStatus({timeout:active.deadline - start});
        fetching = false;
        if (jog !== active) return;
        check(performance.now() < active.deadline && s.sample >= previous, 'jog_expired');
        accept(s, start);
        if (jog !== active) return;
        check(canJog(s) && (id ? s.jogging === true : !s.moving), 'jog_expired');
        if (s.sample === previous) {
          await delay(15);
          continue;
        }
        previous = s.sample;
        id ||= s.sample;
        const fields = {...identifiers(s), jog_id:id};
        active.zero = {...fields, forward:0, left:0, turn:0};
        const now = performance.now();
        check(now < active.inputDeadline && now < active.deadline, 'jog_expired');
        active.deadline = now + 190;
        await send('jog', {...fields, ...active.axes, ...active.limits}, {timeout:190});
        if (jog === active) await delay(Math.max(0, start + 70 - performance.now()));
      }
    } catch (e) {
      if (jog !== active) return;
      message = errorText(e);
      if (fetching) {
        status = null;
        loseVla(message);
      }
      stopJog();
      void poll();
    }
  }


  function upperVlaIssue(expectedRuntime = runtime, epoch = status?.epoch) {
    if (!owns(status) || runtime !== expectedRuntime || status.epoch !== epoch) return '请先接管支持上肢控制的模式。';
    const issue = upperIssue(status);
    if (issue) return issue;
    if (busy) return '正在更新手动控制状态，请稍候。';
    if (grant || releasing || status.vla_enabled) return '请等待上一轮上肢 VLA 停止。';
    return null;
  }

  const sameSession = body => transport.connected && runtime === body.runtime_id &&
    client === body.client && ownedEpoch === body.epoch;

  async function authorizeVla(profile, expectedRuntime = runtime, epoch = status?.epoch) {
    const issue = upperVlaIssue(expectedRuntime, epoch);
    if (issue) throw new Error(issue);
    check(profile == null || profile === 'checkpoint-12000', 'invalid_preset');
    check(!getState().awaitingStop && !getState().resuming && !getState().posing, 'controller_busy');
    const body = identifiers(status);
    // Save the identity before the POST. A timeout or cancellation does not
    // tell us whether PC2 received this grant.
    const active = {body, confirmed:false};
    grant = active;
    try {
      await send('vla', {...body, enabled:true, ...(profile ? {profile} : {})});
      await delay(160);
      check(grant === active && sameSession(body), 'manual_inactive');
      const started = performance.now(), s = await readStatus();
      check(grant === active && sameSession(body) && owns(s) &&
        s.sample > body.sample && s.vla_enabled === true && !upperIssue(s), 'vla_not_ready');
      active.confirmed = true;
      accept(s, started);
      check(grant === active && sameSession(body) && owns(status) &&
        status.vla_enabled === true && !upperIssue(status), 'vla_not_ready');
    } catch (e) {
      if (grant === active) await releaseVla();
      throw new Error(errorText(e));
    }
  }

  async function revokeGrant(old, body) {
    for (let i = 0; i < 3; ++i) {
      if (i) {
        await delay(80);
        if (!sameSession(body)) return;
      }
      if (!transport.connected || runtime !== body.runtime_id) return;
      try {
        await send('vla', body);
        return;
      } catch {
        if (!sameSession(body)) return;
        // Before the enable acknowledgement, a negative status can predate
        // the grant. In that case require the targeted disable POST.
        if (old.confirmed) {
          try {
            const s = await readStatus();
            if (s.epoch !== body.epoch || !inSession(s) || s.locked || s.vla_enabled === false) return;
          } catch { /* retry only the same grant */ }
        }
      }
    }
    if (sameSession(body)) {
      message = stopWarning;
      log(stopWarning, 'error');
    }
  }

  function releaseVla() {
    if (!grant) return releasing ?? Promise.resolve();
    const old = grant;
    grant = null;
    const body = {...old.body, enabled:false};
    if (status?.runtime_id === body.runtime_id && status.epoch === body.epoch) {
      body.sample = Math.max(body.sample, status.sample);
    }
    // Do not stop the manual session or the base. A retry uses the original
    // sample so it can never revoke a later grant in this same epoch.
    releasing = revokeGrant(old, body).finally(() => {
      releasing = null;
      publish();
    });
    publish();
    return releasing;
  }

  const handlers = {
    'manual.refresh': poll,
    'manual.mode': mode,
    'manual.claim': claim,
    'manual.retake': retake,
    'manual.pose': pose,
    'manual.hold': hold,
    'manual.joint': joint,
    'manual.move': move,
    'manual.jog': setJog,
    'manual.stopJog': stopJog,
    'manual.stop': stop
  };
  return {handlers, blocked, onState, onDisconnect, poll, revoke, stopJog,
    upperVlaIssue, authorizeVla, releaseVla, dispose:onDisconnect};
}

module.exports = {createManual, upperIssue};
