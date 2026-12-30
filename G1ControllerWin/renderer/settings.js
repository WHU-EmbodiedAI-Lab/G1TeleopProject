// Keep non-secret edits when moving between tabs. SSH credentials only live in
// the current form and the connect invocation. No password goes into state.
let draft;

export function armActivity({ awaitingStop, status: s }) {
  if (awaitingStop) return '急停待确认';
  if (!s) return '未取得反馈';
  if (!s.ready) return '关节反馈已过期';
  if (s.mode === 'manual') {
    if (s.reason === 'manual_exit' || s.reason === 'manual_stopped') return '正在交还控制权';
    if (s.head_follow) return '正在跟随 Vision Pro 移动与转向';
    if (s.vision_following) return '上肢正在跟随 Vision Pro';
    if (s.manual_mode === 'sport') return '全身运动控制 · 原厂步态';
    return s.active ? '上肢控制已接管' : '上肢控制交接中';
  }
  if (!s.locked && (s.returning ?? s.reason === 'vision_return'))
    return s.home_custom ? '双臂正回到自定义姿态' : '双臂回位中';
  if (s.active === false) return s.vision_following ? '等待控制器就绪' : '控制器待命';
  if (s.mode === 'vision' && s.tracking_hold)
    return s.hold_confirmed ? '追踪中断 · 持位已确认' : '追踪中断 · 等待持位';
  if (s.vision_following) {
    if (s.tracking_recovery) return '平滑恢复跟随中';
    if (s.runtime_ready === false) return '控制器初始化中';
    return s.reason === 'vision_start' ? '等待跟随目标' : '正在跟随 Vision Pro';
  }
  if (s.api_online) return '正在接收 API 目标';
  return s.hold_confirmed ? '双臂持位已确认' : '等待持位反馈';
}

const clock = new Intl.DateTimeFormat('zh-CN', {
  hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false
});

export function mount(root, ctx) {
  root.innerHTML = `
    <div class="settings-page">
      <div class="stack">
        <form class="card stack" autocomplete="off" data-el="bridge">
          <div class="row"><h3 class="grow">机载控制桥</h3><strong class="pill" data-el="link"></strong></div>
          <label class="settings-field">G1 机器人地址
            <input data-el="host" required maxlength="253" class="mono" placeholder="PC2 地址" spellcheck="false">
          </label>
          <div class="row"><span class="grow">SSH 登录 · unitree</span>
            <div class="segmented" role="group" aria-label="认证方式">
              <button data-el="usePassword" type="button">密码</button>
              <button data-el="useKey" type="button">私钥</button>
            </div>
          </div>
          <label data-el="pwField" class="settings-field">账户密码
            <input data-el="pw" type="password" maxlength="4096" required autocomplete="off">
          </label>
          <div data-el="keyFields" class="stack" hidden>
            <div class="row">
              <input data-el="keyFile" class="mono grow" aria-label="本机私钥路径" readonly placeholder="选择 SSH 私钥文件">
              <button type="button" data-el="browse">选择文件…</button>
            </div>
            <label class="settings-field">私钥口令
              <input data-el="phrase" type="password" maxlength="4096" autocomplete="off" placeholder="未加密时留空">
            </label>
          </div>
          <details>
            <summary>高级设置</summary>
            <label class="row">首选本机端口
              <input data-el="port" required type="number" min="1" max="65535" step="1">
            </label>
            <div class="small muted">若该端口已被占用，应用会尝试其他空闲端口。PC2 控制桥端口为 8765。</div>
          </details>
          <div class="small muted" data-el="note">首次登录请与现场人员核对 PC2 的 SSH 指纹。密码和私钥口令不会保存。</div>
          <div data-el="fingerprint" class="small mono" hidden></div>
          <div data-el="error" class="warn small" role="alert" hidden></div>
          <div class="row">
            <button type="submit" data-el="connect" class="primary grow">连接</button>
            <button type="button" data-el="disconnect" class="grow" hidden>断开连接</button>
          </div>
        </form>
        <section class="card stack">
          <div class="row"><h3 class="grow">连接诊断</h3>
            <button data-el="check">检查机载状态</button></div>
          <div class="small muted">连接前可通过 8099 端口读取启动器状态。该请求使用局域网明文传输，仅供诊断。</div>
          <div data-el="report" role="status" hidden>
            <div class="row"><strong class="grow" data-el="summary"></strong><time class="muted small" data-el="time"></time></div>
            <div class="small" data-el="detail"></div>
          </div>
        </section>
        <section class="card stack">
          <div class="row"><h3 class="grow">急停快捷键</h3><span data-el="registered" class="small"></span></div>
          <dl>
            <dt>窗口内</dt><dd><kbd>Ctrl</kbd> + <kbd>.</kbd></dd>
            <dt>窗口内含输入框</dt><dd>0.5 秒内连按两次空格</dd>
            <dt>全局</dt><dd><kbd>Ctrl</kbd> + <kbd>Alt</kbd> + <kbd>.</kbd></dd>
          </dl>
          <div class="small muted">软件急停需要在线连接。断开后请使用现场急停。</div>
        </section>
      </div>
      <div class="stack">
        <section class="card stack">
          <div class="row"><h3 class="grow">机载反馈</h3>
            <button data-el="events" class="ghost">事件记录</button></div>
          <dl>
            <dt>双臂状态</dt><dd data-el="arms"></dd>
            <dt>机载程序</dt><dd data-el="runtime"></dd>
            <dt>状态往返耗时</dt><dd data-el="rtt" class="mono"></dd>
            <dt>最大持位误差</dt><dd data-el="hold" class="mono"></dd>
            <dt>机载状态码</dt><dd class="mono" data-el="reason"></dd>
            <dt>本机转发端口</dt><dd class="mono" data-el="forward"></dd>
          </dl>
        </section>
        <section class="card stack">
          <h3>本机手动控制 API</h3>
          <strong class="mono" data-el="api"></strong>
          <div data-el="token" class="mono small"></div>
          <div class="small muted">仅监听本机回环地址。上方为独立凭据文件路径，请勿分享文件内容。</div>
        </section>
        <section class="card row"><div class="grow"><h3>相机标定</h3>
          <div class="muted small">头部广角、左手腕和右手腕</div></div>
          <button data-el="calibrate">配置相机</button>
        </section>
        <section class="card stack">
          <div class="row"><h3 class="grow">VLA 日志管理</h3><button data-el="openLogs">打开目录</button></div>
          <div data-el="logDir" class="mono muted small"></div>
          <div class="row">
            <label>保留最近 <input data-el="days" type="number" min="1" max="36500" step="1" required value="7"> 天</label>
            <button data-el="deleteOld">清理旧日志</button>
            <button data-el="deleteAll" class="danger">删除全部</button>
          </div>
        </section>
      </div>
    </div>`;
  const ui = Object.fromEntries([...root.querySelectorAll('[data-el]')].map(el => [el.dataset.el, el]));
  const initial = ctx.state;
  const prefs = initial.connected || initial.connecting ? initial : draft ?? initial;
  ui.host.value = prefs.host ?? '192.168.123.164';
  ui.port.value = prefs.port ?? 18765;
  ui.keyFile.value = prefs.keyPath ?? '';
  let useKey = prefs.useKey ?? !!prefs.keyPath;
  let checking = false, checkID = 0, deleted = false, disposed = false;
  let starting = false, stopping = false;
  const connecting = () => ctx.state.connecting || starting;
  const locked = () => ctx.state.connected || connecting() || stopping;
  const clearSecret = () => { ui.pw.value = ui.phrase.value = ''; };
  const clearReport = () => {
    ++checkID;
    checking = false;
    ui.report.hidden = true;
  };
  const failure = e => {
    if (!disposed) ctx.toast(e.message || '操作失败。', 'error');
  };
  const remember = () => {
    draft = {host: ui.host.value.trim(), port: ui.port.value, keyPath: ui.keyFile.value, useKey};
  };

  function updateControls() {
    const busy = locked();
    for (const el of [ui.host, ui.port, ui.usePassword, ui.useKey, ui.browse]) el.disabled = busy;
    ui.pw.disabled = busy || useKey;
    ui.phrase.disabled = busy || !useKey;
    ui.pwField.hidden = useKey || busy;
    ui.keyFields.hidden = !useKey || busy;
    ui.useKey.classList.toggle('active', useKey);
    ui.usePassword.classList.toggle('active', !useKey);
    ui.useKey.setAttribute('aria-pressed', String(useKey));
    ui.usePassword.setAttribute('aria-pressed', String(!useKey));
    const hasHost = !!ui.host.value.trim();
    ui.connect.hidden = busy;
    ui.connect.disabled = busy || !hasHost || !ui.port.validity.valid ||
      !(useKey ? ui.keyFile.value : ui.pw.value);
    ui.disconnect.hidden = !busy;
    ui.disconnect.disabled = stopping;
    ui.disconnect.textContent = stopping ? '正在断开…' : connecting() ? '取消连接' : '断开连接';
    ui.check.disabled = busy || !hasHost || checking;
    ui.check.textContent = checking ? '正在检查…' : '检查机载状态';
    ui.deleteOld.disabled = deleted || !ui.days.validity.valid;
    ui.deleteAll.disabled = deleted;
  }

  function render(s) {
    if (disposed) return;
    const a = s.connected ? s.status : null;
    const text = (el, value) => {
      const next = String(value ?? '—');
      if (el.textContent !== next) el.textContent = next;
    };
    text(ui.link, s.connected ? '已连接' : connecting() ? '正在连接' : '未连接');
    ui.link.classList.toggle('good', !!s.connected);
    ui.error.hidden = !s.error || connecting();
    text(ui.error, s.error);
    ui.fingerprint.hidden = !s.connected || !s.fingerprint;
    text(ui.fingerprint, s.fingerprint);
    ui.note.hidden = !!s.connected;
    text(ui.forward, s.connected ? s.forwardPort || s.port : null);
    text(ui.reason, a?.reason);
    text(ui.arms, armActivity(s));
    ui.arms.classList.toggle('warn', !!(s.awaitingStop || a?.locked || a?.ready === false));
    text(ui.runtime, a?.runtime_ready == null ? null : a.runtime_ready ? '已就绪' : '尚未就绪');
    text(ui.rtt, s.connected && Number.isFinite(s.rtt) ? Math.round(s.rtt) + ' ms' : null);
    const error = a?.hold_error_rad;
    text(ui.hold, a?.ready && a.active !== false && Number.isFinite(error)
      ? (error * 180 / Math.PI).toFixed(2) + '°' : null);
    text(ui.registered, s.hotKeyActive ? '全局快捷键已注册' : '全局未注册，请使用前台急停');
    ui.registered.className = 'small ' + (s.hotKeyActive ? 'good' : 'warn');
    text(ui.api, s.api?.message || '等待连接真机');
    ui.api.classList.toggle('good', !!s.api?.ready);
    ui.api.classList.toggle('warn', !!s.connected && !s.api?.ready);
    text(ui.token, s.api?.tokenPath);
    text(ui.logDir, s.vla?.logDir);
    if (locked() && (checking || !ui.report.hidden)) clearReport();
    updateControls();
  }

  ui.useKey.onclick = ui.usePassword.onclick = event => {
    if (locked()) return;
    const next = event.currentTarget === ui.useKey;
    if (next !== useKey) clearSecret();
    useKey = next;
    remember();
    updateControls();
  };
  ui.host.oninput = () => {
    clearSecret();
    clearReport();
    remember();
    updateControls();
  };
  ui.port.oninput = () => { remember(); updateControls(); };
  ui.pw.oninput = ui.days.oninput = updateControls;
  ui.browse.onclick = async () => {
    try {
      const file = await ctx.call('connection.selectKey');
      if (!file || disposed || locked()) return;
      clearSecret();
      ui.keyFile.value = file;
      remember();
      updateControls();
    } catch (e) { failure(e); }
  };
  ui.bridge.onsubmit = async event => {
    event.preventDefault();
    if (locked() || ui.connect.disabled) return;
    remember();
    starting = true;
    clearReport();
    try {
      const attempt = ctx.call('connection.connect', {
        host: draft.host, port: Number(draft.port), keyPath: useKey ? draft.keyPath : '',
        password: useKey ? '' : ui.pw.value, passphrase: useKey ? ui.phrase.value : ''
      });
      clearSecret();
      render(ctx.state);
      await attempt;
      draft = undefined;
    } catch (e) {
      if (!stopping) failure(e);
    } finally {
      clearSecret();
      starting = false;
      render(ctx.state);
    }
  };
  ui.disconnect.onclick = async () => {
    if (stopping) return;
    stopping = true;
    updateControls();
    try { await ctx.call('connection.disconnect'); }
    catch (e) { failure(e); }
    finally {
      stopping = false;
      render(ctx.state);
    }
  };
  ui.check.onclick = async () => {
    if (locked() || checking) return;
    clearReport();
    const id = checkID;
    checking = true;
    updateControls();
    try {
      const report = await ctx.call('connection.checkLauncher', ui.host.value.trim());
      if (disposed || id !== checkID || locked()) return;
      ui.summary.textContent = report.summary;
      ui.summary.className = 'grow ' + (report.caution ? 'warn' : 'good');
      ui.detail.textContent = report.detail;
      ui.time.textContent = clock.format(Date.now());
      ui.report.hidden = false;
    } catch (e) {
      if (id === checkID) failure(e);
    } finally {
      if (id === checkID) {
        checking = false;
        updateControls();
      }
    }
  };
  ui.events.onclick = () => ctx.go('logs');
  ui.calibrate.onclick = () => ctx.go('calibration');
  ui.openLogs.onclick = () => ctx.call('vla.openLogs').catch(failure);
  async function removeLogs(days) {
    if (deleted) return;
    const target = days === null ? '全部 VLA 日志' : days + ' 天前的 VLA 日志';
    if (!await ctx.confirm('清理本机日志', '将永久删除' + target + '。录制数据不受影响。', '删除') || disposed) return;
    deleted = true;
    updateControls();
    try {
      const n = await ctx.call('vla.clearLogs', days);
      ctx.toast('已删除 ' + n + ' 个 VLA 日志文件。', 'success');
    } catch (e) { failure(e); }
    finally {
      deleted = false;
      updateControls();
    }
  }
  ui.deleteOld.onclick = () => removeLogs(ui.days.valueAsNumber);
  ui.deleteAll.onclick = () => removeLogs(null);
  const off = ctx.subscribe(render);
  return () => {
    disposed = true;
    off();
    clearSecret();
    clearReport();
  };
}

export function mountLogs(root, ctx) {
  root.innerHTML = `
    <section class="card stack settings-log">
      <div class="row">
        <div class="segmented" role="group" aria-label="筛选事件">
          <button data-all class="active" aria-pressed="true">全部事件</button>
          <button data-alerts aria-pressed="false">警告与错误</button>
        </div>
        <input type="search" data-search class="grow" placeholder="搜索事件" aria-label="搜索事件">
        <button data-clear>清空事件</button>
      </div>
      <div class="row small muted">
        <span class="grow">仅显示本次运行的事件，关闭程序后自动清空。</span>
        <span data-count></span>
      </div>
      <ol></ol>
      <div class="settings-empty muted" data-empty>暂无事件</div>
    </section>`;
  const find = selector => root.querySelector(selector);
  const all = find('[data-all]'), alerts = find('[data-alerts]'), search = find('[data-search]');
  const clear = find('[data-clear]'), list = find('ol'), empty = find('[data-empty]');
  const count = find('[data-count]');
  let warningsOnly = false;
  const types = {
    warn: ['警告', 'warn'], warning: ['警告', 'warn'], error: ['错误', 'bad'],
    success: ['成功', 'good'], info: ['信息', 'muted']
  };
  function draw() {
    const query = search.value.toLocaleLowerCase().trim();
    const entries = [...ctx.logs].sort((a, b) => b.at - a.at);
    const fragment = document.createDocumentFragment();
    let total = 0;
    for (const entry of entries) {
      const [title, tone] = Object.hasOwn(types, entry.kind) ? types[entry.kind] : types.info;
      if (warningsOnly && tone !== 'warn' && tone !== 'bad') continue;
      if (query && !entry.text.toLocaleLowerCase().includes(query)) continue;
      const row = document.createElement('li');
      const time = document.createElement('time');
      time.className = 'mono muted';
      time.textContent = clock.format(entry.at);
      const severity = document.createElement('strong');
      severity.className = 'small ' + tone;
      severity.textContent = title;
      const message = document.createElement('span');
      message.textContent = entry.text;
      row.append(time, severity, message);
      fragment.append(row);
      total++;
    }
    count.textContent = total + ' / ' + entries.length + ' 条';
    empty.hidden = total > 0;
    empty.textContent = entries.length ? '没有匹配的事件' : '连接、跟随和急停事件将显示在这里。';
    clear.disabled = !entries.length;
    list.replaceChildren(fragment);
  }
  all.onclick = alerts.onclick = event => {
    warningsOnly = event.currentTarget === alerts;
    for (const button of [all, alerts]) {
      button.classList.toggle('active', button === event.currentTarget);
      button.setAttribute('aria-pressed', String(button === event.currentTarget));
    }
    draw();
  };
  search.oninput = draw;
  clear.onclick = async () => {
    if (!await ctx.confirm('清空事件记录', '将清空本次运行的事件记录。保留 VLA 日志和录制数据。', '清空')) return;
    try { await ctx.call('logs.clear'); }
    catch (e) { ctx.toast(e.message, 'error'); }
  };
  const changed = () => queueMicrotask(draw);
  const off = [ctx.on('log', changed), ctx.on('logs-cleared', changed)];
  draw();
  return () => off.forEach(fn => fn());
}
