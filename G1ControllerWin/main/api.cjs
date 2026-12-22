'use strict';

const net = require('node:net');
const fs = require('node:fs/promises');
const { constants } = require('node:fs');
const path = require('node:path');
const { randomBytes, timingSafeEqual } = require('node:crypto');
const { isUtf8 } = require('node:buffer');
const { execFile } = require('node:child_process');
const { promisify } = require('node:util');

const HOST = '127.0.0.1';
const PORT = 18796;
const HEADER_LIMIT = 8192;
const BODY_LIMIT = 4096;
const ROUTE = /^\/v1\/manual\/(status|mode|retake|joint|move|jog|keepalive|vla|pose|hold|stop|estop)$/;
const FORBIDDEN = /^(sec-fetch-|x-forwarded-|(?:origin|referer|forwarded|expect|transfer-encoding|content-encoding|upgrade|trailer)$)/;

// Windows ignores the POSIX creation mode. Create a private directory with a
// protected, inheritable DACL before creating the token. Reject unsafe existing
// files instead of changing permissions on a path that could belong to others.
// The command is fixed. Only the directory path is passed via the environment.
const CHECK_ACL = String.raw`
$ErrorActionPreference = 'Stop'
$sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
$dir = [System.IO.DirectoryInfo]::new($env:G1_CREDENTIAL_DIR)
$inherit = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
           [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
for ($p = $dir.Parent; $null -ne $p; $p = $p.Parent) {
    if (-not $p.Exists -or ($p.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw 'Invalid credentials path'
    }
}
if (-not $dir.Exists) {
    $acl = [System.Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner($sid)
    $acl.SetAccessRuleProtection($true, $false)
    $rule = [System.Security.AccessControl.FileSystemAccessRule]::new(
        $sid, 'FullControl', $inherit, 'None', 'Allow')
    $acl.AddAccessRule($rule)
    [void][System.IO.Directory]::CreateDirectory($dir.FullName, $acl)
    $dir.Refresh()
}
function Confirm-PrivateItem($item, $folder) {
    if (-not $item.Exists -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw 'Invalid credentials path'
    }
    $acl = $item.GetAccessControl()
    if ($acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value -ne $sid.Value) {
        throw 'Invalid owner'
    }
    if ($folder -and -not $acl.AreAccessRulesProtected) { throw 'Inherited directory' }
    $rules = $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])
    if ($rules.Count -ne 1 -or $rules[0].IdentityReference.Value -ne $sid.Value -or
        $rules[0].AccessControlType -ne 'Allow' -or $rules[0].FileSystemRights -ne 'FullControl' -or
        ($folder -and ($rules[0].InheritanceFlags -ne $inherit -or
                       $rules[0].PropagationFlags -ne 'None'))) {
        throw 'Invalid credentials ACL'
    }
}
Confirm-PrivateItem $dir $true
$file = [System.IO.FileInfo]::new([System.IO.Path]::Combine($dir.FullName, 'manual-api.token'))
if ($file.Exists) { Confirm-PrivateItem $file $false; 'existing' } else { 'new' }
`;

async function prepareDir(folder, signal) {
  if (process.platform === 'win32') {
    const shell = path.join(process.env.SystemRoot, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
    const { stdout } = await promisify(execFile)(shell, ['-NoLogo', '-NoProfile', '-NonInteractive', '-Command', CHECK_ACL], {
      windowsHide: true, timeout: 10000, maxBuffer: 4096, signal,
      env: { ...process.env, G1_CREDENTIAL_DIR: folder }
    });
    const result = stdout.trim();
    if (result !== 'existing' && result !== 'new') throw new Error('acl');
    return result;
  }
  // The same module can run from a development checkout on macOS or Linux.
  try { await fs.mkdir(folder, {mode: 0o700}); }
  catch (e) { if (e.code !== 'EEXIST') throw e; }
  const dir = await fs.lstat(folder);
  if (!dir.isDirectory() || dir.uid !== process.geteuid() || (dir.mode & 0o077)) throw new Error('acl');
  return 'posix';
}

async function loadCredential(folder, signal) {
  const tokenPath = path.join(folder, 'manual-api.token');
  const expected = await prepareDir(folder, signal);
  signal.throwIfAborted();
  const existing = await fs.lstat(tokenPath, {bigint: true}).catch(e => {
    if (e.code !== 'ENOENT') throw e;
    return null;
  });
  if ((expected === 'new' && existing) || (expected === 'existing' && !existing) ||
      (existing && (!existing.isFile() || existing.nlink !== 1n))) throw new Error('invalid_token_path');
  const flags = (existing ? constants.O_RDONLY : constants.O_RDWR | constants.O_CREAT | constants.O_EXCL) |
    (constants.O_NOFOLLOW || 0) | (constants.O_NONBLOCK || 0);
  const file = await fs.open(tokenPath, flags, 0o600);
  try {
    const stat = await file.stat({bigint: true});
    if (!stat.isFile() || stat.nlink !== 1n ||
        (existing && (stat.dev !== existing.dev || stat.ino !== existing.ino || stat.size !== 65n)) ||
        (process.platform !== 'win32' && (stat.uid !== BigInt(process.geteuid()) || (stat.mode & 0o777n) !== 0o600n))) {
      throw new Error('invalid_token_permissions');
    }
    if (!existing) await file.writeFile(randomBytes(32).toString('hex') + '\n', 'ascii');
    const bytes = Buffer.alloc(66);
    const {bytesRead} = await file.read(bytes, 0, bytes.length, 0);
    if (bytesRead !== 65 || !/^[0-9a-f]{64}\n$/.test(bytes.toString('latin1', 0, 65))) throw new Error('invalid_token');
    return Buffer.concat([Buffer.from('Bearer '), bytes.subarray(0, 64)]);
  } finally {
    await file.close();
  }
}

function parseHeaders(bytes, credential) {
  const lines = bytes.toString('latin1').split('\r\n');
  const [method, target, version, extra] = lines.shift().split(' ');
  const action = ROUTE.exec(target)?.[1];
  if (extra !== undefined || version !== 'HTTP/1.1' || !action ||
      method !== (action === 'status' ? 'GET' : 'POST')) return null;
  const fields = new Map();
  for (const line of lines) {
    const match = /^([a-zA-Z0-9-]+):([ -~]*)$/.exec(line);
    if (!match) return null;
    const name = match[1].toLowerCase();
    if (fields.has(name) || FORBIDDEN.test(name)) return null;
    fields.set(name, match[2].trim());
  }
  if (fields.get('host') !== HOST + ':' + PORT) return null;
  const provided = Buffer.from(fields.get('authorization') || '', 'ascii');
  if (provided.length !== credential.length || !timingSafeEqual(provided, credential)) return {denied: true};
  const size = fields.get('content-length') ?? '0';
  if (!/^(0|[1-9][0-9]{0,3})$/.test(size) || Number(size) > BODY_LIMIT) return null;
  const length = Number(size);
  if (action === 'status' ? length !== 0 : !length && action !== 'stop' && action !== 'estop') return null;
  if (length && !/^application\/json(?:;charset=utf-8)?$/i.test(fields.get('content-type')?.replaceAll(' ', ''))) return null;
  return {action, method, target, length};
}

function validObject(bytes) {
  if (!isUtf8(bytes)) return false;
  try {
    const parsed = JSON.parse(bytes.toString('utf8'));
    return !!parsed && typeof parsed === 'object' && !Array.isArray(parsed);
  } catch {
    return false;
  }
}

// One bounded request per connection. The original JSON bytes go to PC2,
// which verifies fields, epoch, sample age and the holder of the lease.
function accept(socket, credential, forward, signal) {
  const buffer = Buffer.alloc(HEADER_LIMIT + BODY_LIMIT);
  let count = 0, offset = 0, request, consumed = false;
  const abort = new AbortController();
  const deadline = performance.now() + 2000;
  const readTimer = setTimeout(invalid, 2000);
  const closeTimer = setTimeout(() => socket.destroy(), 5000);
  socket.on('error', () => socket.destroy());
  socket.once('close', () => {
    clearTimeout(readTimer);
    clearTimeout(closeTimer);
    abort.abort();
  });
  socket.once('end', () => { if (!consumed) invalid(); });
  socket.on('data', chunk => {
    if (consumed) return;
    if (performance.now() >= deadline || count + chunk.length > buffer.length) return invalid();
    chunk.copy(buffer, count);
    const scanFrom = Math.max(0, count - 3);
    count += chunk.length;
    if (!request) {
      const index = buffer.subarray(0, count).indexOf('\r\n\r\n', scanFrom);
      if (index < 0) return count >= HEADER_LIMIT ? invalid() : undefined;
      offset = index + 4;
      if (offset > HEADER_LIMIT) return invalid();
      request = parseHeaders(buffer.subarray(0, index), credential);
      buffer.fill(0, 0, offset);
      if (!request) return invalid();
      if (request.denied) return reply(401, {error: 'unauthorized'});
    }
    if (count < offset + request.length) return;
    if (count > offset + request.length) return invalid();
    const body = request.length ? buffer.subarray(offset, count) :
      request.method === 'POST' ? Buffer.from('{}') : undefined;
    if (body && !validObject(body)) return invalid();
    consumed = true;
    socket.pause();
    clearTimeout(readTimer);
    forward(request, body, AbortSignal.any([signal, abort.signal]))
      .then(([code, data]) => reply(code, data))
      .catch(() => reply(503, {error: 'offline'}));
  });

  function invalid() { reply(400, {error: 'invalid_request'}); }
  function reply(code, payload) {
    if (socket.destroyed || socket.writableEnded || signal.aborted) return;
    consumed = true;
    clearTimeout(readTimer);
    const body = Buffer.from(JSON.stringify(payload));
    if (body.length > 65536) return reply(503, {error: 'offline'});
    socket.end(Buffer.concat([
      Buffer.from('HTTP/1.1 ' + code + (code === 200 ? ' OK' : ' Error') +
        '\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff' +
        '\r\nContent-Type: application/json\r\nContent-Length: ' + body.length + '\r\n\r\n'),
      body
    ]), () => socket.destroy());
  }
}

function createApi(env) {
  const folder = path.join(env.userData, 'credentials');
  const tokenPath = path.join(folder, 'manual-api.token');
  const sockets = new Set();
  let session = null, server = null, disposed = false, connected = false;
  const publish = (message, ready = false) => env.patch({api: {ready, message, port: PORT, tokenPath}});
  const live = state => state.connected && state.status?.simulation === false && env.transport.connected;

  async function forward({method, target, action}, body, signal) {
    const offline = [503, {error: 'offline'}];
    if (signal.aborted || !live(env.getState())) return offline;
    if (env.manual.blocked(action)) return [409, {error: 'controller_busy'}];
    const runtime = env.getState().status.runtime_id;
    let response;
    try {
      const data = await env.transport.request(method, target, body, {signal, timeout: 800});
      response = [200, data];
    } catch (err) {
      if (!Number.isInteger(err.status) || err.status < 400 || err.status > 599 ||
          !err.data || typeof err.data !== 'object' || Array.isArray(err.data)) return offline;
      response = [err.status, err.data];
    }
    const state = env.getState();
    return !signal.aborted && live(state) && state.status.runtime_id === runtime ? response : offline;
  }

  function close() {
    session?.abort();
    session = null;
    server?.close();
    server = null;
    for (const socket of sockets) socket.destroy();
    sockets.clear();
  }

  async function start() {
    if (disposed || session || !live(env.getState())) return;
    connected = true;
    session = new AbortController();
    const { signal } = session;
    publish('本机 API 正在启动');
    let credential;
    try { credential = await loadCredential(folder, signal); }
    catch {
      if (!signal.aborted) publish('本机 API 凭据不可用，请检查 manual-api.token 及其权限');
      return;
    }
    if (signal.aborted) return;
    signal.addEventListener('abort', () => credential.fill(0), {once: true});
    const listener = net.createServer({allowHalfOpen: true}, socket => {
      if (signal.aborted || socket.remoteAddress !== HOST || sockets.size >= 8) return socket.destroy();
      sockets.add(socket);
      socket.once('close', () => sockets.delete(socket));
      accept(socket, credential, forward, signal);
    });
    server = listener;
    listener.maxConnections = 8;
    listener.on('error', () => {
      if (signal.aborted) return;
      close();
      publish('本机 API 不可用，请检查端口 ' + PORT);
    });
    listener.listen({host: HOST, port: PORT, exclusive: true, signal}, () => {
      if (signal.aborted) listener.close();
      else publish('本机 API · ' + HOST + ':' + PORT, true);
    });
  }

  function onDisconnect() {
    if (!connected) return;
    connected = false;
    close();
    if (!disposed) publish('本机 API 等待真机连接');
  }

  function onState(state) {
    if (disposed) return;
    if (!live(state)) onDisconnect();
    else if (!connected) void start();
  }

  function dispose() {
    disposed = true;
    onDisconnect();
  }

  return {start, onState, onDisconnect, dispose, handlers: {}};
}

module.exports = {createApi, parseHeaders, validObject, loadCredential};
