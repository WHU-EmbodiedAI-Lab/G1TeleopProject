'use strict';

const path = require('node:path');
const { cameras, checkCamera, createCalibrationStore } = require('./camera-calibration.cjs');
const { pairing, hostname, stream } = require('./camera-transport.cjs');
const previewPages = new Set(['dashboard', 'cameras', 'calibration']);

function createCameras(env) {
  const store = createCalibrationStore(env);
  const subscribers = new Set(), sessions = new Map();
  const settings = {}, feeds = {};
  let host = env.getState()?.host || '192.168.123.164';
  let lastControlHost = host;
  let credentials, recording = false, disposed = false, pairingTicket = 0;
  let lastFront = -Infinity;
  const importing = new Set();

  function calibration(id = 'front') {
    const active = store.read(id);
    if (settings[id] && settings[id].report?.id !== active.report.id) {
      throw new Error('本机标定文件已改变，请重新检查后再启动 VLA。');
    }
    return active;
  }

  function vlaRunning() {
    const phase = env.getState().vla?.phase;
    return !!phase && phase !== 'idle';
  }

  function readSettings(id) {
    const display = store.preference(id);
    try {
      const active = vlaRunning() ? calibration(id) : store.read(id);
      return { ...display, ...active, error: '' };
    } catch (e) {
      return { ...display, report: null, optics: null, isDefault: false, directory: '', error: e.message };
    }
  }

  function publish() {
    if (disposed) return;
    env.patch({ cameras: {
      paired: !!credentials, host, running: sessions.size > 0, recording,
      feeds: { ...feeds }, settings: { ...settings }
    } });
  }

  function close(id, error = '') {
    sessions.get(id)?.stop?.();
    sessions.delete(id);
    feeds[id] = { state: error ? 'failed' : 'idle', error, fps: null, serial: feeds[id].serial + 1 };
    if (id === 'front') lastFront = -Infinity;
  }

  function stopAll() {
    for (const id of cameras) close(id);
    publish();
  }

  function preview(id, address) {
    checkCamera(id);
    if (!credentials) throw new Error('请先导入 USB 配对文件。');
    if (recording || disposed) throw new Error('录制期间不能重新连接相机。');
    if (env.getState().status?.simulation) throw new Error('演示模式不能连接实机相机。');
    const target = hostname(address ?? host);
    if (sessions.size && target !== host) throw new Error('请先关闭所有预览，再更换相机地址。');
    host = target;
    const profile = settings[id] = readSettings(id);
    if (profile.error) {
      close(id, profile.error);
      publish();
      throw new Error(profile.error);
    }

    const { fps, quality, report } = profile;
    const existing = sessions.get(id);
    if (existing && existing.fps === fps && existing.quality === quality && existing.profileId === report.id) {
      publish();
      return;
    }
    close(id);
    const serial = feeds[id].serial;
    feeds[id] = { ...feeds[id], state: 'opening' };
    const session = { fps, quality, profileId: report.id };
    sessions.set(id, session);
    publish();

    let start, count = 0;
    const current = () => sessions.get(id) === session && !disposed;
    function failed(message) {
      if (!current()) return;
      close(id, message);
      publish();
    }
    function frame(jpeg, received) {
      if (!current()) return;
      const receivedMs = Date.now();
      if (id === 'front') lastFront = received;
      if (start === undefined) {
        start = received;
        feeds[id] = { ...feeds[id], state: 'live' };
        publish();
      } else {
        count++;
        if (received - start >= 1000) {
          feeds[id] = { ...feeds[id], fps: count * 1000 / (received - start) };
          start = received;
          count = 0;
          publish();
        }
      }
      // Hand the recorder the original bytes, including during page changes.
      if (id === 'front') {
        for (const listener of subscribers) listener(jpeg, received);
      }
      const { page } = env.getState();
      if (!current() || (page && !previewPages.has(page))) return;
      const win = env.getWindow();
      if (!win || win.isDestroyed() || win.isMinimized()) return;
      env.emit('camera-frame', { id, jpeg, serial, receivedMs, profileId: report.id });
    }

    try {
      session.stop = stream({
        host, id, credentials, fps, quality, frame, failed,
        traffic: (fromG1, toG1) => env.emit('traffic', { channel: id, fromG1, toG1 })
      });
    } catch {
      failed('相机连接失败');
      throw new Error('相机连接失败。');
    }
  }

  function requirePairable() {
    if (disposed || recording || sessions.size) throw new Error('请先停止录制和相机预览。');
  }

  function setCredentials(next) {
    requirePairable();
    ++pairingTicket;
    credentials = next;
    stopAll();
  }

  async function importPairing() {
    requirePairable();
    const ticket = ++pairingTicket;
    const result = await env.dialog.showOpenDialog(env.getWindow(), {
      title: '选择 USB 相机配对文件 usb-cameras.xcconfig',
      properties: ['openFile', 'showHiddenFiles'], filters: [{ name: 'USB 配对文件', extensions: ['xcconfig'] }]
    });
    if (result.canceled || !result.filePaths.length || ticket !== pairingTicket) return;
    const next = await pairing(result.filePaths[0]);
    if (ticket === pairingTicket) setCredentials(next);
  }

  function requireMutable(id, operation) {
    checkCamera(id);
    if (disposed || recording) throw new Error('请先停止本机录制。');
    if (operation !== 'display' && vlaRunning()) throw new Error('请先停止 VLA 再更改相机标定。');
  }

  function update(id) {
    if (sessions.has(id)) return preview(id, host);
    settings[id] = readSettings(id);
    if (feeds[id].state === 'failed') close(id);
    publish();
    if (settings[id].error) throw new Error(settings[id].error);
  }

  async function configure(id, operation, fps, quality) {
    requireMutable(id, operation);
    if (importing.has(id)) throw new Error('正在导入该相机的标定。');
    if (operation === 'import') {
      importing.add(id);
      try {
        const result = await env.dialog.showOpenDialog(env.getWindow(), {
          title: '选择含 ' + id + '-1920x1080.json 和 handeye-extrinsics.json 的文件夹',
          properties: ['openDirectory'], buttonLabel: '导入'
        });
        if (result.canceled || !result.filePaths.length) return;
        const files = await store.load(id, result.filePaths[0]);
        requireMutable(id, operation);
        store.configure(id, files);
      } finally {
        importing.delete(id);
      }
    } else if (operation === 'reset') store.configure(id);
    else if (operation === 'display') store.saveDisplay(id, fps, quality);
    update(id);
  }

  for (const id of cameras) {
    settings[id] = readSettings(id);
    feeds[id] = { state: 'idle', error: '', fps: null, serial: 0 };
  }
  publish();

  // The development tree can reuse the Vision Pro pairing file. No secrets are
  // packaged, copied to userData, or sent over renderer IPC.
  if (path.basename(path.dirname(__dirname)) === 'G1ControllerWin' && !process.argv.includes('--check-ui')) {
    const file = path.resolve(__dirname, '../../G1TeleopAVP/build-device/usb-cameras.xcconfig');
    pairing(file).then(value => {
      if (!disposed && !pairingTicket && !sessions.size && !recording) setCredentials(value);
    }).catch(() => {});
  }

  return {
    handlers: {
      'cameras.preview': preview,
      'cameras.stop'(id) {
        if (recording && (!id || id === 'front')) throw new Error('请先停止本机录制。');
        if (id === undefined) return stopAll();
        close(checkCamera(id));
        publish();
      },
      'cameras.invalid'(id, serial) {
        if (feeds[checkCamera(id)].serial === serial && sessions.has(id)) {
          close(id, 'JPEG 画面异常');
          publish();
        }
      },
      'cameras.pair': importPairing,
      'cameras.clear': () => setCredentials(null),
      'cameras.display': (id, fps, quality) => configure(id, 'display', fps, quality),
      'cameras.import': id => configure(id, 'import'),
      'cameras.reset': id => configure(id, 'reset'),
      'cameras.refresh': id => configure(id, 'refresh')
    },
    get host() { return host; },
    get running() { return sessions.size > 0; },
    get frontLive() { return sessions.has('front') && performance.now() - lastFront < 1500; },
    calibration,
    onFrame(fn) { subscribers.add(fn); return () => subscribers.delete(fn); },
    setRecording(value) {
      recording = !!value;
      publish();
    },
    onState(state) {
      if (state.status?.simulation && sessions.size) stopAll();
      if (!state.host || state.host === lastControlHost) return;
      lastControlHost = state.host;
      if (!sessions.size && !recording) {
        host = state.host;
        publish();
      }
    },
    onDisconnect: stopAll,
    dispose() {
      disposed = true;
      credentials = null;
      stopAll();
      subscribers.clear();
    }
  };
}

module.exports = { createCameras };
