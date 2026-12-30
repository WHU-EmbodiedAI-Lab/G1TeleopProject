'use strict';

const crypto = require('node:crypto');
const fs = require('node:fs');
const http = require('node:http');
const net = require('node:net');
const path = require('node:path');
const { Client } = require('ssh2');

// Only this bundled source is sent as a command. User values never enter a shell.
const helper = fs.readFileSync(path.join(__dirname, 'tunnel.py'), 'utf8').replaceAll('\r\n', '\n');
const remote = "python3 -I -S -c '" + helper.replaceAll("'", "'\\''") + "'";
const loopback = '127.0.0.1';
const tokenPattern = /^[A-Za-z0-9._~+/-]{32,128}={0,2}$/;
const uuidPattern = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
const trashMessages = {
  busy: '机器人正在录制、保存或处理资料，请稍后再试。',
  stale: '机载服务已切换，请刷新录制列表。',
  missing: '机器人上找不到这条录制，请刷新列表。',
  conflict: '录制标识重复、内容已变化或回收站已有同名记录，已取消删除。',
  unavailable: '无法确认机器人录制目录或服务状态，已取消删除。',
  unknown: '未收到机器人删除结果，请刷新列表核对。'
};

function fail(code, message, status = 0, data = null) {
  return Object.assign(new Error(message), { code, status, data });
}

function disconnected() {
  return fail('disconnected', '与 PC2 的 SSH 连接已断开。');
}

function validateHost(value) {
  if (typeof value !== 'string' || !value || value.length > 253 || /[^A-Za-z0-9.:-]/.test(value))
    throw fail('address', '请输入有效的机器人 IP 地址或主机名。');
  if (net.isIPv6(value)) return new URL('http://[' + value + ']').hostname.slice(1, -1);
  if (net.isIPv4(value)) return value;
  const name = value.toLowerCase().replace(/\.$/, '');
  if (/^[0-9.]+$/.test(name) ||
      !name.split('.').every(label => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label)))
    throw fail('address', '请输入有效的机器人 IP 地址或主机名。');
  return name;
}

function login({ password, keyPath, passphrase }) {
  const auth = { username: 'unitree' };
  for (const value of [password, keyPath, passphrase]) {
    if (value != null && (typeof value !== 'string' || value.length > 4096 || value.includes('\0')))
      throw fail('authentication', 'SSH 登录参数无效。');
  }
  if (password) auth.password = password;
  if (keyPath) {
    try {
      // Do not let SSH login trigger SMB authentication or open a named pipe.
      if (!path.isAbsolute(keyPath) || /^[\\/]{2}/.test(keyPath)) throw new Error();
      const stat = fs.statSync(keyPath);
      if (!stat.isFile() || stat.size > 65536 || !stat.size) throw new Error();
      auth.privateKey = fs.readFileSync(keyPath);
      if (passphrase) auth.passphrase = passphrase;
    } catch {
      throw fail('private_key', '请检查 SSH 私钥文件路径和读取权限。');
    }
  }
  if (!auth.privateKey && !auth.password)
    throw fail('authentication', '请输入 unitree 密码或选择 SSH 私钥。');
  if (auth.privateKey && auth.password) auth.authHandler = ['none', 'publickey', 'password'];
  return auth;
}

// Use one immutable pin per canonical host. A missing file permits first use.
// Corrupt files, changed keys and failed writes all fail closed.
async function trust(directory, host, fingerprint, confirmHost, current) {
  const file = path.join(directory, crypto.createHash('sha256').update(host).digest('hex') + '.sha256');
  try {
    return fs.readFileSync(file, 'ascii').trim() === fingerprint;
  } catch (e) {
    if (e.code !== 'ENOENT') throw e;
  }
  if (await confirmHost(host, fingerprint) !== true || !current()) return false;
  fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
  try {
    fs.writeFileSync(file, fingerprint + '\n', { flag: 'wx', mode: 0o600 });
  } catch (e) {
    if (e.code !== 'EEXIST') throw e;
    return fs.readFileSync(file, 'ascii').trim() === fingerprint;
  }
  return true;
}

function route(method, target) {
  // The bridge separates monitoring/recording from arm and manual commands.
  if (typeof target !== 'string' || target.length > 81 || /[^a-z0-9/]/.test(target))
    throw fail('invalid_route', '无效的控制接口。');
  if (method === 'GET') {
    if (target === '/v1/status') return 'mac';
    if (target === '/v1/manual/status' || /^\/v2\/n17\/observation(?:12000)?$/.test(target)) return 'api';
  } else if (method === 'POST') {
    if (/^\/v1\/mac\/(stop|resume|activate|record\/(start|stop|live|list|read))$/.test(target)) return 'mac';
    if (/^\/v1\/manual\/(mode|retake|joint|move|jog|keepalive|vla|pose|hold|stop|estop)$/.test(target) ||
        /^\/v1\/api\/(move|target)$/.test(target) || /^\/v2\/n17\/(target|prediction)$/.test(target)) return 'api';
  }
  throw fail('invalid_route', '不支持该方法或控制接口。');
}

function preserveTimestamps(key, value, context) {
  // PC2 monotonic acquisition clocks outgrow exact JS integers after 104 days.
  if ((key === 'touch_left_ns' || key === 'touch_right_ns') &&
      typeof value === 'number' && !Number.isSafeInteger(value))
    return /^\d{16,19}$/.test(context?.source) ? context.source : null;
  return value;
}

// One socket per exchange, with an absolute deadline. Even a stalled archive
// download cannot tie up an HTTP pool needed by stop or jog-release requests.
function exchange({ host, port, method, target, body, timeout, limit, token, signal, session, meter }) {
  const headers = { Accept: 'application/json', 'User-Agent': 'G1Controller/1', 'Cache-Control': 'no-store' };
  if (token) headers.Authorization = 'Bearer ' + token;
  if (body) {
    headers['Content-Type'] = 'application/json';
    headers['Content-Length'] = body.length;
  }
  return new Promise((resolve, reject) => {
    const req = http.request({
      host, port, method, path: target, headers, signal, agent: false, maxHeaderSize: 8192
    });
    const timer = setTimeout(() => {
      reject(fail('timeout', '等待机载服务响应超时。'));
      req.destroy();
    }, timeout);
    session?.requests.add(req);
    req.on('close', () => {
      clearTimeout(timer);
      session?.requests.delete(req);
      if (session?.closed) reject(disconnected());
    });
    req.on('error', () => reject(signal?.aborted ? fail('cancelled', '操作已取消。')
      : fail('unavailable', '机载服务无响应，请检查连接。')));
    req.on('response', res => {
      const status = res.statusCode;
      const socket = res.socket;
      const chunks = [];
      let count = 0;
      const invalid = () => fail('invalid_response', '机载服务响应无效。', status);
      const overflow = () => {
        reject(invalid());
        res.destroy();
      };
      res.on('error', () => reject(invalid()));
      if (Number(res.headers['content-length']) > limit) return overflow();
      res.on('data', chunk => {
        count += chunk.length;
        if (count > limit) return overflow();
        chunks.push(chunk);
      });
      res.on('end', () => {
        if (!res.complete) return reject(invalid());
        if (!session?.closed) meter?.(socket.bytesWritten, socket.bytesRead);
        const raw = Buffer.concat(chunks);
        if ((session?.token && raw.includes(session.token)) || (session?.api && raw.includes(session.api)))
          return reject(invalid());
        let data;
        try {
          data = JSON.parse(raw.toString('utf8'), target === '/v1/status' ? preserveTimestamps : undefined);
        } catch {
          if (status === 200) return reject(invalid());
        }
        if (status !== 200) {
          const code = typeof data?.error === 'string' && /^[a-z0-9_]{1,64}$/.test(data.error)
            ? data.error : 'http_' + status;
          const message = status === 401 || status === 403
            ? '机载服务拒绝授权，请重新连接并检查控制桥版本。' : '服务拒绝请求（' + code + '）';
          return reject(fail(code, message, status, data));
        }
        if (!data || typeof data !== 'object' || Array.isArray(data)) return reject(invalid());
        resolve({ data, apiTraffic: res.headers['x-g1-api-traffic'] });
      });
    });
    req.end(body);
  });
}

function checkStatus(data) {
  if (data.simulation !== false) throw fail('mismatch', '服务类型不符，请连接 G1 真机上的控制桥。');
  const vector = (value, n) => value == null ||
    (Array.isArray(value) && value.length === n && value.every(Number.isFinite));
  const flags = ['mac_online', 'vision_online', 'vision_following', 'api_online', 'ready', 'hold_confirmed'];
  const positive = value => value == null || (Number.isFinite(value) && value > 0);
  const nonnegative = value => value == null || (Number.isFinite(value) && value >= 0);
  if (!['hold', 'vision', 'api', 'manual', 'stopped'].includes(data.mode) ||
      data.locked !== (data.mode === 'stopped') ||
      !Number.isSafeInteger(data.epoch) || !Number.isSafeInteger(data.sample) ||
      typeof data.reason !== 'string' || !flags.every(key => typeof data[key] === 'boolean') ||
      !nonnegative(data.battery) || data.battery > 100 || !nonnegative(data.feedback_age_ms) ||
      !nonnegative(data.hold_error_rad) || !positive(data.hold_error_limit_rad) ||
      !nonnegative(data.hold_speed_rad_s) || !positive(data.hold_speed_limit_rad_s) ||
      (data.hold_confirmed && !data.ready) ||
      (data.vision_following && data.mode !== 'vision' &&
        !(data.mode === 'manual' && ['upper','mobile','full'].includes(data.manual_mode))) ||
      (data.head_follow && !(data.mode === 'manual' && data.manual_mode === 'mobile' && data.vision_following)) ||
      !vector(data.q, 14) || !vector(data.joints, 29) || !vector(data.rpy, 3))
    throw fail('invalid_response', '控制桥状态格式不匹配，请检查服务版本。');
}

function launcherReport(data) {
  const report = (summary, detail, caution = true) => ({ summary, detail, caution });
  if (!data.hb || typeof data.hb !== 'object' || !Number.isFinite(data.hb_age) || data.hb_age < 0 ||
      !['ready', 'paused', 'following', 'recording'].every(key => typeof data[key] === 'boolean'))
    return report('无法识别机载状态', '请核对机器人地址和启动器版本。');
  switch (data.proc) {
    case 'starting': return report('遥操作服务启动中', '启动完成后可再次检查。', false);
    case 'stopped': return report('遥操作服务已停止', '启动器有响应，当前无法验证控制桥。');
    case 'error': return report('遥操作服务报告异常', '请在机载端检查服务状态。');
    case 'running': break;
    default: return report('无法识别机载状态', '请核对机器人地址和启动器版本。');
  }
  if (data.hb_age >= 2) return report('启动器有响应，遥操作心跳已过期', '无法确认当前跟随状态或控制桥版本。');
  if (data.hb.STOP === true) return report('遥操作服务正在停止', '当前无法验证控制桥。');
  const detail = [data.ready ? '遥操作已就绪' : '遥操作未就绪',
    data.following ? '头显跟随中' : data.paused ? '头显跟随已暂停' : '头显未跟随',
    data.recording ? '录制中' : '未录制', '心跳 ' + Math.round(data.hb_age * 1000) + ' ms'].join(' · ');
  return data.hb.MAC_STOP_ONLY === true || data.hb.G1_SUPERVISED === true
    ? report('检测到新版控制桥标记', detail, false)
    : report('未检测到新版控制桥，需先在机载端部署', detail);
}

// SSH output is a byte stream. Process complete lines only and discard an
// oversized diagnostic through its newline without losing the next receipt.
function decodeLines(session, consume, abort) {
  let pending = Buffer.alloc(0);
  let discard = false;
  return chunk => {
    while (chunk.length && !session.closed) {
      const end = chunk.indexOf(10);
      const part = end === -1 ? chunk : chunk.subarray(0, end);
      if (pending.length + part.length > (session.token ? 4104 : 139)) {
        if (!session.token) return abort();
        discard = true;
      }
      if (!discard) pending = Buffer.concat([pending, part]);
      if (end === -1) return;
      if (!discard) consume(pending.toString('utf8'));
      discard = false;
      pending = Buffer.alloc(0);
      chunk = chunk.subarray(end + 1);
    }
  };
}

function forward(session, socket) {
  if (session.closed || !session.token || session.sockets.size >= 32) return socket.destroy();
  session.sockets.add(socket);
  socket.setNoDelay(true);
  socket.setTimeout(15000, () => socket.destroy());
  socket.on('error', () => socket.destroy());
  socket.once('close', () => session.sockets.delete(socket));
  const onForward = (error, channel) => {
    if (error) return socket.destroy();
    channel.on('error', () => socket.destroy());
    if (socket.destroyed || session.closed) return channel.destroy();
    socket.once('close', () => channel.destroy());
    channel.once('close', () => socket.end());
    socket.pipe(channel).pipe(socket);
  };
  // The SSH socket can become unwritable just before its close event arrives.
  try {
    session.client.forwardOut(loopback, socket.remotePort, loopback, 8765, onForward);
  } catch {
    socket.destroy();
  }
}

class Transport {
  #session = null;
  #emit;
  #confirm;
  #pins;

  constructor({ userData, emit = () => {}, confirmHost = () => false }) {
    this.#pins = path.join(userData, 'ssh-hosts');
    this.#emit = emit;
    this.#confirm = confirmHost;
  }

  get host() { return this.#session?.host ?? ''; }
  get port() { return this.#session?.port ?? 0; }
  get connected() { return this.#session?.ready === true; }
  get token() { return this.#session?.token ?? ''; }

  async checkLauncher(host) {
    host = validateHost(host);
    try {
      const result = await exchange({ host, port: 8099, method: 'GET', target: '/state',
        timeout: 2500, limit: 65536 });
      return launcherReport(result.data);
    } catch (e) {
      const report = (summary, detail) => ({ summary, detail, caution: true });
      if (e.status === 401 || e.status === 403) return report('启动器限制访问', '无法据此判断机器人是否在线。');
      if (e.status >= 300 && e.status < 400) return report('已拒绝重定向', '请核对机器人地址。');
      if (e.status >= 400) return report('启动器返回 HTTP ' + e.status, '本次未能读取机载状态。');
      if (e.code === 'timeout') return report('检查超时', '请检查地址和网络。');
      if (e.code === 'invalid_response') return report('无法识别机载状态', '请核对机器人地址和启动器版本。');
      return report('未收到机载状态', '请检查机器人地址、网络和启动器。');
    }
  }

  async connect(settings) {
    if (this.#session) throw fail('busy', '已有一条机器人连接。');
    const host = validateHost(settings?.host);
    const port = Number(settings.port ?? 18765);
    if (!Number.isInteger(port) || port < 1 || port > 65535) throw fail('port', '本机转发端口无效。');
    if (port === 18796) throw fail('port', '18796 已保留给本机手动 API，请更换 SSH 转发端口。');
    const auth = login(settings);
    const client = new Client();
    const s = this.#session = { host, client, requests: new Set(), sockets: new Set() };
    return new Promise((resolve, reject) => {
      s.reject = reject;
      const abort = error => this.#finish(s, error);
      s.timer = setTimeout(() => abort(fail('timeout', 'SSH 连接超时，请检查网络及登录状态。')), 60000);
      client.on('error', error => {
        if (error.level === 'client-authentication')
          abort(fail('authentication', 'SSH 登录被拒绝，请核对 unitree 密码或私钥。'));
        else if (!s.ready) abort(fail('network', '无法连接 PC2，请检查机器人地址和 SSH 服务。'));
        else abort(disconnected());
      });
      client.on('close', () => abort(disconnected()));
      client.once('ready', () => {
        if (s.closed) return;
        client.setNoDelay(true);
        client.config.password = undefined;
        client.config.privateKey?.fill(0);
        client.config.privateKey = undefined;
        const onChannel = (error, channel) => {
          if (s.closed) return channel?.destroy();
          if (error) return abort(fail('launcher', '未能启动机载连接助手。'));
          s.channel = channel;
          const credentialError = () => abort(fail('credential', '机载监控凭据无效，请检查控制桥和密钥文件权限。'));
          channel.stderr.on('error', () => abort(disconnected())).resume();
          channel.on('error', () => abort(disconnected()));
          channel.on('close', code => {
            if (code === 42) return credentialError();
            if (code === 43) return abort(fail('missing', '未找到机载控制桥配置。'));
            abort(disconnected());
          });
          channel.on('data', decodeLines(s, line => {
            if (s.token) return this.#observe(s, line);
            if (!line.startsWith('G1-MAC/1 ') || !tokenPattern.test(line.slice(9))) return credentialError();
            s.token = line.slice(9);
            this.#listen(s, port, resolve);
          }, credentialError));
        };
        try {
          client.exec(remote, onChannel);
        } catch {
          abort(disconnected());
        }
      });
      const hostVerifier = (key, done) => {
        const fingerprint = 'SHA256:' + crypto.createHash('sha256').update(key).digest('base64').replace(/=+$/, '');
        trust(this.#pins, host, fingerprint, this.#confirm, () => !s.closed).then(accepted => {
          if (s.closed) return;
          if (!accepted) return abort(fail('identity', '主机指纹未获信任或已变化，请核对 PC2 身份。'));
          s.fingerprint = fingerprint;
          done(true);
        }).catch(() => abort(fail('identity', '无法验证或保存 SSH 主机指纹。')));
      };
      try {
        client.connect({ host, port: 22, ...auth, hostVerifier, readyTimeout: 60000,
          keepaliveInterval: 3000, keepaliveCountMax: 2 });
      } catch {
        abort(fail('authentication', '无法启动 SSH 登录，请核对私钥格式和口令。'));
      }
    });
  }

  #listen(s, preferred, resolve) {
    const server = s.server = net.createServer({ pauseOnConnect: true }, socket => forward(s, socket));
    let port = preferred;
    const listen = () => server.listen({ host: loopback, port, exclusive: true });
    server.on('error', error => {
      if (s.closed) return;
      if (!s.port && port && ['EADDRINUSE', 'EACCES'].includes(error.code)) {
        port = 0;
        return listen();
      }
      this.#finish(s, fail('port', '无法绑定本机转发端口，请更换端口。'));
    });
    server.once('listening', async () => {
      if (s.closed) return server.close();
      s.port = server.address().port;
      try {
        const status = await this.#request(s, 'GET', '/v1/status', null, { timeout: 2500 });
        if (s.closed) return;
        s.ready = true;
        clearTimeout(s.timer);
        resolve({ host: s.host, port: s.port, fingerprint: s.fingerprint, status });
      } catch (error) {
        this.#finish(s, error.status || error.code === 'mismatch' || error.code === 'invalid_response'
          ? error : fail('bridge_unavailable', 'SSH 已连接，机载控制桥没有响应，请检查 8765 端口。'));
      }
    });
    listen();
  }

  #observe(s, line) {
    // A key is never a diagnostic, even if it is malformed or unsolicited.
    if (line.startsWith('N17-KEY ')) {
      if (!s.keyRequest) return;
      const value = line.slice(8);
      if (tokenPattern.test(value) && value !== s.token) s.api = value;
      s.keyRequest.finish();
    } else if (line.startsWith('N17-LOG ')) {
      if (!line.includes(s.token) && !(s.api && line.includes(s.api)) && !/Bearer\s+/i.test(line))
        this.#emit('n17-log', line.slice(8));
    } else if (/^N17-PROC (left|right|stopped|invalid|launch-failed)$/.test(line)) {
      this.#emit('n17-process', line.slice(9));
    } else if (/^MEM-STAT \d{1,12} \d{1,12}$/.test(line)) {
      const [, availableMiB, totalMiB] = line.split(' ').map(Number);
      if (totalMiB > 0 && availableMiB <= totalMiB) this.#emit('memory', { availableMiB, totalMiB });
    } else if (/^\d{1,13}(,\d{1,13}){3}$/.test(line)) {
      const values = line.split(',').map(Number);
      if (values.some(n => n >= 2 ** 40)) return;
      const [trackingToG1, trackingFromG1, videoToG1, videoFromG1] = values;
      this.#emit('vision-traffic', { trackingToG1, trackingFromG1, videoToG1, videoFromG1 });
    } else if (s.trash && line.startsWith(s.trash.prefix)) {
      const result = line.slice(s.trash.prefix.length);
      if (result === 'ok' || Object.hasOwn(trashMessages, result)) s.trash.finish(result);
    }
  }

  #write(s, text) {
    if (!s?.ready || s.closed || !s.channel.writable || s.channel.writableEnded) return false;
    try {
      // A false write result is backpressure. The line is already queued.
      s.channel.write(text + '\n', 'ascii');
      return true;
    } catch {
      return false;
    }
  }

  command(text) {
    if (typeof text !== 'string' || text.length > 6144 || /[^ -~]/.test(text)) return false;
    if (!/^N17-(STOP|KEY|PING)$/.test(text)) {
      const args = /^N17-(PREPARE|SEND) (left|right) ([1-9]\d{0,15}) ([1-9]\d{0,15})(?: ([a-zA-Z0-9+/]{1,2732}={0,2})(?: ([a-zA-Z0-9+/]{1,3200}={0,2}))?)?$/.exec(text);
      if (!args || !Number.isSafeInteger(+args[3]) || !Number.isSafeInteger(+args[4]) ||
          (args[1] === 'PREPARE') !== Boolean(args[5])) return false;
      for (const encoded of args.slice(5)) {
        if (encoded && Buffer.from(encoded, 'base64').toString('base64') !== encoded) return false;
      }
      if (args[5] && (Buffer.byteLength(args[5], 'base64') > 2048 || args[6]?.length > 3200)) return false;
    }
    return this.#write(this.#session, text);
  }

  async apiToken() {
    const s = this.#session;
    if (!s?.ready) throw disconnected();
    if (s.api) return s.api;
    if (s.keyRequest) return s.keyRequest.promise;
    let finish;
    const promise = new Promise((resolve, reject) => {
      const timer = setTimeout(() => finish(), 2500);
      finish = () => {
        clearTimeout(timer);
        s.keyRequest = null;
        if (s.closed) reject(disconnected());
        else if (s.api) resolve(s.api);
        else reject(fail('api_credential', '无法读取机载 API 凭据，请检查凭据及权限。'));
      };
    });
    s.keyRequest = { promise, finish };
    if (!this.#write(s, 'N17-KEY')) finish();
    return promise;
  }

  async trashRecording(id, runtimeId) {
    const s = this.#session;
    if (!s?.ready) throw disconnected();
    if (s.trash) throw fail('busy', trashMessages.busy);
    if (!Number.isSafeInteger(runtimeId) || runtimeId < 1) throw fail('stale', trashMessages.stale);
    if (typeof id !== 'string' || !uuidPattern.test(id)) throw fail('invalid_id', '无效的录制编号。');
    const key = crypto.randomUUID() + ' ' + id.toLowerCase() + ' ' + runtimeId;
    return new Promise((resolve, reject) => {
      const finish = code => {
        clearTimeout(timer);
        s.trash = null;
        if (code === 'ok') resolve();
        else reject(fail(code, trashMessages[code]));
      };
      const timer = setTimeout(() => {
        this.#write(s, 'RECORD-CANCEL ' + key);
        finish('unknown');
      }, 12000);
      s.trash = { prefix: 'RECORD-RESULT ' + key + ' ', finish };
      if (!this.#write(s, 'RECORD-TRASH ' + key)) finish('unknown');
    });
  }

  async request(method, target, body, options = {}) {
    const s = this.#session;
    if (!s?.ready) throw disconnected();
    return this.#request(s, method, target, body, options);
  }

  async #request(s, method, target, body, options) {
    const role = route(method, target);
    const archive = target === '/v1/mac/record/read' || target === '/v1/mac/record/list';
    const observation = target.startsWith('/v2/n17/observation');
    const limit = observation ? (target.endsWith('12000') ? 24 : 8) * 1024 * 1024 : archive ? 1048576 : 65536;
    const timeout = options.timeout ?? (archive || observation ? 12000 : 800);
    if (!Number.isFinite(timeout) || timeout <= 0 || timeout > 60000)
      throw fail('timeout', '无效的请求时限。');
    let payload;
    if (method === 'POST') {
      if (Buffer.isBuffer(body)) payload = body;
      else {
        if (body != null && (typeof body !== 'object' || Array.isArray(body)))
          throw fail('invalid_json', '控制参数必须是 JSON 对象。', 400);
        try {
          payload = Buffer.from(JSON.stringify(body ?? {}));
        } catch {
          throw fail('invalid_json', '控制参数无法编码。', 400);
        }
      }
      if (payload.length > (target.startsWith('/v2/') ? 65536 : 8192))
        throw fail('too_large', '控制请求超过长度限制。', 413);
    }
    const started = performance.now();
    const token = role === 'mac' ? s.token : await this.apiToken();
    if (s.closed) throw disconnected();
    if (options.signal?.aborted) throw fail('cancelled', '操作已取消。');
    const remaining = timeout - (performance.now() - started);
    if (remaining <= 0) throw fail('timeout', '等待机载服务响应超时。');
    const meter = role === 'mac'
      ? (toG1, fromG1) => this.#emit('traffic', { channel: 'supervision', toG1, fromG1 }) : null;
    const reply = await exchange({ host: loopback, port: s.port, method, target, body: payload,
      token, timeout: remaining, limit, signal: options.signal, session: s, meter });
    if (s.closed) throw disconnected();
    if (target === '/v1/status') {
      checkStatus(reply.data);
      if (!options.sample && typeof reply.apiTraffic === 'string' &&
          /^[0-9a-f]{16}(,\d{1,20}){3}$/.test(reply.apiTraffic))
        this.#emit('api-traffic', reply.apiTraffic);
    }
    return reply.data;
  }

  #finish(s, error) {
    if (s.closed) return;
    s.closed = true;
    this.#session = null;
    clearTimeout(s.timer);
    s.keyRequest?.finish();
    s.trash?.finish('unknown');
    s.token = s.api = '';
    s.server?.close();
    for (const req of s.requests) req.destroy();
    for (const socket of s.sockets) socket.destroy();
    s.channel?.end();
    s.client.destroy();
    if (!s.ready) s.reject(error ?? disconnected());
    else if (error) this.#emit('disconnect', { code: error.code, message: error.message });
  }

  close() {
    if (this.#session) this.#finish(this.#session);
  }
}

module.exports = { Transport, checkStatus };
