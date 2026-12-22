import { createRectifier } from './camera-rectify.js';

const cameras = {
  front: { title: '头部广角', port: '3.4', fps: 60, link: 'torso_link' },
  left: { title: '左手腕', port: '2.1.2', fps: 30, link: 'left_wrist_yaw_link' },
  right: { title: '右手腕', port: '2.1.4', fps: 30, link: 'right_wrist_yaw_link' }
};
const quality = { auto: '自动', smooth: '流畅', balanced: '均衡', detail: '高清' };
const cameraState = ctx => ctx.state.cameras || {};
const active = feed => feed?.state === 'live' || feed?.state === 'opening';
const failure = error => error?.message || '相机操作失败。';

// Only keep the latest pending JPEG. Decoding a backlog would make an old arm
// position look current, even after a reconnect or a change of calibration.
function mountTile(root, ctx, id, autoOpen) {
  root.innerHTML = `
    <section class="camera-tile">
      <div class="row camera-tile-header">
        <span class="camera-dot"></span><strong></strong>
        <span class="spacer"></span><span class="camera-rate muted small"></span>
      </div>
      <div class="camera-image">
        <canvas width="848" height="480" hidden></canvas>
        <div class="camera-empty">
          <span></span>
          <button hidden></button>
        </div>
      </div>
    </section>`;
  const $ = selector => root.querySelector(selector);
  let canvas = $('canvas');
  const overlay = $('.camera-empty'), notice = $('.camera-empty span');
  const dot = $('.camera-dot'), title = $('strong'), rate = $('.camera-rate'), button = $('button');
  const camera = cameras[id];
  canvas.setAttribute('aria-label', camera.title + '校正后实时画面');
  let drawing = false, disposed = false, pending, renderer, issue, busy = false, attempted = false;
  let last = -Infinity, generation, calibration, lastDisplay;
  const cfg = () => cameraState(ctx).settings?.[id];
  const feed = () => cameraState(ctx).feeds?.[id];

  function update() {
    if (disposed) return;
    const status = cameraState(ctx), current = feed(), settings = cfg();
    const serial = current?.serial, profile = settings?.report?.id;
    if (serial !== generation || profile !== calibration || !active(current)) {
      if (serial !== generation || profile !== calibration) issue = '';
      last = -Infinity;
      pending = null;
      generation = serial;
      calibration = profile;
    }
    const age = Date.now() - last;
    const fresh = current?.state === 'live' && age >= 0 && age < 1500 && !issue;
    const failed = !!(issue || settings?.error || current?.error || current?.state === 'failed');
    const expired = current?.state === 'live' && Number.isFinite(last) && !fresh;
    const detail = issue || settings?.error || current?.error || (expired ? '画面已过期' :
      current?.state === 'failed' ? '相机失联' : active(current) ? '等待首帧' :
      !status.paired ? '请先导入相机配对文件' : '等待预览');
    const badge = fresh ? '已校正' : failed || expired ? '预览中断' : active(current) ? '连接中' : '未连接';
    const fps = fresh && Number.isFinite(current.fps) ? current.fps.toFixed(1) + ' fps' :
      '目标 ' + (settings?.fps || camera.fps) + ' fps';
    const display = [badge, fps, detail, busy, status.recording, status.paired, !!settings?.error].join('|');
    if (display !== lastDisplay) {
      lastDisplay = display;
      dot.dataset.state = fresh ? 'live' : failed || expired ? 'failed' : active(current) ? 'opening' : 'idle';
      title.textContent = camera.title + ' · ' + badge;
      rate.textContent = '848 × 480  ·  ' + fps;
      canvas.hidden = !fresh;
      overlay.hidden = fresh;
      notice.textContent = detail;
      button.hidden = fresh || (active(current) && !failed && !expired) || (!autoOpen && !failed && !expired);
      button.disabled = busy || (!!status.recording && status.paired && !settings?.error);
      button.textContent = settings?.error ? '检查标定' : !status.paired ? '相机配对' :
        failed || expired ? '重新连接' : '连接预览';
    }
    if (!ctx.state.connected && !status.running) attempted = false;
    if (autoOpen && !attempted && !status.recording && status.paired && settings?.optics &&
        (ctx.state.connected || status.running)) {
      attempted = true;
      if (!active(current) && !failed) open();
    }
  }

  async function open() {
    if (busy || disposed) return;
    busy = true;
    if (issue) {
      renderer?.dispose();
      renderer = null;
      const fresh = canvas.cloneNode(false);
      canvas.replaceWith(fresh);
      canvas = fresh;
      last = -Infinity;
    }
    issue = '';
    update();
    try {
      if (active(feed())) await ctx.call('cameras.stop', id);
      if (!disposed) await ctx.call('cameras.preview', id);
    } catch (error) {
      issue = failure(error);
    } finally {
      busy = false;
      update();
    }
  }

  button.onclick = () => {
    if (cfg()?.error) ctx.go('calibration');
    else if (!cameraState(ctx).paired) ctx.go('cameras');
    else open();
  };

  function matches(packet) {
    const age = Date.now() - packet.receivedMs;
    return !disposed && active(feed()) && packet.serial === feed().serial &&
      packet.profileId === cfg()?.report?.id && !!cfg()?.optics && age >= 0 && age < 1500;
  }

  async function decode() {
    drawing = true;
    while (pending && !disposed) {
      const packet = pending;
      pending = null;
      let frame;
      try {
        frame = await createImageBitmap(new Blob([packet.jpeg], { type: 'image/jpeg' }));
        if (!matches(packet)) { frame.close(); continue; }
        if (frame.width !== 848 || frame.height !== 480) throw Error('预览尺寸错误');
      } catch {
        frame?.close();
        if (matches(packet)) {
          issue = '无法解码相机画面。';
          pending = null;
          update();
          ctx.call('cameras.invalid', id, packet.serial).catch(() => {});
        }
        continue;
      }
      try {
        renderer ||= createRectifier(canvas);
        renderer.draw(frame, cfg().optics);
        last = packet.receivedMs;
        issue = '';
      } catch (error) {
        issue = failure(error);
      } finally {
        frame.close();
      }
      update();
    }
    drawing = false;
  }

  const unlisten = ctx.on('camera-frame', packet => {
    if (issue || packet.id !== id || !matches(packet)) return;
    pending = packet;
    if (!drawing) decode();
  });
  const unsubscribe = ctx.subscribe(update);
  const timer = setInterval(update, 300);
  const retry = autoOpen && id === 'front' && setInterval(() => {
    const transient = ['相机接收超时', '相机连接中断', '未检测到相机', '相机已由其他客户端占用'];
    const status = cameraState(ctx);
    if (ctx.state.connected && status.paired && !status.recording && transient.includes(feed()?.error)) open();
  }, 5000);
  return () => {
    disposed = true;
    pending = null;
    clearInterval(timer);
    if (retry) clearInterval(retry);
    unsubscribe();
    unlisten();
    renderer?.dispose();
  };
}

// The dashboard shares its front stream with calibration and local recording.
export function mountPreview(root, ctx) {
  return mountTile(root, ctx, 'front', true);
}

// Local monitor check, deliberately isolated from the camera-frame IPC channel.
function testCard(canvas) {
  const g = canvas.getContext('2d');
  let tick = 0;
  function paint() {
    g.fillStyle = '#0e1724';
    g.fillRect(0, 0, 848, 480);
    g.fillStyle = '#29d6cc28';
    for (let x = 24; x <= 824; x += 40) g.fillRect(x, 40, 1, 400);
    for (let y = 40; y <= 440; y += 40) g.fillRect(24, y, 800, 1);
    for (let i = 0; i < 8; i++) {
      const v = 33 + 31*i;
      g.fillStyle = 'rgb(' + v + ',' + v + ',' + v + ')';
      g.fillRect(34 + i*97, 457, 96, 8);
    }
    g.font = 'bold 26px Consolas, "Microsoft YaHei", monospace';
    g.fillStyle = '#f7f7f7';
    g.fillText('01   FRONT', 39, 85);
    g.fillText('F', 416, 249);
    g.fillText('#' + tick, 39, 418);
    g.fillStyle = g.strokeStyle = '#29d6cc';
    g.fillText('本机测试卡', 655, 85);
    for (const x of [85, 682]) {
      for (let i = 0; i < 6; i++) g.fillRect(x + i*15, 153, 3 + i*2, 174);
    }
    const phase = (tick++ % 100) * Math.PI / 50;
    for (const r of [128, 94, 34, 129]) {
      g.beginPath();
      g.lineWidth = r === 94 || r === 129 ? 4 : 1;
      if (r === 129) g.arc(424, 240, r, phase, phase + Math.PI / 4);
      else g.arc(424, 240, r, 0, Math.PI * 2);
      g.stroke();
    }
  }
  paint();
  const timer = setInterval(paint, 100);
  return () => clearInterval(timer);
}

export function mount(root, ctx) {
  root.innerHTML = `
    <div class="stack camera-page">
      <section class="card stack">
        <div class="row">
          <label class="row grow">PC2 <input type="text" class="grow" placeholder="主机名或 IPv4 地址" spellcheck="false"></label>
          <span class="muted small">端口 8102</span>
          <button class="camera-connect primary">连接相机</button>
          <button class="camera-calibrate">相机标定</button>
        </div>
        <div class="row">
          <button class="camera-pair">导入配对文件…</button>
          <button class="camera-clear ghost">清除配对</button>
          <span class="camera-pair-state muted small"></span>
          <span class="spacer"></span><span class="camera-record bad small"></span>
          <button class="camera-test">本机测试卡</button>
        </div>
        <div class="camera-issue bad small" role="alert" hidden></div>
      </section>
      <div class="camera-screen"></div>
      <section class="camera-tile camera-demo" hidden>
        <div class="row camera-tile-header">
          <strong class="warn">离线测试卡 · 未连接实机 · 未校正</strong>
          <span class="spacer"></span><span class="muted small">848 × 480 · 10 fps</span>
        </div>
        <div class="camera-image"><canvas width="848" height="480" aria-label="本机测试卡"></canvas></div>
      </section>
    </div>`;
  const $ = selector => root.querySelector(selector);
  const host = $('input'), connect = $('.camera-connect'), pair = $('.camera-pair');
  const clear = $('.camera-clear'), paired = $('.camera-pair-state'), record = $('.camera-record');
  const issue = $('.camera-issue');
  const test = $('.camera-test'), demo = $('.camera-demo'), screen = $('.camera-screen');
  let busy = false, edited = false, lastState, stopTest;
  const update = () => {
    const status = cameraState(ctx), running = !!status.running;
    const offline = !ctx.state.connected && !ctx.state.connecting && !running && !status.recording;
    if (!offline && stopTest) { stopTest(); stopTest = null; }
    const display = [status.host, running, status.paired, status.recording, busy, edited, host.value, offline, !!stopTest].join('|');
    if (display === lastState) return;
    lastState = display;
    if (running) edited = false;
    if (!edited) host.value = status.host || ctx.state.host || '';
    test.hidden = !offline;
    test.disabled = busy;
    test.textContent = stopTest ? '关闭测试卡' : '本机测试卡';
    demo.hidden = !stopTest;
    screen.hidden = !!stopTest;
    const locked = busy || !!status.recording || !!stopTest;
    host.disabled = pair.disabled = clear.disabled = locked || running;
    pair.textContent = status.paired ? '更换配对文件…' : '导入配对文件…';
    clear.hidden = !status.paired;
    paired.textContent = status.paired ? '已读取配对凭据' : '请选择 usb-cameras.xcconfig';
    paired.classList.toggle('good', !!status.paired);
    record.textContent = status.recording ? '本机录制中' : '';
    connect.disabled = locked || (!running && (!status.paired || !host.value.trim()));
    connect.textContent = running ? '关闭预览' : '连接相机';
    connect.classList.toggle('primary', !running);
  };
  async function run(action, ...args) {
    if (busy) return;
    busy = true;
    issue.hidden = true;
    update();
    try {
      await ctx.call(action, ...args);
    } catch (error) {
      issue.hidden = false;
      issue.textContent = failure(error);
    } finally {
      busy = false;
      update();
    }
  }
  host.oninput = () => { edited = true; update(); };
  host.onkeydown = event => { if (event.key === 'Enter') connect.click(); };
  connect.onclick = () => cameraState(ctx).running ? run('cameras.stop') : run('cameras.preview', 'front', host.value.trim());
  $('.camera-calibrate').onclick = () => ctx.go('calibration');
  pair.onclick = () => run('cameras.pair');
  clear.onclick = () => run('cameras.clear');
  test.onclick = () => {
    if (stopTest) { stopTest(); stopTest = null; }
    else stopTest = testCard(demo.querySelector('canvas'));
    update();
  };
  const unsubscribe = ctx.subscribe(update);
  const cleanup = mountTile(screen, ctx, 'front', false);
  return () => { stopTest?.(); cleanup(); unsubscribe(); };
}

function drawProfile(root, id, settings) {
  root.replaceChildren();
  const report = settings?.report, optics = settings?.optics;
  if (!report || !optics) {
    root.textContent = settings?.error || '正在读取标定文件…';
    root.classList.toggle('bad', !!settings?.error);
    return;
  }
  root.classList.remove('bad');
  function row(label, value, parent = root) {
    const line = document.createElement('div');
    line.className = 'camera-metric';
    const caption = document.createElement('span'), detail = document.createElement('span');
    caption.className = 'muted';
    caption.textContent = label;
    detail.textContent = value;
    line.append(caption, detail);
    parent.append(line);
  }
  const px = (x, y) => x.toFixed(2) + ' / ' + y.toFixed(2) + ' px';
  row('原始尺寸', '1920 × 1080');
  row('焦距 fx / fy', px(report.fx, report.fy));
  row('主点 cx / cy', px(report.cx, report.cy));
  row('校正焦距', px(report.rectifiedFx, optics.P[1][1]));
  const details = document.createElement('details');
  const summary = document.createElement('summary');
  summary.textContent = '鱼眼畸变系数';
  details.append(summary);
  optics.D.forEach((d, index) => row('k' + (index + 1), Number(d.toPrecision(9)), details));
  root.append(details);
  row('参考连杆', cameras[id].link);
  row('光心坐标 X / Y / Z（毫米）', report.originM.map(n => (n * 1000).toFixed(2)).join(' / '));
  row('标定编号', report.id);
  if (!report.motionValidated) {
    const warning = document.createElement('div');
    warning.className = 'warn small';
    warning.textContent = '外参待复核，尚未通过实机运动验证。';
    root.append(warning);
  }
}

export function mountCalibration(root, ctx) {
  root.innerHTML = `
    <div class="stack camera-config">
      <div class="row">
        <div class="segmented camera-tabs" role="group" aria-label="选择相机"></div>
        <span class="spacer"></span>
        <span class="muted camera-port"></span>
      </div>
      <div class="camera-grid">
        <div class="stack">
          <div class="camera-screen"></div>
          <div class="row">
            <button class="camera-toggle"></button>
            <button class="camera-pair ghost">相机配对…</button>
            <span class="muted small camera-host"></span>
          </div>
          <section class="card stack">
            <div class="row">
              <h3>预览显示</h3><span class="spacer"></span>
              <button class="ghost camera-revert">恢复显示默认值</button>
            </div>
            <div class="row">
              <span>帧率</span>
              <div class="segmented camera-rate-settings" role="group" aria-label="预览帧率"></div>
            </div>
            <div class="row">
              <span>画质</span>
              <div class="segmented camera-quality" role="group" aria-label="预览画质"></div>
            </div>
            <span class="muted small camera-display-help"></span>
          </section>
        </div>
        <section class="card stack">
          <div class="row">
            <h3>标定参数</h3><span class="spacer"></span><span class="camera-source small"></span>
          </div>
          <div class="camera-profile stack"></div>
          <div class="camera-issue bad small" role="alert" hidden></div>
          <button class="primary camera-import">导入标定文件夹…</button>
          <div class="row">
            <button class="grow camera-reset">恢复默认</button>
            <button class="grow camera-refresh">重新检查</button>
          </div>
          <span class="muted small camera-import-help"></span>
          <span class="muted small camera-scope"></span>
        </section>
      </div>
    </div>`;
  const $ = selector => root.querySelector(selector);
  const screen = $('.camera-screen'), profile = $('.camera-profile'), issue = $('.camera-issue');
  const source = $('.camera-source'), host = $('.camera-host'), toggle = $('.camera-toggle');
  const load = $('.camera-import'), reset = $('.camera-reset'), refresh = $('.camera-refresh');
  const scope = $('.camera-scope'), hint = $('.camera-import-help'), revert = $('.camera-revert');
  const displayHelp = $('.camera-display-help'), port = $('.camera-port');
  let id = 'front', busy = false, disposed = false, cleanup, lastState, lastProfile;

  function group(selector, choices, choose) {
    const parent = $(selector);
    const entries = choices.map(([key, caption]) => {
      const button = document.createElement('button');
      button.textContent = caption;
      button.onclick = () => choose(key);
      parent.append(button);
      return [key, button];
    });
    return (selected, disabled) => {
      for (const [key, button] of entries) {
        button.disabled = !!disabled;
        button.classList.toggle('active', key === selected);
        button.setAttribute('aria-pressed', String(key === selected));
      }
    };
  }
  const setTab = group('.camera-tabs', Object.entries(cameras).map(([key, c]) => [key, c.title]), select);
  const setRate = group('.camera-rate-settings', [10, 30, 60].map(n => [n, n + ' fps']), fps => save({ fps }));
  const setQuality = group('.camera-quality', Object.entries(quality), quality => save({ quality }));
  function update() {
    if (disposed) return;
    const status = cameraState(ctx), camera = cameras[id], settings = status.settings?.[id];
    const streaming = active(status.feeds?.[id]);
    const locked = busy || !!status.recording;
    const vla = !!ctx.state.vla?.phase && ctx.state.vla.phase !== 'idle';
    const profileKey = [id, settings?.report?.id, settings?.error].join('|');
    const key = [profileKey, busy, locked, vla, streaming, status.host, status.paired,
      settings?.fps, settings?.quality, settings?.isDefault].join('|');
    if (lastState === key) return;
    lastState = key;
    setTab(id, busy);
    setRate(settings?.fps || camera.fps, locked);
    setQuality(settings?.quality || 'auto', locked);
    port.textContent = 'USB ' + camera.port;
    host.textContent = status.paired ? status.host : '未配对';
    toggle.disabled = locked || !status.paired || (!streaming && !settings?.optics);
    toggle.textContent = streaming ? '关闭预览' : '连接预览';
    revert.disabled = locked;
    displayHelp.textContent = status.recording ? '本机录制中，结束后可修改预览设置。' :
      '仅调整当前相机的预览。实际帧率取决于采集速度和网络，PC2 原始录制与模型输入不受影响。';
    load.disabled = reset.disabled = refresh.disabled = locked || vla;
    source.textContent = busy ? '处理中…' : settings?.report ? settings.isDefault ? '本机默认' : '自定义' : '不可用';
    source.classList.toggle('good', !busy && !!settings?.report);
    if (lastProfile !== profileKey) {
      lastProfile = profileKey;
      drawProfile(profile, id, settings);
    }
    hint.textContent = '请选择含 ' + id + '-1920x1080.json 和 handeye-extrinsics.json 的文件夹。仅更新' + camera.title + '。';
    scope.textContent = (id === 'front' ? '头部标定同时用于概览、相机预览和本机 VLA。' :
      '外参以对应腕关节为参考。更换机位后请重新标定。') +
      (vla ? '请先停止 VLA 再切换标定。' : '');
  }

  async function run(action, ...args) {
    if (busy || disposed) return;
    issue.hidden = true;
    busy = true;
    update();
    try {
      await ctx.call('cameras.' + action, id, ...args);
    } catch (error) {
      issue.hidden = false;
      issue.textContent = failure(error);
    } finally {
      busy = false;
      update();
    }
  }
  function save(changes) {
    const values = { ...cameraState(ctx).settings?.[id], ...changes };
    run('display', values.fps || cameras[id].fps, values.quality || 'auto');
  }
  function closeSelected() {
    cleanup?.();
    if (id !== 'front') ctx.call('cameras.stop', id).catch(error => ctx.log(failure(error), 'error'));
  }
  function select(next) {
    if (busy || disposed || (cleanup && next === id)) return;
    if (cleanup) closeSelected();
    id = next;
    issue.hidden = true;
    cleanup = mountTile(screen, ctx, id, true);
    update();
  }
  toggle.onclick = () => run(active(cameraState(ctx).feeds?.[id]) ? 'stop' : 'preview');
  $('.camera-pair').onclick = () => ctx.go('cameras');
  revert.onclick = () => save({ fps: cameras[id].fps, quality: 'auto' });
  load.onclick = () => run('import');
  reset.onclick = () => run('reset');
  refresh.onclick = () => run('refresh');
  select(id);
  const unsubscribe = ctx.subscribe(update);
  return () => { disposed = true; unsubscribe(); closeSelected(); };
}
