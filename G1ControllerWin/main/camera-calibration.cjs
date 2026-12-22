'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { createHash, randomUUID } = require('node:crypto');

const cameras = ['front', 'left', 'right'];
const ports = { front: '3.4', left: '2.1.2', right: '2.1.4' };
const titles = { front: '头部广角', left: '左手腕', right: '右手腕' };
const imageSize = [1920, 1080];
const extrinsicFile = 'handeye-extrinsics.json';
const convention = 'p_parent_h = T_parent_camera @ [x_camera, y_camera, z_camera, 1]. ' +
  'Column vectors. Matrices stored by row.';
const digest = data => createHash('sha256').update(data).digest('hex');
const json = data => JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(data));
const equal = (a, b) => Array.isArray(a) && a.length === b.length && a.every((v, i) => v === b[i]);
const vector = (a, n) => Array.isArray(a) && a.length === n && a.every(Number.isFinite);
const matrix = (a, n) => Array.isArray(a) && a.length === n && a.every(row => vector(row, n));

function checkCamera(id) {
  if (!cameras.includes(id)) throw new Error('相机编号无效。');
  return id;
}

function validK(k) {
  return matrix(k, 3) && k[0][0] > 0 && k[1][1] > 0 && k[0][1] === 0 && k[1][0] === 0 &&
    equal(k[2], [0, 0, 1]) && k[0][2] >= 0 && k[0][2] < 1920 && k[1][2] >= 0 && k[1][2] < 1080;
}

// Match CameraOptics.validProjection. Reject folds and projections whose border
// maps outside the full, uncropped sensor before making this profile active.
function validProjection(K, D, P) {
  const [cx, cy] = [P[0][2], P[1][2]];
  const maxT = Math.atan(Math.hypot(Math.max(cx, 1919 - cx) / P[0][0], Math.max(cy, 1079 - cy) / P[1][1]));
  for (let i = 1; i <= 256; ++i) {
    const t2 = (maxT * i / 256) ** 2;
    const slope = 1 + 3 * D[0] * t2 + 5 * D[1] * t2 ** 2 + 7 * D[2] * t2 ** 3 + 9 * D[3] * t2 ** 4;
    if (!Number.isFinite(slope) || slope <= 0) return false;
  }
  function source(u, v) {
    const x = (u - cx) / P[0][0], y = (v - cy) / P[1][1];
    const r = Math.hypot(x, y), t = Math.atan(r), z = t * t;
    const s = r === 0 ? 1 : t / r * (1 + z * (D[0] + z * (D[1] + z * (D[2] + z * D[3]))));
    return [K[0][2] + x * s * K[0][0], K[1][2] + y * s * K[1][1]];
  }
  for (let i = 0; i <= 64; ++i) {
    const u = 1919 * i / 64, v = 1079 * i / 64;
    for (const [x, y] of [source(0, v), source(1919, v), source(u, 0), source(u, 1079)]) {
      if (!(x >= 0 && x <= 1919 && y >= 0 && y <= 1079)) return false;
    }
  }
  return source(1919, 540)[0] - source(0, 540)[0] >= 1 && source(960, 1079)[1] - source(960, 0)[1] >= 1;
}

function rigidInverse(a, b) {
  if (![a, b].every(m => matrix(m, 4) && equal(m[3], [0, 0, 0, 1]))) return false;
  const near = (x, y) => Math.abs(x - y) < 1e-6;
  for (let i = 0; i < 3; ++i) {
    const j = (i + 1) % 3, k = (i + 2) % 3;
    if (!near(a[0][j] * a[1][k] - a[0][k] * a[1][j], a[2][i])) return false;
    for (let col = 0; col < 4; ++col) {
      const product = b[i].reduce((sum, value, n) => sum + value * a[n][col], 0);
      if (!near(product, Number(i === col)) || (col < 3 && !near(b[i][col], a[col][i]))) return false;
    }
  }
  return true;
}

const openFlags = fs.constants.O_RDONLY | (fs.constants.O_NOFOLLOW || 0) | (fs.constants.O_NONBLOCK || 0);
const regular = (stat, limit) => stat.isFile() && stat.size > 0 && stat.size <= limit;

// External user selections may come from a slow disk. Avoid stalling the control heartbeat.
async function selectedFile(file, limit = 1024 * 1024) {
  if (!regular(await fs.promises.lstat(file), limit)) throw new Error('文件大小或类型不符。');
  const handle = await fs.promises.open(file, openFlags);
  try {
    const stat = await handle.stat();
    if (!regular(stat, limit)) throw new Error('文件大小或类型不符。');
    const data = Buffer.alloc(stat.size + 1);
    const { bytesRead } = await handle.read(data, 0, data.length, 0);
    if (bytesRead !== stat.size) throw new Error('导入时文件已改变。');
    return data.subarray(0, stat.size);
  } finally {
    await handle.close();
  }
}

function localFile(file) {
  if (!regular(fs.lstatSync(file), 1024 * 1024)) throw new Error('文件大小或类型不符。');
  return fs.readFileSync(file, { flag: openFlags });
}

function profile(id, directory, isDefault) {
  const name = titles[id], port = ports[id], filename = id + '-1920x1080.json';
  const intrinsic = path.join(directory, filename), extrinsic = path.join(directory, extrinsicFile);
  let raw, mount, lens, ext;
  try {
    if (!fs.lstatSync(directory).isDirectory()) throw new Error();
    raw = localFile(intrinsic);
    mount = localFile(extrinsic);
    lens = json(raw);
    ext = json(mount);
  } catch {
    throw new Error(name + '标定文件缺失或不可读，请重新导入或恢复默认。');
  }
  const preview = lens?.rectified_preview;
  if (lens?.camera !== id || lens.port !== port || lens.model !== 'fisheye' || !equal(lens.image_size, imageSize) ||
      !equal(lens.distortion_order, ['k1', 'k2', 'k3', 'k4']) || !vector(lens.D, 4) || !validK(lens.K) ||
      preview?.model !== 'pinhole' || !equal(preview.image_size, imageSize) || !validK(preview.K) ||
      !equal(preview.D, [0, 0, 0, 0, 0])) {
    throw new Error(name + '内参无效，请核对 USB ' + port + '、图像尺寸和鱼眼参数。');
  }
  const { K, D } = lens, P = preview.K;
  if (!validProjection(K, D, P)) throw new Error(name + '投影超出视野或使图像翻折。');
  const m = ext?.mounts?.[id], parent = id === 'front' ? 'torso_link' : id + '_wrist_yaw_link';
  if (ext?.schema !== 'g1-usb-handeye-v1' || ext.translation_unit !== 'm' || ext.body_reference !== 'torso_link' ||
      (ext.convention !== undefined && ext.convention !== convention) ||
      (ext.motion_validated != null && typeof ext.motion_validated !== 'boolean') ||
      !equal(ext.image_size, imageSize) || !equal(ext.optical_axes, ['right', 'down', 'forward']) ||
      m?.port !== port || m.parent !== parent || m.optical_frame !== id + '_usb_optical' ||
      m.intrinsics_file !== filename || !rigidInverse(m.T_parent_camera, m.T_camera_parent)) {
    throw new Error(name + '外参无效，请核对父连杆、光学坐标系和变换矩阵。');
  }
  const hash = digest(raw);
  if (hash !== m.intrinsics_sha256) throw new Error(name + '内外参不匹配，请导入同一组标定。');
  const report = {
    valid: true, fx: K[0][0], fy: K[1][1], cx: K[0][2], cy: K[1][2], rectifiedFx: P[0][0],
    originM: m.T_parent_camera.slice(0, 3).map(row => row[3]),
    motionValidated: ext.motion_validated === true, id: digest(hash + digest(mount)).slice(0, 16)
  };
  return { directory, intrinsic, extrinsic, isDefault, report, optics: { K, D, P } };
}

function saveJSON(file, value) {
  const temp = file + '.' + randomUUID();
  try {
    fs.writeFileSync(temp, JSON.stringify(value), { flag: 'wx', mode: 0o600 });
    fs.renameSync(temp, file);
  } finally {
    fs.rmSync(temp, { force: true });
  }
}

const validDisplay = (fps, quality) => [10, 30, 60].includes(fps) && ['auto', 'smooth', 'balanced', 'detail'].includes(quality);

function createCalibrationStore({ modelDir, userData }) {
  const bundled = path.join(modelDir, 'FrontCamera');
  const root = id => path.join(userData, checkCamera(id) + '-camera');
  const selection = id => path.join(root(id), 'selection.json');
  const display = id => path.join(userData, checkCamera(id) + '-display.json');

  function read(id = 'front') {
    if (!fs.existsSync(root(id))) return profile(id, bundled, true);
    let selected;
    try {
      if (!fs.lstatSync(root(id)).isDirectory()) throw new Error();
      selected = json(localFile(selection(id)));
    } catch {
      throw new Error('当前标定选择已损坏或丢失，请重新导入或恢复默认。');
    }
    if (selected?.folder === 'default' && selected.id == null) return profile(id, bundled, true);
    if (typeof selected?.folder !== 'string' || !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(selected.folder)) {
      throw new Error('当前标定记录无效，请重新导入或恢复默认。');
    }
    const result = profile(id, path.join(root(id), selected.folder), false);
    if (selected.id !== result.report.id) throw new Error('已保存的标定发生变化，请重新导入或恢复默认。');
    return result;
  }

  function configure(id, files) {
    const target = root(id);
    if (!fs.existsSync(target)) {
      fs.mkdirSync(target, { recursive: true, mode: 0o700 });
      saveJSON(selection(id), { folder: 'default' });
    }
    if (!fs.lstatSync(target).isDirectory()) throw new Error('本机标定目录无效。');
    if (!files) {
      const defaults = profile(id, bundled, true);
      saveJSON(selection(id), { folder: 'default' });
      return defaults;
    }
    // Snapshot both JSONs and validate them before atomically switching generations.
    const folder = randomUUID(), directory = path.join(target, folder);
    fs.mkdirSync(directory, { mode: 0o700 });
    try {
      for (const [name, bytes] of files) {
        fs.writeFileSync(path.join(directory, name), bytes, { flag: 'wx', mode: 0o600 });
      }
      const result = profile(id, directory, false);
      saveJSON(selection(id), { folder, id: result.report.id });
      return result;
    } catch (e) {
      fs.rmSync(directory, { recursive: true, force: true });
      throw e;
    }
  }

  async function load(id, directory) {
    const names = [checkCamera(id) + '-1920x1080.json', extrinsicFile];
    try {
      return await Promise.all(names.map(async name => [name, await selectedFile(path.join(directory, name))]));
    } catch {
      throw new Error('请选择含 ' + names.join(' 和 ') + ' 的标定文件夹。');
    }
  }

  function preference(id) {
    try {
      const { fps, quality } = json(localFile(display(id)));
      if (validDisplay(fps, quality)) return { fps, quality };
    } catch { /* First launch uses Mac display defaults. */ }
    return { fps: id === 'front' ? 60 : 30, quality: 'auto' };
  }

  function saveDisplay(id, fps, quality) {
    if (!validDisplay(fps, quality)) throw new Error('帧率或画质选项无效。');
    saveJSON(display(id), { fps, quality });
  }

  return { read, load, configure, preference, saveDisplay };
}

module.exports = { cameras, checkCamera, selectedFile, createCalibrationStore };
