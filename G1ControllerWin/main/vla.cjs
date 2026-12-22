'use strict';

const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { createHash, randomUUID } = require('node:crypto');
const { spawn } = require('node:child_process');
const { isMainThread, Worker, parentPort, workerData } = require('node:worker_threads');

const modelRoot = path.join(os.homedir(), '.local', 'share', 'g1-stage-c');
const python = path.join(modelRoot, 'venv', 'Scripts', 'python.exe');
const profile12000 = 'checkpoint-12000';
const tokenHash = 'a5d85b6dcc535e6b93115a9ef287e6132fdbf30270da6218194ba742261173c7';
const tokenFile = path.join(modelRoot, 'language', 'tokenizer.json');
const invalidTokenFile = '分词器与 N1.7 模型不匹配，请检查 tokenizer.json。';
const isID = value => Number.isSafeInteger(value) && value > 0;
const nonNegative = value => Number.isFinite(value) && value >= 0;
const modelPath = task => task.target === 'robot' ? task.robotPath : task.localPath;
const onControlPage = state => ['dashboard', 'manual'].includes(state.page);
const hasControl = text => /[\p{Cc}\p{Cf}\p{Cs}]/u.test(text);

function requireValid(ok, message) {
  if (!ok) throw new Error(message);
}

function instructionText(value) {
  requireValid(typeof value === 'string' && !hasControl(value.replaceAll('\n', '')),
    '模型指令只允许换行，请删除其他控制字符。');
  const text = value.trim();
  requireValid(Buffer.byteLength(text) <= 512, '模型指令超过 512 字节，请缩短后重试。');
  requireValid(!text.includes('<|') && !text.includes('|>'), '模型指令包含保留的模板标记。');
  return text;
}

function validateTask(input) {
  requireValid(typeof input?.id === 'string' &&
    /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i.test(input.id) &&
    ['left', 'right'].includes(input.side) && ['local', 'robot'].includes(input.target), '任务配置无效。');
  const { id, side, target } = input;
  const name = typeof input.name === 'string' ? input.name.trim() : '';
  requireValid(name && !hasControl(input.name) && Buffer.byteLength(name) <= 192 && [...name].length <= 48,
    '请填写 48 个字以内的任务名称，不能包含换行或控制字符。');
  const localPath = typeof input.localPath === 'string' ? input.localPath.trim() : '';
  const robotPath = typeof input.robotPath === 'string' ? input.robotPath.trim() : '';
  if (target === 'local' || localPath) {
    requireValid(/^(?:[a-z]:[\\/]|~[\\/]|\\\\[^\\?.]+\\[^\\]+)/i.test(localPath) &&
      !hasControl(localPath) && Buffer.byteLength(localPath) <= 2048,
    '请填写 Windows 模型目录的绝对路径或以 ~/ 开头的路径，最多 2048 字节。');
  }
  if (target === 'robot' || robotPath) {
    requireValid(/^~?\//.test(robotPath) && !hasControl(robotPath) && Buffer.byteLength(robotPath) <= 2048,
      '请填写以 / 或 ~/ 开头的 PC2 模型目录，最多 2048 字节。');
  }
  return { id, name, side, target, localPath, robotPath, instruction: instructionText(input.instruction) };
}

function defaultCatalog() {
  const installed = fs.existsSync(python) && fs.existsSync(path.join(modelRoot, 'windows-right', 'stage_c.pt'));
  const tasks = ['left', 'right'].map(side => ({
    id: randomUUID(), name: side === 'left' ? '左手抓放' : '右手抓放', side,
    target: installed ? 'local' : 'robot', localPath: '~/.local/share/g1-stage-c/windows-' + side,
    robotPath: '~/.local/share/g1-stage-c/jetson-current/' + side, instruction: ''
  }));
  // PC2 presets describe paths, not proof that the model is installed. The
  // executable must confirm its profile, side and instruction before dispatch.
  const presets = tasks.map(task => ({
    ...task, id: randomUUID(), name: '12000 · ' + task.name.slice(0, 2) + '可乐放白盘',
    target: 'robot', robotPath: '~/.local/share/g1-stage-c/checkpoint-12000/' + task.side,
    instruction: 'pick up the coca cola bottle with your ' + task.side + ' hand and place it on the white plate'
  }));
  return { tasks: tasks.concat(presets), selectedID: tasks[1].id };
}

function readCatalog(file) {
  try {
    const data = JSON.parse(fs.readFileSync(file, 'utf8'));
    const tasks = data.tasks.map(validateTask);
    const ids = new Set(tasks.map(t => t.id));
    if (ids.size === tasks.length) return { tasks, selectedID: ids.has(data.selectedID) ? data.selectedID : null };
  } catch (error) {
    if (error.code === 'ENOENT') return defaultCatalog();
    // Never silently substitute a different model after a read failure.
  }
  return { tasks: [], selectedID: null, issue: '任务配置文件无效，未自动选择任何模型。' };
}

// The pinned Qwen3-VL byte-level BPE is shared by local and PC2 models.
// Loading its vocabulary and merge table must not delay the manual heartbeat.
function loadTokenizer() {
  let bytes;
  try {
    const file = fs.statSync(tokenFile);
    if (!file.isFile() || file.size > 8 * 1024 * 1024) throw new Error();
    bytes = fs.readFileSync(tokenFile);
  } catch {
    throw new Error('自定义指令需要 %USERPROFILE%\\.local\\share\\g1-stage-c\\language\\tokenizer.json。');
  }
  requireValid(createHash('sha256').update(bytes).digest('hex') === tokenHash, invalidTokenFile);
  const { model: { vocab, merges }, added_tokens } = JSON.parse(bytes);
  let extra = 256;
  const table = Array.from({ length: 256 }, (_, i) => {
    const literal = (i >= 33 && i <= 126) || (i >= 161 && i <= 172) || i >= 174;
    return vocab[String.fromCodePoint(literal ? i : extra++)];
  });
  const pair = (a, b) => a * 262144 + b;
  const rules = new Map();
  merges.forEach((rule, rank) => {
    const [left, right] = rule.split(' ');
    rules.set(pair(vocab[left], vocab[right]), { rank, result: vocab[left + right] });
  });
  const split = /'s|'t|'re|'ve|'m|'ll|'d|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+/giu;
  return text => {
    const normalized = text.normalize('NFC');
    requireValid(!added_tokens.some(t => normalized.includes(t.content)), '模型指令包含保留的模板标记。');
    const tokens = [];
    const pieces = normalized.match(split) || [];
    requireValid(pieces.join('') === normalized, invalidTokenFile);
    for (const piece of pieces) {
      const word = Array.from(Buffer.from(piece), byte => table[byte]);
      while (word.length > 1) {
        let best, index;
        for (let i = 1; i < word.length; i++) {
          const rule = rules.get(pair(word[i - 1], word[i]));
          if (rule && (!best || rule.rank < best.rank)) {
            best = rule;
            index = i - 1;
          }
        }
        if (!best) break;
        word.splice(index, 2, best.result);
      }
      tokens.push(...word);
    }
    requireValid(tokens.length && tokens.every(t => Number.isInteger(t) && t >= 0 && t < 151643), invalidTokenFile);
    requireValid(tokens.length <= 128, '模型指令超过 128 个词元，请缩短后重试。');
    const ids = [151644, 872, 198, 151652, ...Array(64).fill(151655), 151653, ...tokens, 151645, 198];
    const encoded = Buffer.from(JSON.stringify({ text, ids })).toString('base64');
    requireValid(encoded.length <= 3200, '模型指令编码过长，请缩短后重试。');
    return { count: tokens.length, encoded };
  };
}

if (!isMainThread && workerData?.g1Tokenizer) {
  let encode;
  parentPort.on('message', ({ id, text }) => {
    try {
      encode ??= loadTokenizer();
      parentPort.postMessage({ id, ...encode(text) });
    } catch (error) {
      parentPort.postMessage({ id, error: error.message });
    }
  });
}

function createEncoder() {
  let worker, sequence = 0;
  const pending = new Map();
  function reset() {
    worker = null;
    for (const { reject } of pending.values()) reject(new Error('分词服务已停止。'));
    pending.clear();
  }
  return {
    async encode(value) {
      const text = instructionText(value);
      if (!text) return { count: 0, encoded: '' };
      if (!worker) {
        const current = new Worker(__filename, { workerData: { g1Tokenizer: true } });
        worker = current;
        current.on('message', result => {
          const job = pending.get(result.id);
          pending.delete(result.id);
          if (!job) return;
          if (result.error) job.reject(new Error(result.error));
          else job.resolve(result);
        });
        current.on('error', () => { if (worker === current) reset(); });
        current.on('exit', () => { if (worker === current) reset(); });
        current.unref();
      }
      return new Promise((resolve, reject) => {
        const id = ++sequence;
        pending.set(id, { resolve, reject });
        worker.postMessage({ id, text });
      });
    },
    dispose() { worker?.terminate(); reset(); }
  };
}

function armLabel(name) {
  const labels = { shoulder_pitch: '肩俯仰', shoulder_roll: '肩侧摆', shoulder_yaw: '肩旋转',
    elbow: '肘关节', wrist_roll: '腕滚转', wrist_pitch: '腕俯仰', wrist_yaw: '腕偏航' };
  const match = /^(left|right)_([a-z_]+)_joint$/.exec(name);
  return match && Object.hasOwn(labels, match[2]) ? (match[1] === 'left' ? '左' : '右') + labels[match[2]] : '双臂';
}

function statusIssue(s, mobile, ageMS) {
  if (!s) return '请先连接机器人并等待实时状态。';
  if (s.simulation !== false) return '请连接实机控制服务。';
  if (s.locked !== false || s.fatal || s.restart_pending) return '机载端已停止接收动作或正在重启。';
  if (s.vision_following !== false || (s.returning ?? s.reason === 'vision_return')) return '头显跟随或回位中，暂不能交接控制。';
  if (s.moving || s.reason === 'api_move') return '双臂正在摆位，请等待结束。';
  if (s.api_online !== false) return '正在接收 API 目标。';
  if (s.activation_pending) return '正在启用双臂控制器。';
  if (!mobile && s.runtime_ready === false) return '请先启用双臂控制器。';
  if (!nonNegative(ageMS) || ageMS >= 900 || !isID(s.runtime_id) || !isID(s.epoch) || !isID(s.sample) ||
      s.ready !== true || !Array.isArray(s.q) || s.q.length !== 14 || !s.q.every(Number.isFinite) ||
      !nonNegative(s.feedback_age_ms) || s.feedback_age_ms >= 150) return '关节反馈或机载状态已过期，等待刷新。';
  if (mobile) return s.mode === 'manual' && s.active === true ? '' : '请先接管「移动 + 上肢」。';
  if (s.mode === 'manual' || s.runtime_ready !== true || s.active !== true) return '双臂控制器尚未就绪。';
  if (s.model_reset_pending || s.reason === 'hand_reset_timeout') return '双手复位未完成，请检查双手并重新摆位。';
  const details = [];
  if (nonNegative(s.hold_error_limit_rad) && s.hold_error_rad > s.hold_error_limit_rad) {
    details.push(armLabel(s.hold_error_joint) + '偏差 ' + s.hold_error_rad.toFixed(4) +
      ' rad，上限 ' + s.hold_error_limit_rad.toFixed(4) + ' rad。');
  }
  if (nonNegative(s.hold_speed_limit_rad_s) && s.hold_speed_rad_s > s.hold_speed_limit_rad_s) {
    details.push(armLabel(s.hold_speed_joint) + '速度 ' + s.hold_speed_rad_s.toFixed(4) +
      ' rad/s，上限 ' + s.hold_speed_limit_rad_s.toFixed(4) + ' rad/s。');
  }
  if (details.length) return '持位未通过。' + details.join('');
  if (s.hold_confirmed !== true) return '等待双臂持位确认。';
  if (s.api_available !== true || !['vision', 'api'].includes(s.mode)) return '机载端暂未允许 API 接管。';
  return '';
}

const failures = {
  inference_dependencies_missing: '缺少推理依赖，请按 inference/README.md 安装 PyTorch、NumPy、OpenCV 和 Pillow。',
  cuda_unavailable: 'CUDA 不可用，请检查显卡驱动与 PyTorch 版本。',
  model_load_failed: '无法加载模型，请检查导出文件、推理设备和内存。',
  model_warmup_failed: '模型预热失败，请检查模型格式和推理设备。',
  vla_disabled: '上肢 VLA 授权已撤销，请检查手动控制状态。',
  vla_not_enabled: '上肢 VLA 尚未获授权。',
  vla_not_authorized: '上肢 VLA 授权已变更，请核对手动会话。',
  vla_profile_mismatch: '模型与本次授权不匹配，请核对模型目录。',
  finger_fault: '检测到手指跟踪异常，已暂停 VLA。请检查被隔离的手指。',
  invalid_finger: '手指目标超出标定范围，请检查手指标定与模型输出。',
  locked: '机载端已停止接收动作。',
  stale_epoch: '机载控制权已变更。',
  stale_runtime: '机载服务已变更。',
  inference_busy: 'PC2 已有推理任务在运行，请等待该任务结束。',
  insufficient_memory: 'PC2 启动模型需要至少 8 GiB 可用内存。',
  supervisor_unavailable: '无法建立机载推理进程的断线保护，请检查 SSH 连接和机载启动程序。',
  invalid_model_path: '模型目录无效，请在「VLA 任务」中填写绝对路径或以 ~/ 开头的路径。',
  invalid_instruction: '模型指令编码无效，请检查指令内容和分词器。',
  instruction_table_unavailable: '当前推理设备缺少与模型匹配的语言词向量表，请先安装语言资源。',
  instruction_incompatible: '此模型不支持自定义指令，请改用兼容的 N1.7 模型，或留空使用默认指令。',
  model_unavailable: '无法读取模型的 manifest.json 或 stage_c.pt，请检查目录及权限。',
  model_incompatible: '模型与推理设备或格式不匹配，请检查导出版本。',
  model_side_mismatch: '模型与所选左右手不一致，请检查模型目录。',
  model_stats_invalid: '模型统计参数 n17_stats.json 无效，请核对模型导出文件。',
  dispatch_failed: '执行器未接收指令，请重新启动模型。',
  invalid_dispatch: '执行器未接收指令，请重新启动模型。',
  invalid_expectation: '模型启动参数不匹配，请检查两端的执行器版本。',
  invalid_arguments: '模型启动参数不匹配，请检查两端的执行器版本。',
  initialization_failed: '模型初始化失败，请检查部署文件和推理环境。',
  inference_failed: '模型推理失败，请核对设备状态和执行器日志。',
  invalid_ack: '机载端未确认接收目标。',
  request_failed: '请求机载接口失败，请检查连接。',
  invalid_observation: '机载观测数据无效。',
  model_reset_pending: '双手复位尚未完成，请确认手指无阻挡后重新摆位。',
  horizon_elapsed: '此预测已过期，未执行该动作。',
  stale_sample: '模型观测已过期。',
  hand_feedback_expired: '灵巧手反馈已过期。',
  camera_unavailable: '模型所需的相机尚未就绪。',
  camera_unsynchronized: '未取得同步的头部和双腕图像，请核对三路相机。',
  camera_sync_failed: '未取得同步的头部和双腕图像，请核对三路相机。',
  wrist_camera_unavailable: '请检查两路手腕相机。',
  camera_pair_mismatch: '前向相机内外参不匹配或文件已改变，请重新导入同一组标定。',
  invalid_camera_intrinsics: '前向相机内参无效，请检查 1920 × 1080 鱼眼参数及 USB 端口。',
  invalid_camera_extrinsics: '前向相机外参无效，请检查相机到 torso_link 的变换矩阵和单位。',
  invalid_camera_calibration: '无法读取前向相机标定，请重新导入或恢复默认。'
};

function explain(row, mobile) {
  const code = String(row.error || '').split(' ')[0];
  if (code === 'api_unavailable') return mobile ? '请检查手动会话和腰部持位。' : '机载端拒绝 API 接管，请复核双臂持位和控制权。';
  if (code === 'target_too_far') {
    if (Number.isFinite(row.selected_delta_rad) && nonNegative(row.limit_rad)) {
      const step = Number.isInteger(row.step) && row.step >= 0 && row.step < 16 ? '第' + (row.step + 1) + '步' : '待执行目标';
      return step + armLabel(row.selected_joint) + '偏差 ' + Math.abs(row.selected_delta_rad).toFixed(4) +
        ' rad，超过上限 ' + row.limit_rad.toFixed(4) + ' rad。';
    }
    if (nonNegative(row.first_step_rad) && nonNegative(row.first_step_limit_rad)) {
      return '模型首步偏差 ' + row.first_step_rad.toFixed(4) + ' rad，超过上限 ' + row.first_step_limit_rad.toFixed(4) + ' rad。';
    }
    return '待执行的双臂目标偏差过大，请核对当前姿态和目标。';
  }
  if (Object.hasOwn(failures, code)) return failures[code];
  return /^[a-z_]{1,48}$/.test(code) ? '模型执行失败（' + code + '）。' : '模型执行失败，请查看 VLA 日志。';
}

function streamLines(stream, receive) {
  let buffer = '';
  stream.setEncoding('utf8');
  stream.on('data', chunk => {
    for (;;) {
      const i = chunk.indexOf('\n');
      if (buffer !== null) {
        buffer += i < 0 ? chunk : chunk.slice(0, i);
        if (buffer.length > 4096) buffer = null;
      }
      if (i < 0) break;
      if (buffer !== '') receive(buffer === null ? 'log_record_too_long' : buffer.replace(/\r$/, ''));
      buffer = '';
      chunk = chunk.slice(i + 1);
    }
  });
  stream.on('end', () => { if (buffer) receive(buffer); });
}

function createVla(env) {
  const file = path.join(env.userData, 'vla-tasks.json');
  const logDir = path.join(env.userData, 'VLA Logs');
  const encoder = createEncoder();
  const timing = { inferenceMS: null, roundMS: null, observationMS: null, expired: false };
  let v = { phase: 'idle', mobile: false, prompt: '', issue: '', warning: '', logCount: 0, lastLog: '', logDir,
    ...timing, ...readCatalog(file) };
  let launch = null, detected = null, saving = false;
  let logs = [], logQueue = Promise.resolve(), logFailure = false;
  const selected = () => v.tasks.find(t => t.id === v.selectedID);
  const matches = (s, request) => s?.runtime_id === request.runtime && s?.epoch === request.epoch &&
    (s?.mode === 'manual') === request.mobile;
  const valid = request => request === launch && v.phase !== 'stopping';

  function launchIssue(state, checkGrant = true) {
    if (saving) return '正在保存任务。';
    const task = selected();
    if (!task) return '请先在「VLA 任务」中添加并选择任务。';
    if (!state.connected || !state.status || state.error) return '请先连接机器人并等待实时状态。';
    if (state.awaitingStop || state.resuming) return '请等待急停状态更新。';
    if (state.activating || state.posing) return '请等待控制器启动或摆位完成。';
    const s = state.status;
    const mobile = s.mode === 'manual';
    if (!onControlPage(state) || (state.page === 'manual' && !mobile)) return '请在概览操作，或先接管「移动 + 上肢」。';
    if (launch && (!matches(s, launch) || task !== launch.task)) return '控制会话或任务已变更，请重新启动。';
    if (task.target === 'local' && state.cameras?.settings?.front?.error) return state.cameras.settings.front.error;
    const issue = statusIssue(s, mobile, Date.now() - state.statusAt);
    if (issue) return issue;
    if (mobile && checkGrant) {
      if (!state.owns || !env.manual) return '请先接管「移动 + 上肢」。';
      return env.manual.mobileVlaIssue(s.runtime_id, s.epoch) || '';
    }
    return '';
  }

  function publish(changes = {}) {
    const state = env.getState();
    const task = selected();
    const s = state.status;
    const issue = launchIssue(state);
    const uses12000Pose = Boolean(task && (modelPath(task).includes(profile12000) ||
      (detected?.task === task && detected.runtime === s?.runtime_id)));
    const phase = changes.phase || v.phase;
    const next = { ...v, ...changes, launchIssue: issue, uses12000Pose,
      canSend: phase === 'ready' && !issue,
      compareMobileStartPose: ['idle', 'checking', 'loading', 'ready'].includes(phase) };
    if (state.vla && !Object.keys(next).some(key => next[key] !== v[key]) && state.vla.selectedID === v.selectedID) return;
    v = next;
    env.patch({ vla: v });
  }

  async function saveCatalog(tasks, selectedID) {
    requireValid(!launch && !saving, '请等待 VLA 停止或任务保存完成。');
    saving = true;
    publish();
    const temp = file + '.' + randomUUID() + '.tmp';
    try {
      await fs.promises.mkdir(env.userData, { recursive: true });
      await fs.promises.writeFile(temp, JSON.stringify({ tasks, selectedID }, null, 2), { flag: 'wx', mode: 0o600 });
      await fs.promises.rename(temp, file);
      saving = false;
      v = { ...v, tasks, selectedID };
      publish({ ...timing, issue: '', warning: '' });
    } finally {
      saving = false;
      await fs.promises.unlink(temp).catch(() => {});
      publish();
    }
  }

  function queueLogs(action) {
    const operation = logQueue.then(action);
    logQueue = operation.catch(() => {
      if (!logFailure) env.log('无法写入 VLA 日志目录，请检查磁盘空间和权限。', 'error');
      logFailure = true;
    });
    return operation;
  }

  function logLine(source, line) {
    const now = Date.now();
    const elapsed = logs.length ? ' +' + ((now - logs[0].time) / 1000).toFixed(2) + 's' : '';
    const local = new Date(now - new Date(now).getTimezoneOffset() * 60000);
    const stamp = local.toISOString().slice(0, -1).replace('T', ' ');
    const day = stamp.slice(0, 10).replaceAll('-', '');
    const text = stamp + elapsed + ' [' + source + '] ' + line;
    logs.unshift({ time: now, text });
    if (logs.length > 800) logs.pop();
    publish({ lastLog: text, logCount: logs.length });
    void queueLogs(async () => {
      await fs.promises.mkdir(logDir, { recursive: true });
      await fs.promises.appendFile(path.join(logDir, 'vla-' + day + '.log'), text + '\n');
    });
  }

  async function clearLogs(days = null) {
    requireValid(days === null || isID(days), '请选择日志保留天数。');
    const cutoff = Date.now() - (days || 0) * 86400000;
    logs = logs.filter(row => row.time > cutoff);
    publish({ lastLog: logs[0]?.text || '', logCount: logs.length });
    return queueLogs(async () => {
      let removed = 0;
      await fs.promises.mkdir(logDir, { recursive: true });
      for (const entry of await fs.promises.readdir(logDir, { withFileTypes: true })) {
        if (!entry.isFile() || !/^vla-\d{8}\.log$/.test(entry.name)) continue;
        const name = path.join(logDir, entry.name);
        if (days !== null && (await fs.promises.stat(name)).mtimeMs > cutoff) continue;
        await fs.promises.unlink(name);
        removed++;
      }
      env.log('已删除 ' + removed + ' 个 VLA 日志文件。');
      return removed;
    });
  }

  function exit(request, reason = '') {
    if (request !== launch) return;
    request.processRunning = false;
    clearTimeout(request.stopTimer);
    if (v.phase !== 'stopping') {
      const message = reason || (v.phase === 'executing' ? '模型进程已退出，已停止发送动作。' :
        '模型进程已退出，未发送动作。请检查模型路径和执行器版本。');
      stop(message);
    } else {
      finish(request);
    }
  }

  function finish(request) {
    if (launch !== request || request.processRunning || !request.released) return;
    launch = null;
    publish({ phase: 'idle', mobile: false, prompt: '' });
    request.resolve();
  }

  function stopProcess(request) {
    if (request !== launch || !request.processRunning) return;
    if (request.child) {
      request.child.stdin.destroy();
      if (request.child.exitCode === null) request.child.kill();
    } else if (!env.transport.connected) {
      request.processRunning = false;
      return;
    } else {
      env.transport.command('N17-STOP');
    }
    // Keep ownership of this process until close/STOP. In particular, a
    // delayed STOP acknowledgement cannot terminate the next model.
    request.stopTimer = setTimeout(() => {
      if (launch !== request || !request.processRunning) return;
      publish({ warning: '尚未收到 VLA 停止确认，正在重试。' });
      stopProcess(request);
      finish(request);
    }, 3000);
    request.stopTimer.unref();
  }

  function stop(reason = '') {
    const request = launch;
    if (!request || v.phase === 'stopping') return request?.done ?? Promise.resolve();
    publish({ phase: 'stopping', ...(reason ? { issue: reason } : {}) });
    if (reason) env.log(reason, 'warn');
    // Revoke only the grant identified by our dispatch. Never release the
    // operator's lease, change the gait or stop the manual heartbeat.
    const revoke = request.mobile && request.grantRequested ? env.manual.releaseVla() : Promise.resolve();
    stopProcess(request);
    Promise.resolve(revoke).catch(() => {
      const warning = '未确认机载端撤销上肢 VLA 授权，请检查手动控制状态。';
      publish({ warning });
      env.log(warning, 'error');
    }).finally(() => {
      request.released = true;
      finish(request);
    });
    return request.done;
  }

  function receive(request, raw) {
    if (request !== launch || typeof raw !== 'string') return;
    const source = request.task.target;
    let line = raw;
    for (const secret of [request.token, env.transport.token]) {
      if (secret) line = line.replaceAll(secret, '[凭据]');
    }
    logLine(source, line);
    if (!valid(request) || !line.startsWith('{')) return;
    let row;
    try { row = JSON.parse(line); } catch { return; }
    if (nonNegative(row.model_ms) && nonNegative(row.cycle_ms)) {
      const expired = row.event === 'expired_prediction_discarded';
      publish({ inferenceMS: row.model_ms, roundMS: row.cycle_ms, expired,
        observationMS: nonNegative(row.age_ms) ? row.age_ms : null,
        warning: expired ? '已跳过过期预测，继续取样。' : '' });
    }
    if (row.accepted === false) {
      const prefix = source === 'robot' ? '机载' : '本机';
      return void stop(prefix + ' VLA · ' + explain(row, request.mobile));
    }
    if (row.mode !== 'ready' || v.phase !== 'loading') return;
    const task = request.task;
    if (row.side !== task.side || row.epoch !== request.epoch || row.runtime_id !== request.runtime) {
      return void stop('模型就绪回执与本次任务或控制会话不一致。');
    }
    if (task.instruction ? row.instruction_active !== true || row.prompt !== task.instruction :
        row.instruction_active != null && row.instruction_active !== false) {
      return void stop('执行器未确认所选指令，已取消启动。请检查执行器版本和语言资源。');
    }
    if ((row.control_profile != null && row.control_profile !== profile12000) ||
        (modelPath(task).includes(profile12000) && row.control_profile !== profile12000)) {
      return void stop('执行器未确认三相机模型，请检查模型目录和执行器版本。');
    }
    request.profile = row.control_profile ?? null;
    detected = request.profile === profile12000 ? { task, runtime: request.runtime } : null;
    publish({ phase: 'ready', prompt: typeof row.prompt === 'string' ? row.prompt : '' });
    env.log('VLA · 「' + task.name + '」已就绪，等待发指令。');
  }

  function onTunnel(topic, payload) {
    const request = launch;
    if (!request?.processRunning || request.task.target !== 'robot') return;
    if (topic === 'n17-log') return receive(request, payload);
    if (topic !== 'n17-process') return;
    if (payload === 'stopped') return exit(request);
    if (payload !== 'left' && payload !== 'right') return exit(request, '机载 VLA 启动失败，请核对机载部署。');
    if (payload !== request.task.side) stop('机载执行器启动了错误的任务。');
  }

  function spawnLocal(request, encoded, calibration) {
    const { task, epoch, runtime, token } = request;
    const port = env.transport.port;
    requireValid(isID(port) && port <= 65535 && calibration?.directory && calibration.report?.id,
      '请检查连接和头部广角相机标定。');
    const model = /^~[\\/]/.test(task.localPath) ? path.join(os.homedir(), task.localPath.slice(2)) : task.localPath;
    const base = require('electron').app.isPackaged ? process.resourcesPath : path.join(__dirname, '..');
    const cli = path.join(base, 'inference', 'g1_stage_c.py');
    const args = ['-I', '-u', '-X', 'utf8', cli, '--model', model, '--port', String(port),
      '--samples', '1000000', '--prepare', '--expected-side', task.side,
      '--expected-epoch', String(epoch), '--expected-runtime', String(runtime),
      '--camera-calibration', calibration.directory, '--camera-id', calibration.report.id];
    for (const side of ['left', 'right']) {
      try {
        const wrist = env.cameras.calibration(side);
        args.push('--' + side + '-calibration', wrist.directory, '--' + side + '-camera-id', wrist.report.id);
      } catch {
        // A missing wrist calibration must fail a three-view model without
        // preventing a single-view model from using the head camera.
        args.push('--' + side + '-camera-id', 'invalid');
      }
    }
    if (encoded) args.push('--instruction-b64', encoded);
    const child = spawn(python, args, { cwd: path.dirname(cli), shell: false, windowsHide: true,
      stdio: ['pipe', 'pipe', 'pipe'] });
    request.child = child;
    request.processRunning = true;
    const fail = () => {
      if (valid(request)) stop('本机推理进程启动或通信失败，请检查 g1-stage-c 虚拟环境和执行器。');
    };
    child.on('error', fail);
    child.stdin.on('error', fail);
    child.stdout.on('error', fail);
    child.stderr.on('error', fail);
    streamLines(child.stdout, line => receive(request, line));
    streamLines(child.stderr, line => receive(request, 'stderr: ' + line));
    child.once('close', () => exit(request));
    // No API token on disk, in the process arguments or in the environment.
    child.stdin.write(token + '\n');
  }

  async function check(request) {
    const start = performance.now();
    const s = await env.transport.request('GET', '/v1/status', null, { sample: true });
    if (!valid(request)) return false;
    requireValid(matches(s, request), '控制权或服务已改变，请重新启动模型。');
    const issue = statusIssue(s, request.mobile, performance.now() - start) || launchIssue(env.getState());
    requireValid(!issue, issue);
    return true;
  }

  async function start() {
    requireValid(!launch, '请等待上一轮模型进程退出。');
    const state = env.getState();
    const issue = launchIssue(state);
    requireValid(!issue, issue);
    const task = selected();
    const s = state.status;
    const request = { task, epoch: s.epoch, runtime: s.runtime_id, mobile: s.mode === 'manual',
      args: [task.side, s.epoch, s.runtime_id].join(' '), processRunning: false };
    request.done = new Promise(resolve => { request.resolve = resolve; });
    launch = request;
    publish({ ...timing, phase: 'checking', mobile: request.mobile, prompt: '', issue: '', warning: '' });
    try {
      const { encoded } = await encoder.encode(task.instruction);
      if (!valid(request)) return;
      let calibration;
      if (task.target === 'local') {
        await fs.promises.access(python).catch(() => {
          throw new Error('请先安装本机推理环境 %USERPROFILE%\\.local\\share\\g1-stage-c\\venv。');
        });
        if (!valid(request)) return;
        calibration = env.cameras.calibration('front');
        request.token = await env.transport.apiToken();
        requireValid(typeof request.token === 'string' && /^[a-zA-Z0-9._~+/-]{32,128}={0,2}$/.test(request.token),
          '未能获取有效的 API 凭据。');
      }
      if (!valid(request) || !(await check(request)) || !valid(request)) return;
      if (task.target === 'robot') {
        const dir = Buffer.from(task.robotPath).toString('base64');
        request.processRunning = env.transport.command('N17-PREPARE ' + request.args + ' ' + dir + (encoded ? ' ' + encoded : ''));
        requireValid(request.processRunning, '无法启动机载 VLA，请检查 SSH 连接。');
      } else {
        spawnLocal(request, encoded, calibration);
      }
      publish({ phase: 'loading' });
      env.log((task.target === 'robot' ? '机载' : '本机') + ' VLA · 正在加载「' + task.name + '」。');
    } catch (error) {
      if (valid(request)) stop(error.message || '无法启动模型。');
    }
  }

  async function send() {
    const request = launch;
    requireValid(request && v.phase === 'ready' && request.processRunning, '请先启动模型并等待就绪。');
    const issue = launchIssue(env.getState());
    requireValid(!issue, issue);
    publish({ phase: 'sending' });
    try {
      if (!(await check(request)) || !valid(request)) return;
      if (request.mobile) {
        request.grantRequested = true;
        await env.manual.authorizeVla(request.profile, request.runtime, request.epoch);
        if (!valid(request)) return;
        const state = env.getState(), m = state.manual;
        requireValid(!launchIssue(state, false) && state.owns && m?.mode === 'mobile' &&
          m.runtime_id === request.runtime && m.epoch === request.epoch && m.vla_enabled === true &&
          m.waist_hold === true && !m.finger_faults?.length, '上肢授权期间控制状态发生变化，未发送动作。');
      }
      requireValid(v.phase === 'sending' && request.processRunning, '执行器会话已结束。');
      if (request.child) {
        requireValid(request.child.stdin.writable && request.child.exitCode === null, '本机执行器已退出。');
        // Keep the pipe open as a liveness signal. Closing it cancels the
        // Python interpreter even when a Windows venv launcher is its parent.
        request.child.stdin.write('execute ' + request.args + '\n');
      } else {
        requireValid(env.transport.command('N17-SEND ' + request.args), '指令发送失败，请重新启动模型。');
      }
      publish({ phase: 'executing' });
      env.log('VLA · 已发送「' + request.task.name + '」指令。');
    } catch (error) {
      if (valid(request)) stop(error.message || '授权或指令发送失败。');
    }
  }

  function onState(state) {
    const s = state.status;
    const request = launch;
    if (request && valid(request)) {
      const dispatching = v.phase === 'sending' || v.phase === 'executing';
      if (request.mobile && dispatching && !onControlPage(state)) {
        stop('离开控制面板，已请求停止 VLA，保留手动接管。');
        return;
      }
      // In low-level mode the API takeover itself changes the epoch. Only
      // that transition is permitted after dispatch. PC2 checks each sample.
      const apiGrant = !request.mobile && v.phase === 'executing' && s?.mode === 'api' &&
        s.epoch === request.epoch % Number.MAX_SAFE_INTEGER + 1;
      if (!state.connected || state.awaitingStop || s?.runtime_id !== request.runtime ||
          (s.epoch !== request.epoch && !apiGrant) ||
          s.locked || s.fatal || !s.ready || !s.active || s.simulation || s.restart_pending ||
          s.vision_following || s.returning || s.reason === 'vision_return' || s.moving ||
          (request.mobile && (s.mode !== 'manual' || !state.owns)) ||
          (!request.mobile && (s.mode === 'manual' || s.model_reset_pending || s.reason === 'hand_reset_timeout')) ||
          (v.phase !== 'executing' && s.api_online)) {
        stop('机载状态已改变，已取消 VLA 执行请求。');
        return;
      }
    }
    publish();
  }

  function onDisconnect() {
    const request = launch;
    detected = null;
    if (request) {
      stop('已断开连接，取消 VLA 执行请求。');
      if (!request.child) exit(request);
    }
    publish({ ...timing, warning: '' });
  }

  const handlers = {
    'vla.select': id => {
      requireValid(v.tasks.some(t => t.id === id), '找不到所选任务。');
      return saveCatalog(v.tasks, id);
    },
    'vla.save': input => {
      const task = validateTask(input);
      requireValid(!v.tasks.some(t => t.id !== task.id && t.name.toLowerCase() === task.name.toLowerCase()),
        '已有同名任务，请换一个名称。');
      const tasks = [...v.tasks];
      const index = tasks.findIndex(t => t.id === task.id);
      if (index < 0) tasks.push(task);
      else tasks[index] = task;
      return saveCatalog(tasks, task.id);
    },
    'vla.delete': id => {
      requireValid(selected()?.id === id && typeof id === 'string', '请先选择要删除的任务。');
      const tasks = v.tasks.filter(t => t.id !== id);
      return saveCatalog(tasks, tasks[0]?.id ?? null);
    },
    'vla.choosePath': async () => {
      requireValid(!launch, '请先停止 VLA。');
      const result = await env.dialog.showOpenDialog(env.getWindow(), {
        title: '选择 Windows 本机模型目录', properties: ['openDirectory', 'showHiddenFiles']
      });
      return result.canceled ? null : result.filePaths[0] ?? null;
    },
    'vla.count': async input => {
      try { return { count: (await encoder.encode(input)).count, error: '' }; }
      catch (error) { return { count: null, error: error.message }; }
    },
    'vla.start': start,
    'vla.send': send,
    'vla.stop': () => stop(),
    'vla.logs': () => logs.map(row => row.text),
    'vla.clearLogs': clearLogs,
    'vla.openLogs': async () => {
      await fs.promises.mkdir(logDir, { recursive: true });
      const error = await env.shell.openPath(logDir);
      requireValid(!error, '无法打开 VLA 日志目录。');
    }
  };

  async function dispose() {
    encoder.dispose();
    // If a broken SSH channel never confirms STOP, let the controller
    // close the session so the PC2 supervisor can terminate its child.
    let timeout;
    try {
      await Promise.race([stop(), new Promise(resolve => { timeout = setTimeout(resolve, 4000); })]);
    } finally {
      clearTimeout(timeout);
      if (launch) clearTimeout(launch.stopTimer);
    }
  }

  onState(env.getState());
  return { handlers, stop, onState, onDisconnect, onTunnel, dispose };
}

module.exports = { createVla };
